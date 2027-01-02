package media

import (
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"sync"
	"sync/atomic"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/pion/interceptor"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

const (
	// OpusFmtp enforces 20ms-friendly low-latency voice framing with In-band FEC and DTX.
	OpusFmtp           = "minptime=10;useinbandfec=1;usedtx=1"
	iceGatherWaitLimit = 150 * time.Millisecond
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

// TrackRTPSink receives raw zero-transcode Opus RTP packets when a leg needs cross-node federation forwarding.
type TrackRTPSink func(callID string, fromLeg Leg, rawRTP []byte)

// BridgeManagerConfig configures the Pion WebRTC B2BUA engine.
type BridgeManagerConfig struct {
	UDPListenAddr  string       // Optional single-port ICE UDP mux address (e.g. "0.0.0.0:3479" or "0.0.0.0:8443")
	TCPMuxListener net.Listener // Optional single-port ICE-TCP mux listener (demuxed from the `:8443`/`:9443` HTTPS/WSS port)
	PublicIPs      []string     // Optional NAT1To1 public IP mapping for server host candidates
	ICEServers     []webrtc.ICEServer
	OnLocalICE     ICECandidateSink
	OnLegState     StateChangeSink
	OnTrackRTP     TrackRTPSink
	// Diagnostics must be concurrency-safe and nonblocking. The call ID is
	// for correlation by the sink only and is never included in data.
	Diagnostics func(callID, event string, data any)
	Logger      *slog.Logger
}

// BridgeManager manages active per-call B2BUA WebRTC sessions.
type BridgeManager struct {
	cfg          BridgeManagerConfig
	api          *webrtc.API
	udpConn      *net.UDPConn
	udpMux       io.Closer
	tcpMux       io.Closer
	tcpListener  net.Listener
	boundPort    int
	boundTCPPort int
	mu           sync.RWMutex
	sessions     map[string]*BridgeSession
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
	var (
		udpConn      *net.UDPConn
		udpMux       io.Closer
		tcpMux       io.Closer
		boundPort    int
		boundTCPPort int
	)
	if cfg.UDPListenAddr != "" {
		udpAddr, err := net.ResolveUDPAddr("udp4", cfg.UDPListenAddr)
		if err != nil {
			return nil, fmt.Errorf("resolve webrtc udp addr %q: %w", cfg.UDPListenAddr, err)
		}
		udpConn, err = net.ListenUDP("udp4", udpAddr)
		if err != nil {
			return nil, fmt.Errorf("listen webrtc ice udp mux %q: %w", cfg.UDPListenAddr, err)
		}
		if la, ok := udpConn.LocalAddr().(*net.UDPAddr); ok {
			boundPort = la.Port
		}
		mux := webrtc.NewICEUDPMux(nil, udpConn)
		udpMux = mux
		settingEngine.SetICEUDPMux(mux)
		log.Info("Pion WebRTC single-port ICEUDPMux started", "listen", udpConn.LocalAddr().String())
	}
	if cfg.TCPMuxListener != nil {
		if ta, ok := cfg.TCPMuxListener.Addr().(*net.TCPAddr); ok {
			boundTCPPort = ta.Port
		}
		tMux := webrtc.NewICETCPMux(nil, cfg.TCPMuxListener, 32)
		tcpMux = tMux
		settingEngine.SetICETCPMux(tMux)
		settingEngine.SetNetworkTypes([]webrtc.NetworkType{
			webrtc.NetworkTypeUDP4,
			webrtc.NetworkTypeTCP4,
		})
		log.Info("Pion WebRTC single-port ICETCPMux enabled", "listen", cfg.TCPMuxListener.Addr().String())
	}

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
		cfg:          cfg,
		api:          api,
		udpConn:      udpConn,
		udpMux:       udpMux,
		tcpMux:       tcpMux,
		tcpListener:  cfg.TCPMuxListener,
		boundPort:    boundPort,
		boundTCPPort: boundTCPPort,
		sessions:     make(map[string]*BridgeSession),
	}, nil
}

// BoundUDPPort returns the single-port ICE UDP mux port if configured, or 0 when using ephemeral ports.
func (m *BridgeManager) BoundUDPPort() int {
	return m.boundPort
}

// BoundTCPPort returns the single-port ICE-TCP passive mux port if configured, or 0 when disabled.
func (m *BridgeManager) BoundTCPPort() int {
	return m.boundTCPPort
}

// ActiveMediaStats returns live non-sensitive RTP relay packet counters across all active B2BUA sessions.
func (m *BridgeManager) ActiveMediaStats() map[string]any {
	m.mu.RLock()
	defer m.mu.RUnlock()
	var andToIOS, iosToAnd uint64
	for _, s := range m.sessions {
		andToIOS += s.androidToIOSPackets.Load()
		iosToAnd += s.iosToAndroidPackets.Load()
	}
	return map[string]any{
		"media_sessions":            len(m.sessions),
		"rtp_android_to_ios_frames": andToIOS,
		"rtp_ios_to_android_frames": iosToAnd,
	}
}

// BridgeSession owns the Android and iOS PeerConnections for a single CallID and pumps RTP zero-copy.
type BridgeSession struct {
	CallID      string
	diagnostics *mediaDiagnostics

	mu        sync.Mutex
	closed    atomic.Bool
	androidPC *webrtc.PeerConnection
	iosPC     *webrtc.PeerConnection

	androidToIOS *webrtc.TrackLocalStaticRTP
	iosToAndroid *webrtc.TrackLocalStaticRTP

	pendingAndroidICE []webrtc.ICECandidateInit
	pendingIOSICE     []webrtc.ICECandidateInit

	iceMu           sync.Mutex
	localAndroidICE []*bridgev1.RtcIce
	localIOSICE     []*bridgev1.RtcIce

	onTrackRTP           TrackRTPSink
	forwardAndroidToPeer atomic.Bool
	forwardIOSToPeer     atomic.Bool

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

// CloseAll tears down all active media sessions and closes any shared ICE UDP mux socket.
func (m *BridgeManager) CloseAll() {
	m.mu.Lock()
	list := make([]*BridgeSession, 0, len(m.sessions))
	for id, s := range m.sessions {
		list = append(list, s)
		delete(m.sessions, id)
	}
	udpMux := m.udpMux
	udpConn := m.udpConn
	tcpMux := m.tcpMux
	tcpLn := m.tcpListener
	m.udpMux = nil
	m.udpConn = nil
	m.tcpMux = nil
	m.tcpListener = nil
	m.mu.Unlock()

	for _, s := range list {
		s.Close()
	}
	if tcpMux != nil {
		_ = tcpMux.Close()
	}
	if tcpLn != nil {
		_ = tcpLn.Close()
	}
	if udpMux != nil {
		_ = udpMux.Close()
	}
	if udpConn != nil {
		_ = udpConn.Close()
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
		androidPC:    androidPC,
		iosPC:        iosPC,
		androidToIOS: androidToIOS,
		iosToAndroid: iosToAndroid,
		onTrackRTP:   m.cfg.OnTrackRTP,
	}
	if m.cfg.Diagnostics != nil {
		sess.diagnostics = &mediaDiagnostics{start: time.Now(), emit: m.cfg.Diagnostics}
		sess.observeICE(LegAndroid, androidSender)
		sess.observeICE(LegIOS, iosSender)
	}

	// Drain incoming RTCP packets on both RTP senders so Pion interceptors stay healthy.
	go drainRTCP(iosSender)
	go drainRTCP(androidSender)

	// Zero-transcode RTP relay: Android cellular downlink -> iOS speaker (local leg and/or federated peer trunk)
	androidPC.OnTrack(func(remote *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		sess.pumpRTP(LegAndroid, remote, androidToIOS, &sess.androidToIOSPackets)
	})

	// Zero-transcode RTP relay: iOS microphone -> Android cellular uplink (local leg and/or federated peer trunk)
	iosPC.OnTrack(func(remote *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		sess.pumpRTP(LegIOS, remote, iosToAndroid, &sess.iosToAndroidPackets)
	})

	androidPC.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil || sess.closed.Load() {
			return
		}
		iceMsg := candidateToProto(callID, c)
		sess.recordLocalICE(LegAndroid, iceMsg)
		if m.cfg.OnLocalICE != nil {
			m.cfg.OnLocalICE(callID, LegAndroid, iceMsg)
		}
	})

	iosPC.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil || sess.closed.Load() {
			return
		}
		iceMsg := candidateToProto(callID, c)
		sess.recordLocalICE(LegIOS, iceMsg)
		if m.cfg.OnLocalICE != nil {
			m.cfg.OnLocalICE(callID, LegIOS, iceMsg)
		}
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

func candidateToProto(callID string, c *webrtc.ICECandidate) *bridgev1.RtcIce {
	init := c.ToJSON()
	mid := "0"
	if init.SDPMid != nil && *init.SDPMid != "" {
		mid = *init.SDPMid
	}
	mline := int32(0)
	if init.SDPMLineIndex != nil {
		mline = int32(*init.SDPMLineIndex)
	}
	return &bridgev1.RtcIce{
		CallId:        callID,
		Candidate:     init.Candidate,
		SdpMid:        mid,
		SdpMlineIndex: mline,
	}
}

func drainRTCP(sender *webrtc.RTPSender) {
	buf := make([]byte, 1500)
	for {
		if _, _, err := sender.Read(buf); err != nil {
			return
		}
	}
}

func (s *BridgeSession) pumpRTP(fromLeg Leg, src *webrtc.TrackRemote, dst *webrtc.TrackLocalStaticRTP, counter *atomic.Uint64) {
	var timing rtpTiming
	toLeg := LegIOS
	if fromLeg == LegIOS {
		toLeg = LegAndroid
	}
	for {
		pkt, _, err := src.ReadRTP()
		if err != nil {
			if s.diagnostics != nil && !errors.Is(err, io.EOF) && !s.closed.Load() {
				s.diagnostics.leg(fromLeg).readErrors.Add(1)
			}
			return
		}
		if s.closed.Load() {
			return
		}
		if s.diagnostics != nil {
			s.diagnostics.recordRTP(fromLeg, &timing, pkt)
		}
		// Strip hop-by-hop RTP header extensions negotiated independently per leg so Pion's egress
		// interceptors attach clean extension IDs without cross-leg ID collisions.
		outPkt := *pkt
		outPkt.Header.Extension = false
		outPkt.Header.ExtensionProfile = 0
		outPkt.Header.Extensions = nil

		forwardPeer := (fromLeg == LegAndroid && s.forwardAndroidToPeer.Load()) ||
			(fromLeg == LegIOS && s.forwardIOSToPeer.Load())
		if forwardPeer && s.onTrackRTP != nil {
			if rawBytes, mErr := outPkt.Marshal(); mErr == nil {
				s.onTrackRTP(s.CallID, fromLeg, rawBytes)
			}
		}

		if err := s.writeRTP(toLeg, dst, &outPkt); err != nil {
			if s.closed.Load() {
				return
			}
			// Keep pumping across transient egress gaps (e.g., during Wi-Fi <-> 5G ICE Restart or cross-node leg).
			if forwardPeer {
				counter.Add(1)
			}
			continue
		}
		counter.Add(1)
	}
}

// SetRemotePeerForward enables or disables zero-transcode RTP forwarding from a local WebRTC leg across the CN <-> Global peer trunk.
func (s *BridgeSession) SetRemotePeerForward(fromLeg Leg, enabled bool) {
	if fromLeg == LegAndroid {
		s.forwardAndroidToPeer.Store(enabled)
	} else if fromLeg == LegIOS {
		s.forwardIOSToPeer.Store(enabled)
	}
}

// InjectRemotePeerRTP injects a zero-transcode Opus RTP packet received from the federated peer server into the local egress leg.
func (s *BridgeSession) InjectRemotePeerRTP(toLeg Leg, rawRTP []byte) error {
	if s.closed.Load() || len(rawRTP) == 0 {
		return nil
	}
	var pkt rtp.Packet
	if err := pkt.Unmarshal(rawRTP); err != nil {
		return err
	}
	pkt.Header.Extension = false
	pkt.Header.ExtensionProfile = 0
	pkt.Header.Extensions = nil

	var dst *webrtc.TrackLocalStaticRTP
	var counter *atomic.Uint64
	if toLeg == LegIOS {
		dst = s.androidToIOS
		counter = &s.androidToIOSPackets
	} else {
		dst = s.iosToAndroid
		counter = &s.iosToAndroidPackets
	}
	if dst == nil {
		return nil
	}
	if err := s.writeRTP(toLeg, dst, &pkt); err != nil {
		return err
	}
	counter.Add(1)
	return nil
}

func (s *BridgeSession) recordLocalICE(leg Leg, ice *bridgev1.RtcIce) {
	s.iceMu.Lock()
	defer s.iceMu.Unlock()
	if leg == LegAndroid {
		s.localAndroidICE = append(s.localAndroidICE, ice)
	} else {
		s.localIOSICE = append(s.localIOSICE, ice)
	}
}

func (s *BridgeSession) resetLocalICE(leg Leg) {
	s.iceMu.Lock()
	defer s.iceMu.Unlock()
	if leg == LegAndroid {
		s.localAndroidICE = nil
	} else {
		s.localIOSICE = nil
	}
}

// LocalICECandidates returns a snapshot of server-gathered Trickle ICE candidates for replay to a newly connected peer.
func (s *BridgeSession) LocalICECandidates(leg Leg) []*bridgev1.RtcIce {
	s.iceMu.Lock()
	defer s.iceMu.Unlock()
	var src []*bridgev1.RtcIce
	if leg == LegAndroid {
		src = s.localAndroidICE
	} else {
		src = s.localIOSICE
	}
	out := make([]*bridgev1.RtcIce, len(src))
	copy(out, src)
	return out
}

// RelayStats returns forwarded RTP packet counts in both directions.
func (s *BridgeSession) RelayStats() (androidToIOS, iosToAndroid uint64) {
	return s.androidToIOSPackets.Load(), s.iosToAndroidPackets.Load()
}

// MediaProtocol reports only the selected ICE protocol, never candidate addresses.
func (s *BridgeSession) MediaProtocol(leg Leg) string {
	for _, sender := range s.pcForLeg(leg).GetSenders() {
		transport := sender.Transport()
		if transport == nil || transport.ICETransport() == nil {
			continue
		}
		pair, err := transport.ICETransport().GetSelectedCandidatePair()
		if err == nil && pair != nil && pair.Local != nil {
			switch pair.Local.Protocol {
			case webrtc.ICEProtocolUDP, webrtc.ICEProtocolTCP:
				return pair.Local.Protocol.String()
			}
		}
	}
	return "unknown"
}

// AcceptRemoteOffer applies a client-generated SDP Offer (including ICE Restart offers) and returns the Server's SDP Answer.
func (s *BridgeSession) AcceptRemoteOffer(leg Leg, offerSDP string) (string, error) {
	s.mu.Lock()
	if s.closed.Load() {
		s.mu.Unlock()
		return "", errors.New("bridge session closed")
	}

	pc := s.pcForLeg(leg)
	if pc.SignalingState() == webrtc.SignalingStateHaveLocalOffer {
		_ = pc.SetLocalDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeRollback})
	}
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeOffer,
		SDP:  offerSDP,
	}); err != nil {
		s.mu.Unlock()
		return "", fmt.Errorf("set %s remote offer: %w", leg, err)
	}

	s.flushPendingICELocked(leg, pc)
	s.resetLocalICE(leg)

	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		s.mu.Unlock()
		return "", fmt.Errorf("create %s answer: %w", leg, err)
	}
	gatherDone := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(answer); err != nil {
		s.mu.Unlock()
		return "", fmt.Errorf("set %s local answer: %w", leg, err)
	}
	s.mu.Unlock()

	waitForInitialGathering(gatherDone)

	s.mu.Lock()
	defer s.mu.Unlock()
	if ld := pc.LocalDescription(); ld != nil && ld.SDP != "" {
		return ld.SDP, nil
	}
	return answer.SDP, nil
}

