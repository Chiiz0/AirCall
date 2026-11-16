package media

import (
	"errors"
	"fmt"
	"io"
	"log/slog"
	"sync"
	"sync/atomic"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/pion/interceptor"
	"github.com/pion/webrtc/v4"
)

const (
	// OpusFmtp enforces 20ms-friendly low-latency voice framing with In-band FEC and DTX.
	OpusFmtp = "minptime=10;useinbandfec=1;usedtx=1"
)

// Leg identifies one side of the B2BUA audio bridge.
type Leg int

const (
	LegAndroid Leg = iota + 1
	LegIOS
)

func (l Leg) String() string {
	switch l {
	case LegAndroid:
		return "android"
	case LegIOS:
		return "ios"
	default:
		return "unknown"
	}
}

// ICECandidateSink is invoked whenever the server generates a local Trickle ICE candidate for a leg.
type ICECandidateSink func(callID string, leg Leg, candidate *bridgev1.RtcIce)

// StateChangeSink is invoked when either leg's PeerConnectionState changes.
type StateChangeSink func(callID string, leg Leg, state webrtc.PeerConnectionState)

// BridgeManagerConfig configures the Pion WebRTC B2BUA engine.
type BridgeManagerConfig struct {
	PublicIPs []string // Optional NAT1To1 public IP mapping for server host candidates
	ICEServers []webrtc.ICEServer
	OnLocalICE ICECandidateSink
	OnLegState StateChangeSink
	Logger     *slog.Logger
}

// BridgeManager manages active per-call B2BUA WebRTC sessions.
type BridgeManager struct {
	cfg      BridgeManagerConfig
	api      *webrtc.API
	log      *slog.Logger
	mu       sync.RWMutex
	sessions map[string]*BridgeSession
}

// NewBridgeManager builds a Pion WebRTC API tuned strictly for Opus HD voice relay.
func NewBridgeManager(cfg BridgeManagerConfig) (*BridgeManager, error) {
	log := cfg.Logger
	if log == nil {
		log = slog.Default()
	}

	mediaEngine := &webrtc.MediaEngine{}
	if err := mediaEngine.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:     webrtc.MimeTypeOpus,
			ClockRate:    48000,
			Channels:     2, // RFC 7587 mandates "opus/48000/2" in SDP even for mono voice streams
			SDPFmtpLine:  OpusFmtp,
			RTCPFeedback: nil,
		},
		PayloadType: 111,
	}, webrtc.RTPCodecTypeAudio); err != nil {
		return nil, fmt.Errorf("register opus codec: %w", err)
	}

	ir := &interceptor.Registry{}
	if err := webrtc.RegisterDefaultInterceptors(mediaEngine, ir); err != nil {
		return nil, fmt.Errorf("register default interceptors: %w", err)
	}

	settingEngine := webrtc.SettingEngine{}
	if len(cfg.PublicIPs) > 0 {
		settingEngine.SetNAT1To1IPs(cfg.PublicIPs, webrtc.ICECandidateTypeHost)
	} else {
		// Allow loopback candidates when running local tests or WireGuard/localhost tunnels.
		settingEngine.SetIncludeLoopbackCandidate(true)
	}

	api := webrtc.NewAPI(
		webrtc.WithMediaEngine(mediaEngine),
		webrtc.WithInterceptorRegistry(ir),
		webrtc.WithSettingEngine(settingEngine),
	)

	return &BridgeManager{
		cfg:      cfg,
		api:      api,
		log:      log,
		sessions: make(map[string]*BridgeSession),
	}, nil
}

// BridgeSession owns the Android and iOS PeerConnections for a single CallID and pumps RTP zero-copy.
type BridgeSession struct {
	CallID string
	log    *slog.Logger

	mu        sync.Mutex
	closed    bool
	androidPC *webrtc.PeerConnection
	iosPC     *webrtc.PeerConnection

	androidToIOS *webrtc.TrackLocalStaticRTP
	iosToAndroid *webrtc.TrackLocalStaticRTP

	pendingAndroidICE []webrtc.ICECandidateInit
	pendingIOSICE     []webrtc.ICECandidateInit

	androidToIOSPackets atomic.Uint64
	iosToAndroidPackets atomic.Uint64
}

// GetOrCreateSession returns an existing BridgeSession for callID or initializes a fresh dual-leg B2BUA session.
func (m *BridgeManager) GetOrCreateSession(callID string) (*BridgeSession, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if existing, ok := m.sessions[callID]; ok {
		return existing, nil
	}

	sess, err := m.newSessionLocked(callID)
	if err != nil {
		return nil, err
	}
	m.sessions[callID] = sess
	return sess, nil
}

// GetSession retrieves an active BridgeSession by callID.
func (m *BridgeManager) GetSession(callID string) (*BridgeSession, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	s, ok := m.sessions[callID]
	return s, ok
}

// CloseSession tears down both PeerConnections for callID and removes the session.
func (m *BridgeManager) CloseSession(callID string) {
	m.mu.Lock()
	sess, ok := m.sessions[callID]
	delete(m.sessions, callID)
	m.mu.Unlock()
	if ok && sess != nil {
		sess.Close()
	}
}