// CreateServerOffer generates an SDP Offer from the Server toward the target leg (used for PushKit pre-negotiation or ICE restart).
func (s *BridgeSession) CreateServerOffer(leg Leg, iceRestart bool) (string, error) {
	s.mu.Lock()
	if s.closed.Load() {
		s.mu.Unlock()
		return "", errors.New("bridge session closed")
	}

	pc := s.pcForLeg(leg)
	switch pc.SignalingState() {
	case webrtc.SignalingStateHaveRemoteOffer:
		// Client is already negotiating an Offer (e.g. simultaneous client-initiated ICE restart); avoid SDP glare.
		s.mu.Unlock()
		return "", errors.New("remote offer negotiation already in flight")
	case webrtc.SignalingStateHaveLocalOffer:
		// An unanswered Server Offer is already active on this PeerConnection; return its authoritative LocalDescription
		// so re-transmissions match Pion's pending DTLS/ICE state without triggering InvalidModificationError.
		if ld := pc.LocalDescription(); ld != nil && ld.SDP != "" {
			sdp := ld.SDP
			s.mu.Unlock()
			return sdp, nil
		}
	}
	s.resetLocalICE(leg)

	var opts *webrtc.OfferOptions
	if iceRestart {
		opts = &webrtc.OfferOptions{ICERestart: true}
	}
	offer, err := pc.CreateOffer(opts)
	if err != nil {
		s.mu.Unlock()
		return "", fmt.Errorf("create %s server offer: %w", leg, err)
	}
	gatherDone := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(offer); err != nil {
		s.mu.Unlock()
		return "", fmt.Errorf("set %s server local offer: %w", leg, err)
	}
	s.mu.Unlock()

	waitForInitialGathering(gatherDone)

	s.mu.Lock()
	defer s.mu.Unlock()
	if ld := pc.LocalDescription(); ld != nil && ld.SDP != "" {
		return ld.SDP, nil
	}
	return offer.SDP, nil
}

func waitForInitialGathering(gatherDone <-chan struct{}) {
	timer := time.NewTimer(iceGatherWaitLimit)
	defer timer.Stop()
	select {
	case <-gatherDone:
	case <-timer.C:
	}
}

// AcceptRemoteAnswer applies the client's SDP Answer to a previously issued Server SDP Offer.
func (s *BridgeSession) AcceptRemoteAnswer(leg Leg, answerSDP string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed.Load() {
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
	if s.closed.Load() {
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
	if pc.RemoteDescription() == nil || pc.SignalingState() == webrtc.SignalingStateHaveLocalOffer {
		if leg == LegAndroid {
			s.pendingAndroidICE = append(s.pendingAndroidICE, init)
		} else {
			s.pendingIOSICE = append(s.pendingIOSICE, init)
		}
		return nil
	}
	err := pc.AddICECandidate(init)
	if err != nil && s.diagnostics != nil {
		s.diagnostics.leg(leg).iceAddErrors.Add(1)
	}
	return err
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
		if err := pc.AddICECandidate(c); err != nil && s.diagnostics != nil {
			s.diagnostics.leg(leg).iceAddErrors.Add(1)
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
	if !s.closed.CompareAndSwap(false, true) {
		return
	}
	s.mu.Lock()
	aPC := s.androidPC
	iPC := s.iosPC
	s.mu.Unlock()

	if aPC != nil {
		_ = aPC.Close()
	}
	if iPC != nil {
		_ = iPC.Close()
	}
	if d := s.diagnostics; d != nil {
		d.emit(s.CallID, "media_summary", d.summary())
	}
}