// CloseAll tears down all active media sessions on server shutdown.
func (m *BridgeManager) CloseAll() {
	m.mu.Lock()
	list := make([]*BridgeSession, 0, len(m.sessions))
	for id, s := range m.sessions {
		list = append(list, s)
		delete(m.sessions, id)
	}
	m.mu.Unlock()
	for _, s := range list {
		s.Close()
	}
}

func (m *BridgeManager) newSessionLocked(callID string) (*BridgeSession, error) {
	pcCfg := webrtc.Configuration{
		ICEServers: m.cfg.ICEServers,
	}

	androidPC, err := m.api.NewPeerConnection(pcCfg)
	if err != nil {
		return nil, fmt.Errorf("create android PeerConnection: %w", err)
	}
	iosPC, err := m.api.NewPeerConnection(pcCfg)
	if err != nil {
		_ = androidPC.Close()
		return nil, fmt.Errorf("create ios PeerConnection: %w", err)
	}

	opusCap := webrtc.RTPCodecCapability{
		MimeType:    webrtc.MimeTypeOpus,
		ClockRate:   48000,
		Channels:    2,
		SDPFmtpLine: OpusFmtp,
	}

	androidToIOS, err := webrtc.NewTrackLocalStaticRTP(opusCap, "audio-dl-"+callID, "cellbridge-dl")
	if err != nil {
		_ = androidPC.Close()
		_ = iosPC.Close()
		return nil, err
	}
	iosToAndroid, err := webrtc.NewTrackLocalStaticRTP(opusCap, "audio-ul-"+callID, "cellbridge-ul")
	if err != nil {
		_ = androidPC.Close()
		_ = iosPC.Close()
		return nil, err
	}

	iosSender, err := iosPC.AddTrack(androidToIOS)
	if err != nil {
		_ = androidPC.Close()
		_ = iosPC.Close()
		return nil, fmt.Errorf("add track to iosPC: %w", err)
	}
	androidSender, err := androidPC.AddTrack(iosToAndroid)
	if err != nil {
		_ = androidPC.Close()
		_ = iosPC.Close()
		return nil, fmt.Errorf("add track to androidPC: %w", err)
	}

	sess := &BridgeSession{
		CallID:       callID,
		log:          m.log,
		androidPC:    androidPC,
		iosPC:        iosPC,
		androidToIOS: androidToIOS,
		iosToAndroid: iosToAndroid,
	}

	// Drain incoming RTCP packets on both RTP senders so Pion interceptors stay healthy.
	go drainRTCP(iosSender)
	go drainRTCP(androidSender)

	// Zero-transcode RTP relay: Android cellular downlink -> iOS speaker
	androidPC.OnTrack(func(remote *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		sess.log.Info("Android remote Opus track attached", "call_id", callID, "codec", remote.Codec().MimeType)
		sess.pumpRTP(remote, androidToIOS, &sess.androidToIOSPackets)
	})

	// Zero-transcode RTP relay: iOS microphone -> Android cellular uplink
	iosPC.OnTrack(func(remote *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		sess.log.Info("iOS remote Opus track attached", "call_id", callID, "codec", remote.Codec().MimeType)
		sess.pumpRTP(remote, iosToAndroid, &sess.iosToAndroidPackets)
	})

	androidPC.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil || m.cfg.OnLocalICE == nil {
			return
		}
		init := c.ToJSON()
		mid := ""
		if init.SDPMid != nil {
			mid = *init.SDPMid
		}
		mline := int32(0)
		if init.SDPMLineIndex != nil {
			mline = int32(*init.SDPMLineIndex)
		}
		m.cfg.OnLocalICE(callID, LegAndroid, &bridgev1.RtcIce{
			CallId:        callID,
			Candidate:     init.Candidate,
			SdpMid:        mid,
			SdpMlineIndex: mline,
		})
	})

	iosPC.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil || m.cfg.OnLocalICE == nil {
			return
		}
		init := c.ToJSON()
		mid := ""
		if init.SDPMid != nil {
			mid = *init.SDPMid
		}
		mline := int32(0)
		if init.SDPMLineIndex != nil {
			mline = int32(*init.SDPMLineIndex)
		}
		m.cfg.OnLocalICE(callID, LegIOS, &bridgev1.RtcIce{
			CallId:        callID,
			Candidate:     init.Candidate,
			SdpMid:        mid,
			SdpMlineIndex: mline,
		})
	})

	if m.cfg.OnLegState != nil {
		androidPC.OnConnectionStateChange(func(st webrtc.PeerConnectionState) {
			m.cfg.OnLegState(callID, LegAndroid, st)
		})
		iosPC.OnConnectionStateChange(func(st webrtc.PeerConnectionState) {
			m.cfg.OnLegState(callID, LegIOS, st)
		})
	}

	return sess, nil
}

func drainRTCP(sender *webrtc.RTPSender) {
	buf := make([]byte, 1500)
	for {
		if _, _, err := sender.Read(buf); err != nil {
			return
		}
	}
}

func (s *BridgeSession) pumpRTP(src *webrtc.TrackRemote, dst *webrtc.TrackLocalStaticRTP, counter *atomic.Uint64) {
	for {
		pkt, _, err := src.ReadRTP()
		if err != nil {
			if !errors.Is(err, io.EOF) {
				s.log.Debug("RTP read loop exited", "call_id", s.CallID, "err", err)
			}
			return
		}
		if err := dst.WriteRTP(pkt); err != nil {
			if !errors.Is(err, io.ErrClosedPipe) {
				s.log.Debug("RTP write exited", "call_id", s.CallID, "err", err)
			}
			return
		}
		counter.Add(1)
	}
}

// RelayStats returns forwarded RTP packet counts in both directions.
func (s *BridgeSession) RelayStats() (androidToIOS, iosToAndroid uint64) {
	return s.androidToIOSPackets.Load(), s.iosToAndroidPackets.Load()
}

// AcceptRemoteOffer applies a client-generated SDP Offer (including ICE Restart offers) and returns the Server's SDP Answer.
func (s *BridgeSession) AcceptRemoteOffer(leg Leg, offerSDP string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return "", errors.New("bridge session closed")
	}

	pc := s.pcForLeg(leg)
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeOffer,
		SDP:  offerSDP,
	}); err != nil {
		return "", fmt.Errorf("set %s remote offer: %w", leg, err)
	}

	s.flushPendingICELocked(leg, pc)

	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		return "", fmt.Errorf("create %s answer: %w", leg, err)
	}
	if err := pc.SetLocalDescription(answer); err != nil {
		return "", fmt.Errorf("set %s local answer: %w", leg, err)
	}
	return answer.SDP, nil
}

// CreateServerOffer generates an SDP Offer from the Server toward the target leg (used for PushKit pre-negotiation or ICE restart).
func (s *BridgeSession) CreateServerOffer(leg Leg, iceRestart bool) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return "", errors.New("bridge session closed")
	}

	pc := s.pcForLeg(leg)
	var opts *webrtc.OfferOptions
	if iceRestart {
		opts = &webrtc.OfferOptions{ICERestart: true}
	}
	offer, err := pc.CreateOffer(opts)
	if err != nil {
		return "", fmt.Errorf("create %s server offer: %w", leg, err)
	}
	if err := pc.SetLocalDescription(offer); err != nil {
		return "", fmt.Errorf("set %s server local offer: %w", leg, err)
	}
	return offer.SDP, nil
}

// AcceptRemoteAnswer applies the client's SDP Answer to a previously issued Server SDP Offer.
func (s *BridgeSession) AcceptRemoteAnswer(leg Leg, answerSDP string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return errors.New("bridge session closed")
	}

	pc := s.pcForLeg(leg)
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeAnswer,
		SDP:  answerSDP,
	}); err != nil {
		return fmt.Errorf("set %s remote answer: %w", leg, err)
	}
	s.flushPendingICELocked(leg, pc)
	return nil
}

// AddRemoteICECandidate adds or queues a Trickle ICE candidate from the specified leg.
func (s *BridgeSession) AddRemoteICECandidate(leg Leg, ice *bridgev1.RtcIce) error {
	if ice == nil || ice.Candidate == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}

	mline := uint16(ice.SdpMlineIndex)
	init := webrtc.ICECandidateInit{
		Candidate:     ice.Candidate,
		SDPMLineIndex: &mline,
	}
	if ice.SdpMid != "" {
		mid := ice.SdpMid
		init.SDPMid = &mid
	}

	pc := s.pcForLeg(leg)
	if pc.RemoteDescription() == nil {
		if leg == LegAndroid {
			s.pendingAndroidICE = append(s.pendingAndroidICE, init)
		} else {
			s.pendingIOSICE = append(s.pendingIOSICE, init)
		}
		return nil
	}
	return pc.AddICECandidate(init)
}

func (s *BridgeSession) flushPendingICELocked(leg Leg, pc *webrtc.PeerConnection) {
	var list []webrtc.ICECandidateInit
	if leg == LegAndroid {
		list = s.pendingAndroidICE
		s.pendingAndroidICE = nil
	} else {
		list = s.pendingIOSICE
		s.pendingIOSICE = nil
	}
	for _, c := range list {
		if err := pc.AddICECandidate(c); err != nil {
			s.log.Warn("Failed adding queued ICE candidate", "call_id", s.CallID, "leg", leg.String(), "err", err)
		}
	}
}

func (s *BridgeSession) pcForLeg(leg Leg) *webrtc.PeerConnection {
	if leg == LegAndroid {
		return s.androidPC
	}
	return s.iosPC
}

// Close closes both PeerConnections idempotently.
func (s *BridgeSession) Close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	aPC := s.androidPC
	iPC := s.iosPC
	s.mu.Unlock()

	if aPC != nil {
		_ = aPC.Close()
	}
	if iPC != nil {
		_ = iPC.Close()
	}
}
