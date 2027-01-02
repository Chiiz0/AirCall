package signaling

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/cellbridge/server/internal/diagnostics"
	"github.com/cellbridge/server/internal/media"
	"github.com/cellbridge/server/internal/pb"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/push"
	"github.com/cellbridge/server/internal/store"
	"github.com/google/uuid"
	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
	"google.golang.org/protobuf/proto"
)

const (
	DefaultParkingTimeout      = 35 * time.Second
	DefaultDialingTimeout      = 65 * time.Second
	DefaultAndroidOfflineGrace = 35 * time.Second
	DefaultMaxCallDuration     = 4 * time.Hour
	DefaultTurnRefreshInterval = 4 * time.Hour
	// DefaultRevocationInterval bounds how long a live session survives `devices revoke`, which runs in another process.
	DefaultRevocationInterval = 2 * time.Second
	wsWriteWait               = 10 * time.Second
	wsPongWait                = 55 * time.Second
	wsPingPeriod              = 20 * time.Second
	hangupRetentionMs         = 120_000
)

// HubConfig configures the signaling coordinator, dependencies, and timeouts.
type HubConfig struct {
	Diagnostics         *diagnostics.Recorder
	Auth                AuthConfig
	Cluster             ClusterConfig
	Store               *store.Store
	Media               *media.BridgeManager
	TURN                *media.EmbeddedTURN
	Push                *push.Sender
	ParkingTimeout      time.Duration
	DialingTimeout      time.Duration
	AndroidOfflineGrace time.Duration
	MaxCallDuration     time.Duration
	TurnRefreshInterval time.Duration
	RevocationInterval  time.Duration
	Logger              *slog.Logger
}

type activeCall struct {
	callID            string
	direction         string // "inbound" | "outbound"
	subID             int32
	slotIndex         int32
	simLabel          string
	remoteNumber      string
	state             bridgev1.CallState
	hangupReason      bridgev1.HangupReason
	iosSDPOffer       string
	startedAtMs       int64
	answeredAtMs      int64
	endedAtMs         int64
	parkingCancel     context.CancelFunc
	maxDurationCancel context.CancelFunc
	deliveredCancelTo map[string]bool
	androidDeviceID   string // Local Android carrying the cellular leg (empty until known)
	iosDeviceID       string // Local iPhone that answered or dialed (empty while ringing)
	remoteAndroidLeg  bool
	remoteIOSLeg      bool
	peerAudio         peerAudioCounters
	lastQualityAt     time.Time
}

func (c *activeCall) cancelTimersLocked() {
	if c.parkingCancel != nil {
		c.parkingCancel()
		c.parkingCancel = nil
	}
	if c.maxDurationCancel != nil {
		c.maxDurationCancel()
		c.maxDurationCancel = nil
	}
}

func (c *activeCall) toLogEntryLocked() *bridgev1.CallLogEntry {
	return &bridgev1.CallLogEntry{
		CallId:       c.callID,
		Direction:    c.direction,
		SubId:        c.subID,
		SlotIndex:    c.slotIndex,
		SimLabel:     c.simLabel,
		RemoteNumber: c.remoteNumber,
		FinalState:   c.state,
		HangupReason: c.hangupReason,
		StartedAtMs:  c.startedAtMs,
		AnsweredAtMs: c.answeredAtMs,
		EndedAtMs:    c.endedAtMs,
	}
}

type peerConn struct {
	id              string
	role            bridgev1.DeviceRole
	deviceID        string
	verifiedSubject string
	credentialFP    string
	formatAtom      atomic.Int32
	ws              *websocket.Conn
	sendCh          chan []byte
	closeOnce       sync.Once
	closedCh        chan struct{}
	lastAckSeq      atomic.Uint64
}

func (p *peerConn) getFormat() pb.WireFormat {
	return pb.WireFormat(p.formatAtom.Load())
}

func (p *peerConn) setFormat(f pb.WireFormat) {
	p.formatAtom.Store(int32(f))
}

func (p *peerConn) wsMessageType() int {
	if p.getFormat() == pb.WireFormatJSON {
		return websocket.TextMessage
	}
	return websocket.BinaryMessage
}

func (p *peerConn) close() {
	p.closeOnce.Do(func() {
		close(p.closedCh)
		_ = p.ws.Close()
	})
}

// Hub coordinates Android and iOS WebSocket sessions, call state machines, WebRTC signaling, and SMS persistence.
type Hub struct {
	cfg      HubConfig
	log      *slog.Logger
	upgrader websocket.Upgrader
	seqGen   atomic.Uint64
	closed   atomic.Bool
	pushWG   sync.WaitGroup

	mu                    sync.RWMutex
	peerInit              sync.Mutex
	clusterPeer           *clusterPeerConn
	androidPeers          map[string]*peerConn
	iosPeers              map[string]*peerConn
	calls                 map[string]*activeCall
	recentCanceled        map[string]*activeCall // Retained briefly so late PushKit-woken iOS gets immediate REMOTE_CANCEL
	earlyHangupTombstones map[string]int64       // Suppress late ringing and dial retries after hangup.
	latestSimStatus       *bridgev1.SimStatusSync
	shieldPolicy          *bridgev1.CallShieldPolicy
	recentCallerAttempts  map[string]int64
	webhookNegCache       map[string]int64
	offlineGraceCancel    context.CancelFunc
	turnRefreshCancel     context.CancelFunc
	lastThermalPush       time.Time
}

// NewHub constructs a new signaling Hub and wires local WebRTC ICE callbacks.
func NewHub(cfg HubConfig) *Hub {
	if cfg.ParkingTimeout <= 0 {
		cfg.ParkingTimeout = DefaultParkingTimeout
	}
	if cfg.DialingTimeout <= 0 {
		cfg.DialingTimeout = DefaultDialingTimeout
	}
	if cfg.AndroidOfflineGrace <= 0 {
		cfg.AndroidOfflineGrace = DefaultAndroidOfflineGrace
	}
	if cfg.MaxCallDuration <= 0 {
		cfg.MaxCallDuration = DefaultMaxCallDuration
	}
	if cfg.TurnRefreshInterval <= 0 {
		cfg.TurnRefreshInterval = DefaultTurnRefreshInterval
	}
	if cfg.RevocationInterval <= 0 {
		cfg.RevocationInterval = DefaultRevocationInterval
	}
	log := cfg.Logger
	if log == nil {
		log = slog.Default()
	}

	turnCtx, turnCancel := context.WithCancel(context.Background())
	h := &Hub{
		cfg: logCfg(cfg),
		log: log,
		upgrader: websocket.Upgrader{
			ReadBufferSize:  16 * 1024,
			WriteBufferSize: 16 * 1024,
			CheckOrigin:     func(r *http.Request) bool { return true },
		},
		androidPeers:          make(map[string]*peerConn),
		iosPeers:              make(map[string]*peerConn),
		calls:                 make(map[string]*activeCall),
		recentCanceled:        make(map[string]*activeCall),
		earlyHangupTombstones: make(map[string]int64),
		shieldPolicy:          DefaultCallShieldPolicy(),
		recentCallerAttempts:  make(map[string]int64),
		webhookNegCache:       make(map[string]int64),
		turnRefreshCancel:     turnCancel,
	}
	if cfg.Store != nil {
		if persistedStatus, err := cfg.Store.LoadLatestDeviceStatus(context.Background()); err == nil && persistedStatus != nil {
			h.latestSimStatus = persistedStatus
		}
		if persistedPolicy, err := cfg.Store.LoadCallShieldPolicy(context.Background()); err == nil && persistedPolicy != nil {
			h.shieldPolicy = SanitizeCallShieldPolicy(persistedPolicy)
		}
		h.attachSpamIntelTelemetry(context.Background(), h.shieldPolicy)
		go h.runPeriodicShieldFeedRefresh(turnCtx)
		go h.runRevocationWatch(turnCtx)
	}
	if cfg.TURN != nil {
		go h.runPeriodicTurnRefresh(turnCtx)
	}
	h.startOutboundPeerLoop(turnCtx)
	return h
}

func logCfg(cfg HubConfig) HubConfig {
	return cfg
}

// Close terminates all active call timers, closes connected WebSocket peers, and waits for in-flight APNs pushes.
func (h *Hub) Close() {
	if !h.closed.CompareAndSwap(false, true) {
		return
	}
	h.mu.Lock()
	var peers []*peerConn
	for _, p := range h.androidPeers {
		peers = append(peers, p)
	}
	for _, p := range h.iosPeers {
		peers = append(peers, p)
	}
	for _, c := range h.calls {
		c.cancelTimersLocked()
		h.cfg.Diagnostics.Record(c.callID, "shutdown", nil)
		h.recordPeerSummary(c, h.peerAudioSnapshotLocked(c))
	}
	if h.offlineGraceCancel != nil {
		h.offlineGraceCancel()
		h.offlineGraceCancel = nil
	}
	if h.turnRefreshCancel != nil {
		h.turnRefreshCancel()
		h.turnRefreshCancel = nil
	}
	h.androidPeers = make(map[string]*peerConn)
	h.iosPeers = make(map[string]*peerConn)
	h.calls = make(map[string]*activeCall)
	cPeer := h.clusterPeer
	h.clusterPeer = nil
	h.mu.Unlock()

	if cPeer != nil {
		cPeer.close()
	}
	for _, p := range peers {
		p.close()
	}
	h.pushWG.Wait()
}

// RuntimeStatus returns non-sensitive live connection and call metrics for /healthz monitoring.
func (h *Hub) RuntimeStatus() map[string]any {
	h.mu.RLock()
	localAndroid := len(h.androidPeers)
	localIOS := len(h.iosPeers)
	activeCalls := len(h.calls)
	peer := h.clusterPeer
	h.mu.RUnlock()

	peerConnected := false
	peerNodeID := ""
	peerRegion := ""
	peerAndroid := false
	peerIOS := false
	if peer != nil {
		peerConnected = true
		peer.mu.RLock()
		peerNodeID = peer.remoteNodeID
		peerRegion = peer.remoteRegion
		peerAndroid = peer.remoteAndroidAlive
		peerIOS = peer.remoteIOSAlive
		peer.mu.RUnlock()
	}

	status := map[string]any{
		"node_id":        h.nodeID(),
		"node_region":    h.cfg.Cluster.Region,
		"peer_connected": peerConnected,
		"peer_node_id":   peerNodeID,
		"peer_region":    peerRegion,
		"peer_host":      h.AlternatePublicHostPort(),
		"android_online": localAndroid > 0 || peerAndroid,
		"ios_online":     localIOS > 0 || peerIOS,
		"android_peers":  localAndroid,
		"ios_peers":      localIOS,
		"active_calls":   activeCalls,
	}
	if peer != nil {
		status["peer_control_chunks"] = peer.controlChunks.Load()
		peer.quic.addStatus(status)
		if rtt := peer.ping.rtt(time.Now()); rtt > 0 {
			status["peer_rtt_ms"] = rtt
		}
	}
	h.cfg.Diagnostics.Status(status)
	return status
}

// HandleLocalICE forwards server-gathered Pion Trickle ICE candidates over WebSocket to the matching endpoint.
func (h *Hub) HandleLocalICE(callID string, leg media.Leg, ice *bridgev1.RtcIce) {
	env := &bridgev1.Envelope{
		Type:       "rtc.ice",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload:    &bridgev1.Envelope_RtcIce{RtcIce: ice},
	}
	if leg == media.LegAndroid {
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, env)
	} else {
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, env)
	}
}

// HandleLegState logs WebRTC PeerConnection state transitions and triggers server-side ICE Restart on Failed legs.
func (h *Hub) HandleLegState(callID string, leg media.Leg, state webrtc.PeerConnectionState) {
	log := h.log
	if state == webrtc.PeerConnectionStateConnected && h.cfg.Media != nil {
		if sess, ok := h.cfg.Media.GetSession(callID); ok {
			log = log.With("media_protocol", sess.MediaProtocol(leg))
		}
	}
	h.cfg.Diagnostics.Record(callID, "leg_state", map[string]string{"leg": leg.String(), "state": state.String()})
	log.Info("WebRTC leg state changed", "trace", diagnostics.Trace(callID), "leg", leg.String(), "state", state.String())
	if state != webrtc.PeerConnectionStateFailed || h.cfg.Media == nil || h.closed.Load() {
		return
	}
	h.mu.RLock()
	c, active := h.calls[callID]
	isConnected := active && (c.state == bridgev1.CallState_CALL_STATE_ACTIVE || c.state == bridgev1.CallState_CALL_STATE_HOLDING)
	h.mu.RUnlock()
	if !isConnected {
		return
	}
	sess, ok := h.cfg.Media.GetSession(callID)
	if !ok {
		return
	}
	reOffer, err := sess.CreateServerOffer(leg, true)
	h.cfg.Diagnostics.Record(callID, "ice_restart", map[string]any{"leg": leg.String(), "offer_ready": err == nil && reOffer != ""})
	if err != nil || reOffer == "" {
		return
	}
	role := bridgev1.DeviceRole_DEVICE_ROLE_IOS
	if leg == media.LegAndroid {
		role = bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	}
	h.log.Warn("Initiating server-driven ICE restart for failed WebRTC leg", "trace", diagnostics.Trace(callID), "leg", leg.String())
	h.broadcastToRole(role, &bridgev1.Envelope{
		Type:       "rtc.sdp",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload: &bridgev1.Envelope_RtcSdp{
			RtcSdp: &bridgev1.RtcSdp{
				CallId:     callID,
				SdpType:    bridgev1.SdpType_SDP_TYPE_OFFER,
				Sdp:        reOffer,
				IceRestart: true,
			},
		},
	})
}

func (h *Hub) runPeriodicTurnRefresh(ctx context.Context) {
	ticker := time.NewTicker(h.cfg.TurnRefreshInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			h.PushFreshTurnCredentials()
		}
	}
}

// PushFreshTurnCredentials rotates short-lived HMAC TURN credentials to all connected Android & iOS peers
// so gateways running continuously for months never suffer 12h TURN credential expiration.
func (h *Hub) PushFreshTurnCredentials() int {
	if h.cfg.TURN == nil || h.closed.Load() {
		return 0
	}
	h.mu.RLock()
	peers := make([]*peerConn, 0, len(h.androidPeers)+len(h.iosPeers))
	for _, p := range h.androidPeers {
		peers = append(peers, p)
	}
	for _, p := range h.iosPeers {
		peers = append(peers, p)
	}
	h.mu.RUnlock()

	refreshed := 0
	for _, p := range peers {
		if h.sendToPeer(p, &bridgev1.Envelope{
			Type:       "turn.credentials",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_TurnCredentials{
				TurnCredentials: h.cfg.TURN.IssueCredentials(p.deviceID),
			},
		}) {
			refreshed++
		}
	}
	return refreshed
}

// ServeWS authenticates and upgrades an incoming HTTP request into a bidirectional signaling WebSocket.
func (h *Hub) ServeWS(w http.ResponseWriter, r *http.Request) {
	authPeer, err := AuthenticateRequest(h.cfg.Auth, r)
	if err != nil {
		h.log.Warn("Rejected unauthorized WebSocket request", "remote", r.RemoteAddr, "err", err)
		http.Error(w, "unauthorized: "+err.Error(), http.StatusUnauthorized)
		return
	}

	remoteIP := r.RemoteAddr
	if hostOnly, _, splitErr := net.SplitHostPort(r.RemoteAddr); splitErr == nil && hostOnly != "" {
		remoteIP = hostOnly
	}
	if h.cfg.Store != nil {
		revoked, revErr := h.cfg.Store.IsDeviceOrCredentialRevoked(
			r.Context(), authPeer.DeviceID, authPeer.VerifiedSubject, authPeer.CredentialFP,
		)
		if revErr != nil {
			// Fail closed: clients retry with backoff, whereas admitting a revoked device cannot be undone.
			h.log.Error("Revocation check failed; rejecting connection", "device_id", authPeer.DeviceID, "err", revErr)
			http.Error(w, "revocation check unavailable", http.StatusServiceUnavailable)
			return
		}
		if revoked {
			h.log.Warn("Rejected revoked device or credential",
				"device_id", authPeer.DeviceID, "subject", authPeer.VerifiedSubject, "remote", remoteIP)
			http.Error(w, "forbidden: device or credential has been revoked", http.StatusForbidden)
			return
		}
		roleName := "ios"
		if authPeer.Role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
			roleName = "android"
		}
		_ = h.cfg.Store.TouchPairedDevice(r.Context(), authPeer.DeviceID, roleName, authPeer.AuthMode, authPeer.CredentialFP, remoteIP)
	}

	wireFmt := pb.WireFormatProtobuf
	if strings.EqualFold(r.URL.Query().Get("format"), "json") {
		wireFmt = pb.WireFormatJSON
	}

	ws, err := h.upgrader.Upgrade(w, r, nil)
	if err != nil {
		h.log.Warn("WebSocket upgrade failed", "err", err)
		return
	}

	peer := &peerConn{
		id:              uuid.NewString(),
		role:            authPeer.Role,
		deviceID:        authPeer.DeviceID,
		verifiedSubject: authPeer.VerifiedSubject,
		credentialFP:    authPeer.CredentialFP,
		ws:              ws,
		sendCh:          make(chan []byte, 256),
		closedCh:        make(chan struct{}),
	}
	peer.setFormat(wireFmt)

	h.registerPeer(peer)
	h.log.Info("Peer connected",
		"role", peer.role.String(),
		"device_id", peer.deviceID,
		"auth", authPeer.AuthMode,
		"format", r.URL.Query().Get("format"))

	go h.writePump(peer)
	h.onPeerConnected(r.Context(), peer)
	h.readPump(peer)
}

// During an active call, record only the assigned endpoint. Before the
// first answer there can still be multiple eligible devices.
func (h *Hub) recordSignalPeerLocked(p *peerConn, connected bool) {
	if h.cfg.Diagnostics == nil || p.deviceID == "" {
		return
	}
	for _, c := range h.calls {
		role := ""
		switch {
		case p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID && p.deviceID == c.androidDeviceID:
			role = "android"
		case p.role == bridgev1.DeviceRole_DEVICE_ROLE_IOS && p.deviceID == c.iosDeviceID:
			role = "ios"
		default:
			continue
		}
		h.cfg.Diagnostics.Record(c.callID, "signal_peer", map[string]any{"role": role, "connected": connected})
	}
}

func (h *Hub) registerPeer(p *peerConn) {
	var stale []*peerConn
	h.mu.Lock()
	if p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		for id, existing := range h.androidPeers {
			if existing.deviceID == p.deviceID && id != p.id {
				stale = append(stale, existing)
				delete(h.androidPeers, id)
			}
		}
		h.androidPeers[p.id] = p
		if h.offlineGraceCancel != nil {
			h.offlineGraceCancel()
			h.offlineGraceCancel = nil
		}
	} else {
		for id, existing := range h.iosPeers {
			if existing.deviceID == p.deviceID && id != p.id {
				stale = append(stale, existing)
				delete(h.iosPeers, id)
			}
		}
		h.iosPeers[p.id] = p
	}
	h.recordSignalPeerLocked(p, true)
	h.mu.Unlock()

	for _, old := range stale {
		h.log.Info("Evicting superseded zombie WebSocket session for reconnecting device",
			"role", old.role.String(), "device_id", old.deviceID)
		old.close()
	}
	h.BroadcastLocalPresenceToPeer()
}

func (h *Hub) hasOtherLiveCallLocked(excludeCallID string) *activeCall {
	for id, c := range h.calls {
		if id != excludeCallID && c.state != bridgev1.CallState_CALL_STATE_ENDED {
			return c
		}
	}
	return nil
}

func (h *Hub) resolveSimMetaLocked(subID int32) (int32, string) {
	if h.latestSimStatus != nil {
		var matched *bridgev1.SimCardStatus
		for _, s := range h.latestSimStatus.GetSims() {
			if s.GetSubId() == subID {
				matched = s
				break
			}
		}
		if matched == nil && len(h.latestSimStatus.GetSims()) > 0 && subID <= 0 {
			matched = h.latestSimStatus.GetSims()[0]
		}
		if matched != nil {
			slot := matched.GetSlotIndex()
			if slot < 0 {
				slot = 0
			}
			tag := fmt.Sprintf("SIM%d", slot+1)
			carrier := strings.TrimSpace(matched.GetCarrierName())
			if carrier != "" && !strings.EqualFold(carrier, tag) {
				return slot, tag + " " + carrier
			}
			return slot, tag
		}
	}
	if subID > 0 {
		return 0, fmt.Sprintf("SIM%d", subID)
	}
	return 0, "SIM1"
}

func (h *Hub) unregisterPeer(p *peerConn) {
	var orphanedEntries []*bridgev1.CallLogEntry
	var orphanedIDs []string

	h.mu.Lock()
	wasRegistered := false
	if p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		if _, ok := h.androidPeers[p.id]; ok {
			wasRegistered = true
			delete(h.androidPeers, p.id)
		}
	} else {
		if _, ok := h.iosPeers[p.id]; ok {
			wasRegistered = true
			delete(h.iosPeers, p.id)
		}
	}
	if wasRegistered {
		h.recordSignalPeerLocked(p, false)
	}
	androidOnline := len(h.androidPeers) > 0
	peerAndroidOnline := false
	if h.clusterPeer != nil {
		h.clusterPeer.mu.RLock()
		peerAndroidOnline = h.clusterPeer.remoteAndroidAlive
		h.clusterPeer.mu.RUnlock()
	}
	if wasRegistered && p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID && !androidOnline && !peerAndroidOnline && !h.closed.Load() {
		nowMs := time.Now().UnixMilli()
		hasConnectedCall := false
		for id, c := range h.calls {
			switch c.state {
			case bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS,
				bridgev1.CallState_CALL_STATE_IOS_RINGING,
				bridgev1.CallState_CALL_STATE_DIALING,
				bridgev1.CallState_CALL_STATE_ALERTING,
				bridgev1.CallState_CALL_STATE_ANSWERING:
				c.cancelTimersLocked()
				c.state = bridgev1.CallState_CALL_STATE_ENDED
				c.hangupReason = bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER
				c.endedAtMs = nowMs
				c.deliveredCancelTo = make(map[string]bool)
				h.recentCanceled[id] = c
				orphanedEntries = append(orphanedEntries, c.toLogEntryLocked())
				orphanedIDs = append(orphanedIDs, id)
				h.removeEndedCallLocked(c)
			case bridgev1.CallState_CALL_STATE_ACTIVE,
				bridgev1.CallState_CALL_STATE_HOLDING:
				hasConnectedCall = true
			}
		}
		if hasConnectedCall {
			if h.offlineGraceCancel != nil {
				h.offlineGraceCancel()
			}
			graceCtx, graceCancel := context.WithCancel(context.Background())
			h.offlineGraceCancel = graceCancel
			go h.runAndroidOfflineGraceTimer(graceCtx)
		}
	}
	h.mu.Unlock()

	p.close()
	h.log.Info("Peer disconnected", "role", p.role.String(), "device_id", p.deviceID)

	for i, id := range orphanedIDs {
		if h.cfg.Media != nil {
			h.cfg.Media.CloseSession(id)
		}
		h.persistCallEntry(context.Background(), orphanedEntries[i])
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_CallHangup{
				CallHangup: &bridgev1.CallHangup{
					CallId: id,
					Reason: bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER,
					Detail: "Android gateway disconnected during call setup",
				},
			},
		})
	}

	if wasRegistered {
		h.BroadcastLocalPresenceToPeer()
	}

	if wasRegistered && p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID && !androidOnline && !peerAndroidOnline && !h.closed.Load() {
		// Notify connected iOS peers that the Android gateway went offline.
		alertEnv := &bridgev1.Envelope{
			Type:       "system.alert",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_SystemAlert{
				SystemAlert: &bridgev1.SystemAlert{
					AlertId:     uuid.NewString(),
					Severity:    "warning",
					Title:       fmt.Sprintf("安卓网关离线 (%s)", p.deviceID),
					Body:        "Android 蜂窝网关连接暂时中断，正在等待重连。",
					TimestampMs: time.Now().UnixMilli(),
				},
			},
		}
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, alertEnv)
		h.forwardEnvelopeToPeer(alertEnv, false)
	}
}

func (h *Hub) onPeerConnected(ctx context.Context, p *peerConn) {
	if p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		if h.cfg.TURN != nil {
			h.sendToPeer(p, &bridgev1.Envelope{
				Type:       "turn.credentials",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload: &bridgev1.Envelope_TurnCredentials{
					TurnCredentials: h.cfg.TURN.IssueCredentials(p.deviceID),
				},
			})
		}
		h.mu.RLock()
		curPolicy := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
		h.mu.RUnlock()
		if curPolicy != nil && curPolicy.UpdatedAtMs > 0 {
			h.sendToPeer(p, &bridgev1.Envelope{
				Type:       "shield.policy_sync",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload:    &bridgev1.Envelope_CallShieldPolicy{CallShieldPolicy: curPolicy},
			})
		}
		// Flush any outbound SMS queued while OnePlus 11 was temporarily offline.
		if h.cfg.Store != nil {
			pending, err := h.cfg.Store.ListPendingOutboundSMS(ctx, 100)
			if err == nil {
				for _, outSMS := range pending {
					if h.sendToPeer(p, &bridgev1.Envelope{
						Type:       "sms.outbound",
						SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
						Payload:    &bridgev1.Envelope_SmsOutbound{SmsOutbound: outSMS},
					}) {
						_ = h.cfg.Store.MarkOutboundSMSSentToAndroid(ctx, outSMS.MsgId)
					}
				}
			}
		}
		return
	}

	// iOS connected: push complete catch-up snapshot + any parked or early-cancelled call state!
	h.sendSyncSnapshot(ctx, p, 0)
}

func (h *Hub) sendSyncSnapshot(ctx context.Context, p *peerConn, sinceMs int64) {
	snap := &bridgev1.SyncSnapshot{
		AndroidOnline: h.isAndroidOnline(),
	}
	if h.cfg.TURN != nil {
		snap.TurnCredentials = h.cfg.TURN.IssueCredentials(p.deviceID)
	}
	if h.cfg.Store != nil {
		if st, err := h.cfg.Store.LoadLatestDeviceStatus(ctx); err == nil && st != nil {
			snap.LatestStatus = st
		}
		if unread, err := h.cfg.Store.ListUnackedOrRecentInboundSMS(ctx, sinceMs, 200); err == nil {
			snap.UnreadSms = unread
		}
		if calls, err := h.cfg.Store.ListRecentCalls(ctx, 0, 150); err == nil {
			snap.RecentCalls = calls
		}
	}
	h.mu.RLock()
	if h.shieldPolicy != nil {
		snap.CallShieldPolicy = proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
	}
	h.mu.RUnlock()
	if snap.CallShieldPolicy != nil {
		h.attachSpamIntelTelemetry(ctx, snap.CallShieldPolicy)
	}

	var immediateHangup *bridgev1.CallHangup
	var activeCallID string

	h.mu.Lock()
	// Prune stale recentCanceled records older than 60s.
	nowMs := time.Now().UnixMilli()
	for id, c := range h.recentCanceled {
		if nowMs-c.endedAtMs > 60_000 {
			delete(h.recentCanceled, id)
		}
	}
	for _, c := range h.calls {
		if c.state != bridgev1.CallState_CALL_STATE_ENDED {
			if c.state == bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS {
				c.state = bridgev1.CallState_CALL_STATE_IOS_RINGING
			}
			activeCallID = c.callID
			snap.ActiveCall = &bridgev1.ActiveCallSnapshot{
				CallId:          c.callID,
				State:           c.state,
				SubId:           c.subID,
				SlotIndex:       c.slotIndex,
				SimLabel:        c.simLabel,
				RemoteNumber:    c.remoteNumber,
				Direction:       c.direction,
				PendingSdpOffer: c.iosSDPOffer,
			}
			break
		}
	}
	if snap.ActiveCall == nil {
		// Deterministically pick the most recently cancelled call not yet delivered to this iOS device.
		var newest *activeCall
		for _, c := range h.recentCanceled {
			if c.deliveredCancelTo != nil && c.deliveredCancelTo[p.deviceID] {
				continue
			}
			if newest == nil || c.endedAtMs > newest.endedAtMs {
				newest = c
			}
		}
		if newest != nil {
			if newest.deliveredCancelTo == nil {
				newest.deliveredCancelTo = make(map[string]bool)
			}
			newest.deliveredCancelTo[p.deviceID] = true
			immediateHangup = &bridgev1.CallHangup{
				CallId: newest.callID,
				Reason: newest.hangupReason,
				Detail: "caller cancelled before iOS WebSocket attached",
			}
		}
	}
	h.mu.Unlock()

	h.sendToPeer(p, &bridgev1.Envelope{
		Type:       "sync.snapshot",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload:    &bridgev1.Envelope_SyncSnapshot{SyncSnapshot: snap},
	})

	// Replay cached server-gathered Trickle ICE candidates so PushKit-woken iOS never misses candidates.
	if activeCallID != "" && h.cfg.Media != nil {
		if sess, ok := h.cfg.Media.GetSession(activeCallID); ok {
			for _, ice := range sess.LocalICECandidates(media.LegIOS) {
				h.sendToPeer(p, &bridgev1.Envelope{
					Type:       "rtc.ice",
					SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
					Payload:    &bridgev1.Envelope_RtcIce{RtcIce: ice},
				})
			}
		}
	}

	// Critical PushKit rule: if caller cancelled while iOS was waking from PushKit, deliver
	// call.hangup(REMOTE_CANCEL) over WebSocket immediately after snapshot so CallKit/LCK stops ringing!
	if immediateHangup != nil {
		h.sendToPeer(p, &bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload:    &bridgev1.Envelope_CallHangup{CallHangup: immediateHangup},
		})
	}
}

func (h *Hub) readPump(p *peerConn) {
	defer h.unregisterPeer(p)

	p.ws.SetReadLimit(512 * 1024)
	_ = p.ws.SetReadDeadline(time.Now().Add(wsPongWait))
	p.ws.SetPongHandler(func(string) error {
		_ = p.ws.SetReadDeadline(time.Now().Add(wsPongWait))
		return nil
	})

	for {
		msgType, raw, err := p.ws.ReadMessage()
		if err != nil {
			return
		}
		_ = p.ws.SetReadDeadline(time.Now().Add(wsPongWait))

		inFmt := p.getFormat()
		if msgType == websocket.TextMessage {
			inFmt = pb.WireFormatJSON
			p.setFormat(pb.WireFormatJSON)
		} else if msgType == websocket.BinaryMessage {
			inFmt = pb.WireFormatProtobuf
			p.setFormat(pb.WireFormatProtobuf)
		}

		env, err := pb.DecodeEnvelope(raw, inFmt)
		if err != nil {
			h.log.Warn("Failed decoding signaling frame", "role", p.role.String(), "err", err)
			continue
		}
		if env.Ack > 0 {
			p.lastAckSeq.Store(env.Ack)
		}
		h.dispatchEnvelope(context.Background(), p, env)
	}
}

func (h *Hub) writePump(p *peerConn) {
	ticker := time.NewTicker(wsPingPeriod)
	defer func() {
		ticker.Stop()
		p.close()
	}()

	for {
		select {
		case <-p.closedCh:
			return
		case payload, ok := <-p.sendCh:
			if !ok {
				return
			}
			_ = p.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
			if err := p.ws.WriteMessage(p.wsMessageType(), payload); err != nil {
				return
			}
		case <-ticker.C:
			_ = p.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
			if err := p.ws.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		}
	}
}

func (h *Hub) sendToPeer(p *peerConn, env *bridgev1.Envelope) bool {
	cloned := &bridgev1.Envelope{
		Seq:         h.seqGen.Add(1),
		Ack:         env.Ack,
		MsgId:       env.MsgId,
		Type:        env.Type,
		TimestampMs: env.TimestampMs,
		SenderRole:  env.SenderRole,
		DeviceId:    env.DeviceId,
		Payload:     env.Payload,
	}
	encoded, err := pb.EncodeEnvelope(cloned, p.getFormat())
	if err != nil {
		h.log.Error("EncodeEnvelope failed", "type", env.Type, "err", err)
		return false
	}
	select {
	case <-p.closedCh:
		return false
	case p.sendCh <- encoded:
		return true
	default:
		if env.GetCallQuality() != nil {
			return false // Low-priority diagnostics never disconnect a busy phone.
		}
		h.log.Warn("Peer send buffer full, dropping slow client", "device_id", p.deviceID)
		p.close()
		return false
	}
}

func (h *Hub) broadcastToRole(role bridgev1.DeviceRole, env *bridgev1.Envelope) int {
	h.mu.RLock()
	var targets []*peerConn
	if role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		for _, p := range h.androidPeers {
			targets = append(targets, p)
		}
	} else {
		for _, p := range h.iosPeers {
			targets = append(targets, p)
		}
	}
	h.mu.RUnlock()

	sent := 0
	for _, p := range targets {
		if h.sendToPeer(p, env) {
			sent++
		}
	}
	return sent
}

func (h *Hub) broadcastToLocalRole(role bridgev1.DeviceRole, env *bridgev1.Envelope) int {
	return h.broadcastToRole(role, env)
}

func (h *Hub) isAndroidOnline() bool {
	h.mu.RLock()
	local := len(h.androidPeers) > 0
	h.mu.RUnlock()
	return local || h.isPeerAndroidOnline()
}

func (h *Hub) dispatchEnvelope(ctx context.Context, sender *peerConn, env *bridgev1.Envelope) {
	switch payload := env.Payload.(type) {
	case *bridgev1.Envelope_Heartbeat:
		h.sendToPeer(sender, &bridgev1.Envelope{
			Ack:        env.Seq,
			Type:       "pong",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_Heartbeat{
				Heartbeat: &bridgev1.Heartbeat{
					ClientTimeMs: payload.Heartbeat.ClientTimeMs,
					ServerTimeMs: time.Now().UnixMilli(),
				},
			},
		})

	case *bridgev1.Envelope_PushTokenRegister:
		if h.cfg.Store != nil && payload.PushTokenRegister != nil {
			r := payload.PushTokenRegister
			_ = h.cfg.Store.UpsertPushRegistration(ctx, store.PushRegistration{
				DeviceID:       sender.deviceID,
				VoIPPushToken:  r.VoipPushToken,
				AlertPushToken: r.AlertPushToken,
				BundleID:       r.BundleId,
				CallUIMode:     r.CallUiMode,
				Sandbox:        r.Sandbox,
			})
			h.TriggerClusterStateSync(ctx)
		}

	case *bridgev1.Envelope_SyncPull:
		since := int64(0)
		if payload.SyncPull != nil {
			since = payload.SyncPull.SinceTimestampMs
		}
		h.sendSyncSnapshot(ctx, sender, since)

	case *bridgev1.Envelope_SimStatusSync:
		h.handleSimStatusSync(ctx, payload.SimStatusSync)

	case *bridgev1.Envelope_CallInboundRinging:
		h.handleCallInboundRinging(ctx, sender, payload.CallInboundRinging)

	case *bridgev1.Envelope_CallAnswer:
		h.handleCallAnswer(ctx, sender, payload.CallAnswer)

	case *bridgev1.Envelope_CallReject:
		h.handleCallReject(ctx, sender, payload.CallReject)

	case *bridgev1.Envelope_CallDial:
		h.handleCallDial(ctx, sender, payload.CallDial)

	case *bridgev1.Envelope_CallDtmf:
		h.handleCallDTMF(sender, payload.CallDtmf)

	case *bridgev1.Envelope_CallQuality:
		h.handleCallQuality(sender, payload.CallQuality)

	case *bridgev1.Envelope_CallHold:
		h.handleCallHold(ctx, sender, payload.CallHold)

	case *bridgev1.Envelope_CallHangup:
		h.handleCallHangup(ctx, sender, payload.CallHangup)

	case *bridgev1.Envelope_CallStateChanged:
		h.handleCallStateChanged(ctx, sender, payload.CallStateChanged)

	case *bridgev1.Envelope_RtcSdp:
		h.handleRtcSDP(sender, payload.RtcSdp)

	case *bridgev1.Envelope_RtcIce:
		h.handleRtcICE(sender, payload.RtcIce)

	case *bridgev1.Envelope_SmsInbound:
		h.handleSMSInbound(ctx, sender, env.Seq, payload.SmsInbound)

	case *bridgev1.Envelope_SmsAck:
		if h.cfg.Store != nil && payload.SmsAck != nil {
			_ = h.cfg.Store.AckInboundSMS(ctx, payload.SmsAck.MsgId)
			h.forwardEnvelopeToPeer(env, false)
		}

	case *bridgev1.Envelope_SmsOutbound:
		h.handleSMSOutbound(ctx, sender, payload.SmsOutbound)

	case *bridgev1.Envelope_SmsSendResult:
		h.handleSMSSendResult(ctx, payload.SmsSendResult)

	case *bridgev1.Envelope_DeviceCommand:
		cmdEnv := &bridgev1.Envelope{
			Type:       "device.command",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
			Payload:    &bridgev1.Envelope_DeviceCommand{DeviceCommand: payload.DeviceCommand},
		}
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, cmdEnv)
		h.forwardEnvelopeToPeer(cmdEnv, false)

	case *bridgev1.Envelope_DeviceCommandResult:
		resEnv := &bridgev1.Envelope{
			Type:       "device.command_result",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			Payload:    &bridgev1.Envelope_DeviceCommandResult{DeviceCommandResult: payload.DeviceCommandResult},
		}
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, resEnv)
		h.forwardEnvelopeToPeer(resEnv, false)

	case *bridgev1.Envelope_SystemAlert:
		h.handleSystemAlert(ctx, payload.SystemAlert)

	case *bridgev1.Envelope_CallShieldPolicy:
		h.handleCallShieldPolicy(ctx, sender, env.Type, payload.CallShieldPolicy)

	case *bridgev1.Envelope_CallIntercepted:
		h.handleCallIntercepted(ctx, payload.CallIntercepted)

	case *bridgev1.Envelope_ShieldLookupRequest:
		h.handleShieldLookupRequest(ctx, sender, payload.ShieldLookupRequest)

	case *bridgev1.Envelope_ShieldIntelReport:
		h.handleShieldIntelReport(ctx, sender, payload.ShieldIntelReport)
	}
}

func stringSlicesEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func (h *Hub) handleCallShieldPolicy(ctx context.Context, sender *peerConn, envType string, incoming *bridgev1.CallShieldPolicy) {
	if incoming == nil {
		return
	}
	sanitized := SanitizeCallShieldPolicy(incoming)
	nowMs := time.Now().UnixMilli()

	h.mu.Lock()
	// One-time Android OEM migration should only seed the server when no user policy has been configured yet.
	if envType == "shield.policy_migrate_if_unset" && h.shieldPolicy != nil && h.shieldPolicy.UpdatedAtMs > 0 {
		cur := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
		h.mu.Unlock()
		h.attachSpamIntelTelemetry(ctx, cur)
		if sender != nil {
			h.sendToPeer(sender, &bridgev1.Envelope{
				Type:       "shield.policy_sync",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload:    &bridgev1.Envelope_CallShieldPolicy{CallShieldPolicy: cur},
			})
		}
		return
	}

	var prevFeeds []string
	if h.shieldPolicy != nil {
		prevFeeds = append(prevFeeds, h.shieldPolicy.RemoteFeedUrls...)
		// Preserve iPhone-configured cloud intelligence settings when Android uploads an OEM local rule change.
		if sender != nil && sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID && h.shieldPolicy.UpdatedAtMs > 0 {
			sanitized.CloudLookupEnabled = h.shieldPolicy.CloudLookupEnabled
			sanitized.FederatedLearningEnabled = h.shieldPolicy.FederatedLearningEnabled
			if len(sanitized.RemoteFeedUrls) == 0 && len(h.shieldPolicy.RemoteFeedUrls) > 0 {
				sanitized.RemoteFeedUrls = append([]string(nil), h.shieldPolicy.RemoteFeedUrls...)
			}
			if sanitized.CustomLookupWebhookUrl == "" && h.shieldPolicy.CustomLookupWebhookUrl != "" {
				sanitized.CustomLookupWebhookUrl = h.shieldPolicy.CustomLookupWebhookUrl
			}
			sanitized.FeedRefreshIntervalHours = h.shieldPolicy.FeedRefreshIntervalHours
		}
	}

	feedsChanged := (sender == nil || sender.role != bridgev1.DeviceRole_DEVICE_ROLE_ANDROID) &&
		!stringSlicesEqual(prevFeeds, sanitized.RemoteFeedUrls)

	sanitized.UpdatedAtMs = nowMs
	h.shieldPolicy = sanitized
	h.mu.Unlock()

	if h.cfg.Store != nil && len(sanitized.WhitelistNumbers) > 0 {
		_ = h.cfg.Store.DeleteSpamIntelForWhitelist(ctx, sanitized.WhitelistNumbers)
	}

	if envType == "shield.feed_refresh" || (feedsChanged && len(sanitized.RemoteFeedUrls) > 0) {
		h.RefreshRemoteShieldFeeds(ctx)
	} else if feedsChanged && len(sanitized.RemoteFeedUrls) == 0 && h.cfg.Store != nil {
		_ = h.cfg.Store.ReplaceRemoteFeedSpamIntel(ctx, nil, nowMs, "未配置远程规则订阅源")
	}

	h.mu.Lock()
	h.attachSpamIntelTelemetry(ctx, h.shieldPolicy)
	broadcastCopy := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
	h.mu.Unlock()

	if h.cfg.Store != nil {
		if err := h.cfg.Store.SaveCallShieldPolicy(ctx, broadcastCopy); err != nil {
			h.log.Warn("Failed saving CallShieldPolicy", "err", err)
		}
	}

	syncEnv := &bridgev1.Envelope{
		Type:        "shield.policy_sync",
		TimestampMs: nowMs,
		SenderRole:  bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload:     &bridgev1.Envelope_CallShieldPolicy{CallShieldPolicy: broadcastCopy},
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, syncEnv)
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, syncEnv)
	h.forwardEnvelopeToPeer(syncEnv, false)
}

func (h *Hub) handleCallIntercepted(ctx context.Context, entry *bridgev1.CallLogEntry) {
	h.handleCallInterceptedInternal(ctx, entry, false)
}

func (h *Hub) handleCallInterceptedInternal(ctx context.Context, entry *bridgev1.CallLogEntry, fromPeer bool) {
	if entry == nil {
		return
	}
	nowMs := time.Now().UnixMilli()
	canonical := proto.Clone(entry).(*bridgev1.CallLogEntry)
	if canonical.CallId == "" {
		canonical.CallId = uuid.NewString()
	}
	if canonical.Direction == "" {
		canonical.Direction = "inbound"
	}
	if canonical.SimLabel == "" {
		slot, label := h.resolveSimLabel(canonical.SubId, canonical.SlotIndex)
		canonical.SlotIndex = slot
		canonical.SimLabel = label
	}
	canonical.FinalState = bridgev1.CallState_CALL_STATE_ENDED
	canonical.HangupReason = bridgev1.HangupReason_HANGUP_REASON_SPAM_INTERCEPTED
	if canonical.StartedAtMs <= 0 {
		canonical.StartedAtMs = nowMs
	}
	if canonical.EndedAtMs <= 0 {
		canonical.EndedAtMs = canonical.StartedAtMs
	}

	// Track caller attempt timestamp so 3-minute repeated-call breakthrough works symmetrically on server too.
	normCaller := store.NormalizePhoneNumber(canonical.RemoteNumber)
	if normCaller != "" {
		h.mu.Lock()
		h.pruneCallerAttemptsLocked(nowMs)
		h.recentCallerAttempts[fmt.Sprintf("%d|%s", canonical.SlotIndex, normCaller)] = canonical.StartedAtMs
		h.mu.Unlock()
	}

	inserted := true
	if h.cfg.Store != nil {
		ok, saved, err := h.cfg.Store.SaveInterceptedCall(ctx, canonical)
		if err != nil {
			h.log.Warn("SaveInterceptedCall error", "err", err)
		} else {
			inserted = ok
			if saved != nil {
				canonical = saved
			}
		}
	}
	if !inserted {
		return
	}
	h.log.Info("Inbound call intercepted by Call Shield", "trace", diagnostics.Trace(canonical.CallId))
	h.cfg.Diagnostics.Record(canonical.CallId, "shield_intercept", nil)

	intEnv := &bridgev1.Envelope{
		Type:        "call.intercepted",
		TimestampMs: nowMs,
		SenderRole:  bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload:     &bridgev1.Envelope_CallIntercepted{CallIntercepted: canonical},
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, intEnv)
	if !fromPeer {
		h.forwardEnvelopeToPeer(intEnv, false)
	}

	// Plan C Federated Spam Learning: when an OEM cloud mark (e.g. OnePlus 11 ColorOS / Ted cloud DB)
	// intercepts a confirmed spam caller, automatically deposit it into the shared Cloud Spam Intelligence DB
	// so non-ColorOS gateways (Pixel / LineageOS / Samsung) block that number too!
	if canonical.InterceptRule == "OEM_CLOUD_MARK" && normCaller != "" && h.cfg.Store != nil {
		h.mu.RLock()
		fedEnabled := h.shieldPolicy == nil || h.shieldPolicy.FederatedLearningEnabled
		whitelisted := matchesNumberList(canonical.RemoteNumber, h.shieldPolicy.GetWhitelistNumbers())
		h.mu.RUnlock()
		if fedEnabled && !whitelisted {
			added, err := h.cfg.Store.UpsertFederatedSpamIntel(ctx, []store.SpamIntelRecord{{
				Pattern:  normCaller,
				IsPrefix: false,
				Category: "OEM_CLOUD_MARK",
				Label:    "ColorOS 系统云端标记自动沉淀",
				Source:   "federated_oem",
			}}, FederatedSpamTTLMs)
			if err == nil && added > 0 {
				h.broadcastUpdatedPolicyTelemetry(ctx)
			}
		}
	}
}

func (h *Hub) resolveSimLabel(subID int32, fallbackSlot int32) (int32, string) {
	h.mu.RLock()
	defer h.mu.RUnlock()
	if subID > 0 {
		return h.resolveSimMetaLocked(subID)
	}
	if h.latestSimStatus != nil {
		for _, s := range h.latestSimStatus.GetSims() {
			if s.GetSlotIndex() == fallbackSlot {
				tag := fmt.Sprintf("SIM%d", fallbackSlot+1)
				if c := strings.TrimSpace(s.GetCarrierName()); c != "" {
					return fallbackSlot, tag + " " + c
				}
				return fallbackSlot, tag
			}
		}
	}
	return fallbackSlot, fmt.Sprintf("SIM%d", fallbackSlot+1)
}

func (h *Hub) pruneCallerAttemptsLocked(nowMs int64) {
	for k, ts := range h.recentCallerAttempts {
		if nowMs-ts > RepeatedCallBreakthroughWindowMs {
			delete(h.recentCallerAttempts, k)
		}
	}
}

func (h *Hub) evaluateServerShield(slotIndex int32, subID int32, callerNumber string, nowMs int64) ShieldDecision {
	normCaller := store.NormalizePhoneNumber(callerNumber)
	key := fmt.Sprintf("%d|%s", slotIndex, normCaller)

	h.mu.Lock()
	h.pruneCallerAttemptsLocked(nowMs)
	lastTs, seenBefore := h.recentCallerAttempts[key]
	repeated := normCaller != "" && seenBefore && (nowMs-lastTs <= RepeatedCallBreakthroughWindowMs)
	if normCaller != "" {
		h.recentCallerAttempts[key] = nowMs
	}
	pol := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
	h.mu.Unlock()

	return h.EvaluateFullShieldWithCloudIntel(context.Background(), pol, slotIndex, subID, callerNumber, repeated, nowMs, true)
}

func (h *Hub) handleSimStatusSync(ctx context.Context, st *bridgev1.SimStatusSync) {
	if st == nil {
		return
	}
	h.mu.Lock()
	h.latestSimStatus = st
	h.mu.Unlock()
	if h.cfg.Store != nil {
		_ = h.cfg.Store.SaveDeviceStatus(ctx, st)
	}
	simEnv := &bridgev1.Envelope{
		Type:       "sim.status_sync",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_SimStatusSync{SimStatusSync: st},
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, simEnv)
	h.forwardEnvelopeToPeer(simEnv, false)

	// Thermal safety check: push high-priority alert if Android gateway battery >= 42.0°C (rate-limited to 10m).
	if st.Battery != nil && st.Battery.TemperatureC >= 42.0 {
		h.mu.Lock()
		shouldPush := time.Since(h.lastThermalPush) > 10*time.Minute
		if shouldPush {
			h.lastThermalPush = time.Now()
		}
		h.mu.Unlock()
		if shouldPush {
			modelLabel := strings.TrimSpace(st.GetDeviceModel())
			if modelLabel == "" {
				modelLabel = "安卓网关"
			}
			bodyText := fmt.Sprintf("当前电池温度 %.1f°C (>=42°C)，已自动切断充电回路。", st.Battery.TemperatureC)
			if st.Battery.GetChgNodePath() == "UNSUPPORTED" {
				bodyText = fmt.Sprintf("当前电池温度 %.1f°C (>=42°C)，请注意网关散热环境。", st.Battery.TemperatureC)
			}
			alert := &bridgev1.SystemAlert{
				AlertId:     uuid.NewString(),
				Severity:    "critical",
				Title:       fmt.Sprintf("%s 高温保护触发", modelLabel),
				Body:        bodyText,
				TimestampMs: time.Now().UnixMilli(),
			}
			h.handleSystemAlert(ctx, alert)
		}
	}
}

func (h *Hub) runAndroidOfflineGraceTimer(ctx context.Context) {
	timer := time.NewTimer(h.cfg.AndroidOfflineGrace)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return
	case <-timer.C:
		var expiredEntries []*bridgev1.CallLogEntry
		var expiredIDs []string

		h.mu.Lock()
		if len(h.androidPeers) > 0 || h.closed.Load() {
			h.mu.Unlock()
			return
		}
		nowMs := time.Now().UnixMilli()
		for id, c := range h.calls {
			c.cancelTimersLocked()
			c.state = bridgev1.CallState_CALL_STATE_ENDED
			c.hangupReason = bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER
			c.endedAtMs = nowMs
			expiredEntries = append(expiredEntries, c.toLogEntryLocked())
			expiredIDs = append(expiredIDs, id)
			h.removeEndedCallLocked(c)
		}
		h.mu.Unlock()

		for i, id := range expiredIDs {
			if h.cfg.Media != nil {
				h.cfg.Media.CloseSession(id)
			}
			h.persistCallEntry(context.Background(), expiredEntries[i])
			h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
				Type:       "call.hangup",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload: &bridgev1.Envelope_CallHangup{
					CallHangup: &bridgev1.CallHangup{
						CallId: id,
						Reason: bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER,
						Detail: "Android gateway remained offline past grace window",
					},
				},
			})
		}
	}
}

func (h *Hub) startMaxCallDurationLocked(c *activeCall) {
	if c.maxDurationCancel != nil {
		return
	}
	maxCtx, maxCancel := context.WithCancel(context.Background())
	c.maxDurationCancel = maxCancel
	callID := c.callID
	go func() {
		timer := time.NewTimer(h.cfg.MaxCallDuration)
		defer timer.Stop()
		select {
		case <-maxCtx.Done():
			return
		case <-timer.C:
			h.mu.Lock()
			cur, ok := h.calls[callID]
			if !ok {
				h.mu.Unlock()
				return
			}
			cur.cancelTimersLocked()
			cur.state = bridgev1.CallState_CALL_STATE_ENDED
			cur.hangupReason = bridgev1.HangupReason_HANGUP_REASON_NORMAL_CLEARING
			cur.endedAtMs = time.Now().UnixMilli()
			logEntry := cur.toLogEntryLocked()
			h.removeEndedCallLocked(cur)
			h.mu.Unlock()

			if h.cfg.Media != nil {
				h.cfg.Media.CloseSession(callID)
			}
			h.persistCallEntry(context.Background(), logEntry)
			hangup := &bridgev1.CallHangup{
				CallId: callID,
				Reason: bridgev1.HangupReason_HANGUP_REASON_NORMAL_CLEARING,
				Detail: "Max call safety duration reached",
			}
			h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
				Type:       "call.hangup",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload:    &bridgev1.Envelope_CallHangup{CallHangup: hangup},
			})
			h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
				Type:       "call.hangup",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload:    &bridgev1.Envelope_CallHangup{CallHangup: hangup},
			})
		}
	}()
}

func (h *Hub) handleCallInboundRinging(ctx context.Context, androidPeer *peerConn, msg *bridgev1.CallInboundRinging) {
	if msg == nil || msg.CallId == "" {
		return
	}
	nowMs := time.Now().UnixMilli()

	h.cfg.Diagnostics.Record(msg.CallId, "inbound_start", map[string]bool{"via_peer": false})
	// Guard against sub-100ms 1-ring race where call.hangup arrived ahead of async call.inbound_ringing!
	h.mu.Lock()
	if tombAt, canceledFirst := h.earlyHangupTombstones[msg.CallId]; canceledFirst {
		delete(h.earlyHangupTombstones, msg.CallId)
		if nowMs-tombAt <= hangupRetentionMs {
			h.mu.Unlock()
			h.log.Info("Suppressing late call.inbound_ringing for already-disconnected call",
				"trace", diagnostics.Trace(msg.CallId))
			h.persistCallEntry(ctx, &bridgev1.CallLogEntry{
				CallId:       msg.CallId,
				Direction:    "inbound",
				SubId:        msg.SubId,
				SlotIndex:    msg.SlotIndex,
				SimLabel:     msg.SimLabel,
				RemoteNumber: msg.CallerNumber,
				FinalState:   bridgev1.CallState_CALL_STATE_ENDED,
				HangupReason: bridgev1.HangupReason_HANGUP_REASON_REMOTE_CANCEL,
				StartedAtMs:  nowMs,
				EndedAtMs:    nowMs,
			})
			return
		}
	}
	busyCall := h.hasOtherLiveCallLocked(msg.CallId)
	h.mu.Unlock()

	// Server-side Call Shield defense-in-depth: intercept before allocating WebRTC or firing PushKit VoIP wake!
	if shieldDec := h.evaluateServerShield(msg.SlotIndex, msg.SubId, msg.CallerNumber, nowMs); shieldDec.Blocked {
		if androidPeer != nil {
			h.sendToPeer(androidPeer, &bridgev1.Envelope{
				Type:       "call.reject",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload: &bridgev1.Envelope_CallReject{
					CallReject: &bridgev1.CallReject{
						CallId: msg.CallId,
						Reason: bridgev1.HangupReason_HANGUP_REASON_SPAM_INTERCEPTED,
					},
				},
			})
		}
		h.handleCallIntercepted(ctx, &bridgev1.CallLogEntry{
			CallId:          msg.CallId,
			Direction:       "inbound",
			SubId:           msg.SubId,
			SlotIndex:       msg.SlotIndex,
			SimLabel:        msg.SimLabel,
			RemoteNumber:    msg.CallerNumber,
			FinalState:      bridgev1.CallState_CALL_STATE_ENDED,
			HangupReason:    bridgev1.HangupReason_HANGUP_REASON_SPAM_INTERCEPTED,
			StartedAtMs:     nowMs,
			EndedAtMs:       nowMs,
			InterceptRule:   shieldDec.Rule,
			InterceptDetail: shieldDec.Detail,
		})
		return
	}
	if busyCall != nil {
		h.log.Info("Auto-rejecting concurrent second inbound call while busy",
			"trace", diagnostics.Trace(msg.CallId), "active_trace", diagnostics.Trace(busyCall.callID))
		h.persistCallEntry(ctx, &bridgev1.CallLogEntry{
			CallId:       msg.CallId,
			Direction:    "inbound",
			SubId:        msg.SubId,
			SlotIndex:    msg.SlotIndex,
			SimLabel:     msg.SimLabel,
			RemoteNumber: msg.CallerNumber,
			FinalState:   bridgev1.CallState_CALL_STATE_ENDED,
			HangupReason: bridgev1.HangupReason_HANGUP_REASON_USER_BUSY,
			StartedAtMs:  nowMs,
			EndedAtMs:    nowMs,
		})
		if androidPeer != nil {
			h.sendToPeer(androidPeer, &bridgev1.Envelope{
				Type:       "call.reject",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload: &bridgev1.Envelope_CallReject{
					CallReject: &bridgev1.CallReject{
						CallId: msg.CallId,
						Reason: bridgev1.HangupReason_HANGUP_REASON_USER_BUSY,
					},
				},
			})
		}
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "system.alert",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_SystemAlert{
				SystemAlert: &bridgev1.SystemAlert{
					AlertId:     uuid.NewString(),
					Severity:    "info",
					Title:       "通话中第二路来电已拒接",
					Body:        fmt.Sprintf("[%s] %s 在您通话期间来电，已自动返回忙线以保护当前通话。", msg.SimLabel, msg.CallerNumber),
					TimestampMs: nowMs,
				},
			},
		})
		return
	}

	var iosOfferSDP string
	if h.cfg.Media != nil {
		sess, err := h.cfg.Media.GetOrCreateSession(msg.CallId)
		if err != nil {
			h.cfg.Diagnostics.Record(msg.CallId, "media_setup", map[string]bool{"ok": false})
			h.log.Error("Failed allocating WebRTC BridgeSession", "trace", diagnostics.Trace(msg.CallId), "err_type", fmt.Sprintf("%T", err))
		} else {
			// Negotiate Android uplink in muted standby if SDP Offer was attached.
			if msg.SdpOffer != "" {
				ans, err := sess.AcceptRemoteOffer(media.LegAndroid, msg.SdpOffer)
				h.cfg.Diagnostics.Record(msg.CallId, "media_setup", map[string]any{"leg": "android", "ok": err == nil})
				if err == nil {
					h.sendToPeer(androidPeer, &bridgev1.Envelope{
						Type:       "rtc.sdp",
						SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
						Payload: &bridgev1.Envelope_RtcSdp{
							RtcSdp: &bridgev1.RtcSdp{
								CallId:  msg.CallId,
								SdpType: bridgev1.SdpType_SDP_TYPE_ANSWER,
								Sdp:     ans,
							},
						},
					})
				} else {
					h.log.Warn("AcceptRemoteOffer(Android) failed", "trace", diagnostics.Trace(msg.CallId), "err_type", fmt.Sprintf("%T", err))
				}
			}
			// Pre-generate Server SDP Offer for iOS to accelerate PushKit wakeup handshake (<500ms).
			if offer, err := sess.CreateServerOffer(media.LegIOS, false); err == nil {
				iosOfferSDP = offer
			}
			h.cfg.Diagnostics.Record(msg.CallId, "media_setup", map[string]any{"leg": "ios", "ok": iosOfferSDP != ""})
			// If a sibling cluster node is peered, enable standby cross-node RTP forwarding until we know which node iOS answers on.
			if h.isPeerConnected() {
				sess.SetRemotePeerForward(media.LegAndroid, true)
			}
		}
	}

	parkCtx, parkCancel := context.WithCancel(context.Background())
	call := &activeCall{
		callID:        msg.CallId,
		direction:     "inbound",
		subID:         msg.SubId,
		slotIndex:     msg.SlotIndex,
		simLabel:      msg.SimLabel,
		remoteNumber:  msg.CallerNumber,
		state:         bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS,
		iosSDPOffer:   iosOfferSDP,
		startedAtMs:   nowMs,
		parkingCancel: parkCancel,
	}
	if androidPeer != nil {
		call.androidDeviceID = androidPeer.deviceID
	}

	h.mu.Lock()
	if prev, exists := h.calls[msg.CallId]; exists {
		prev.cancelTimersLocked()
	}
	h.calls[msg.CallId] = call
	iosConnected := len(h.iosPeers) > 0
	if iosConnected {
		call.state = bridgev1.CallState_CALL_STATE_IOS_RINGING
	}
	logEntry := call.toLogEntryLocked()
	h.mu.Unlock()

	h.persistCallEntry(ctx, logEntry)

	// Start 35s PARKING_FOR_IOS watchdog timer.
	go h.runParkingTimer(parkCtx, msg.CallId)

	// Deliver over live WebSocket if iOS is already connected.
	outMsg := &bridgev1.CallInboundRinging{
		CallId:       msg.CallId,
		SubId:        msg.SubId,
		SlotIndex:    msg.SlotIndex,
		CallerNumber: msg.CallerNumber,
		CallerName:   msg.CallerName,
		SimLabel:     msg.SimLabel,
		SdpOffer:     iosOfferSDP,
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
		Type:       "call.inbound_ringing",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload:    &bridgev1.Envelope_CallInboundRinging{CallInboundRinging: outMsg},
	})
	if iosConnected && h.cfg.Media != nil {
		if sess, ok := h.cfg.Media.GetSession(msg.CallId); ok {
			for _, ice := range sess.LocalICECandidates(media.LegIOS) {
				h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
					Type:       "rtc.ice",
					SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
					Payload:    &bridgev1.Envelope_RtcIce{RtcIce: ice},
				})
			}
		}
	}

	// Forward ringing call across the CN <-> Global mTLS peer trunk (stripped of node-specific SDP Offer so the peer
	// node allocates its own local WebRTC iOS leg). Enforce Single-Push Iron Law via deterministic push_delegated flag!
	delegatePush := h.shouldDelegatePushToPeer()
	peerRingMsg := &bridgev1.CallInboundRinging{
		CallId:       msg.CallId,
		SubId:        msg.SubId,
		SlotIndex:    msg.SlotIndex,
		CallerNumber: msg.CallerNumber,
		CallerName:   msg.CallerName,
		SimLabel:     msg.SimLabel,
	}
	if !h.forwardEnvelopeToPeer(&bridgev1.Envelope{
		Type:       "call.inbound_ringing",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_CallInboundRinging{CallInboundRinging: peerRingMsg},
	}, delegatePush) {
		delegatePush = false
	}

	h.cfg.Diagnostics.Record(msg.CallId, "voip_route", map[string]bool{"delegated": delegatePush})
	// Dispatch PushKit VoIP wake push ONLY when not delegated to the Global peer node!
	if !delegatePush {
		h.dispatchVoIPPushLocal(ctx, push.VoIPCallPayload{
			CallID:       msg.CallId,
			CallerNumber: msg.CallerNumber,
			CallerName:   msg.CallerName,
			SubID:        msg.SubId,
			SlotIndex:    msg.SlotIndex,
			SimLabel:     msg.SimLabel,
			SDPOffer:     iosOfferSDP,
			SentAtMs:     nowMs,
		})
	}
}

func (h *Hub) runParkingTimer(ctx context.Context, callID string) {
	timer := time.NewTimer(h.cfg.ParkingTimeout)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return
	case <-timer.C:
		h.mu.Lock()
		c, ok := h.calls[callID]
		if !ok || (c.state != bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS && c.state != bridgev1.CallState_CALL_STATE_IOS_RINGING) {
			h.mu.Unlock()
			return
		}
		c.state = bridgev1.CallState_CALL_STATE_ENDED
		c.hangupReason = bridgev1.HangupReason_HANGUP_REASON_PARKING_TIMEOUT
		c.endedAtMs = time.Now().UnixMilli()
		c.deliveredCancelTo = make(map[string]bool)
		logEntry := c.toLogEntryLocked()
		missedCaller := c.remoteNumber
		missedSim := c.simLabel
		iosOffline := len(h.iosPeers) == 0
		h.removeEndedCallLocked(c)
		h.recentCanceled[callID] = c
		h.mu.Unlock()

		if h.cfg.Media != nil {
			h.cfg.Media.CloseSession(callID)
		}
		h.persistCallEntry(context.Background(), logEntry)
		if iosOffline {
			h.dispatchOfflineMissedCallAlert(context.Background(), missedSim, missedCaller)
		}

		hangup := &bridgev1.CallHangup{
			CallId: callID,
			Reason: bridgev1.HangupReason_HANGUP_REASON_PARKING_TIMEOUT,
			Detail: "PARKING_FOR_IOS 35s window expired",
		}
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload:    &bridgev1.Envelope_CallHangup{CallHangup: hangup},
		})
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
			Type:       "call.reject",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_CallReject{
				CallReject: &bridgev1.CallReject{
					CallId: callID,
					Reason: bridgev1.HangupReason_HANGUP_REASON_PARKING_TIMEOUT,
				},
			},
		})
	}
}

func (h *Hub) runDialingTimer(ctx context.Context, callID string) {
	timer := time.NewTimer(h.cfg.DialingTimeout)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return
	case <-timer.C:
		h.mu.Lock()
		c, ok := h.calls[callID]
		if !ok || (c.state != bridgev1.CallState_CALL_STATE_DIALING && c.state != bridgev1.CallState_CALL_STATE_ALERTING) {
			h.mu.Unlock()
			return
		}
		c.state = bridgev1.CallState_CALL_STATE_ENDED
		c.hangupReason = bridgev1.HangupReason_HANGUP_REASON_PARKING_TIMEOUT
		c.endedAtMs = time.Now().UnixMilli()
		logEntry := c.toLogEntryLocked()
		h.removeEndedCallLocked(c)
		h.mu.Unlock()

		if h.cfg.Media != nil {
			h.cfg.Media.CloseSession(callID)
		}
		h.persistCallEntry(context.Background(), logEntry)

		hangup := &bridgev1.CallHangup{
			CallId: callID,
			Reason: bridgev1.HangupReason_HANGUP_REASON_PARKING_TIMEOUT,
			Detail: "Outbound dialing timeout expired",
		}
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload:    &bridgev1.Envelope_CallHangup{CallHangup: hangup},
		})
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload:    &bridgev1.Envelope_CallHangup{CallHangup: hangup},
		})
	}
}

func (h *Hub) handleCallAnswer(ctx context.Context, iosPeer *peerConn, msg *bridgev1.CallAnswer) {
	if msg == nil || msg.CallId == "" {
		return
	}
	var pendingIOSOffer string
	var logEntry *bridgev1.CallLogEntry
	var remoteAndroidLeg bool
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		if c.parkingCancel != nil {
			c.parkingCancel()
			c.parkingCancel = nil
		}
		c.state = bridgev1.CallState_CALL_STATE_ACTIVE
		c.answeredAtMs = time.Now().UnixMilli()
		if iosPeer != nil && c.iosDeviceID == "" {
			c.iosDeviceID = iosPeer.deviceID
		}
		remoteAndroidLeg = c.remoteAndroidLeg
		h.startMaxCallDurationLocked(c)
		pendingIOSOffer = c.iosSDPOffer
		logEntry = c.toLogEntryLocked()
	}
	h.mu.Unlock()

	if h.cfg.Media != nil {
		if sess, exists := h.cfg.Media.GetSession(msg.CallId); exists {
			if remoteAndroidLeg {
				sess.SetRemotePeerForward(media.LegIOS, true)
			} else {
				// Both Android & iOS are attached to THIS same node — zero cross-node RTP hop needed!
				sess.SetRemotePeerForward(media.LegAndroid, false)
				sess.SetRemotePeerForward(media.LegIOS, false)
			}
			if msg.SdpAnswer != "" {
				if err := sess.AcceptRemoteAnswer(media.LegIOS, msg.SdpAnswer); err != nil {
					h.log.Warn("AcceptRemoteAnswer(iOS) failed", "trace", diagnostics.Trace(msg.CallId), "err_type", fmt.Sprintf("%T", err))
				}
			} else {
				// iOS answered before receiving pre-negotiated SDP Offer (e.g. stripped from PushKit >4KB);
				// push the SDP Offer immediately over WebSocket so iOS completes Answer negotiation.
				if pendingIOSOffer == "" {
					pendingIOSOffer, _ = sess.CreateServerOffer(media.LegIOS, false)
				}
				if pendingIOSOffer != "" && iosPeer != nil {
					h.sendToPeer(iosPeer, &bridgev1.Envelope{
						Type:       "rtc.sdp",
						SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
						Payload: &bridgev1.Envelope_RtcSdp{
							RtcSdp: &bridgev1.RtcSdp{
								CallId:  msg.CallId,
								SdpType: bridgev1.SdpType_SDP_TYPE_OFFER,
								Sdp:     pendingIOSOffer,
							},
						},
					})
					for _, ice := range sess.LocalICECandidates(media.LegIOS) {
						h.sendToPeer(iosPeer, &bridgev1.Envelope{
							Type:       "rtc.ice",
							SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
							Payload:    &bridgev1.Envelope_RtcIce{RtcIce: ice},
						})
					}
				}
			}
		}
	}

	if ok {
		h.persistCallEntry(ctx, logEntry)
	}

	// Stop ringing on any secondary paired iOS devices ("answered elsewhere").
	h.broadcastToOtherIOSPeers(iosPeer, &bridgev1.Envelope{
		Type:       "call.hangup",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: msg.CallId,
				Reason: bridgev1.HangupReason_HANGUP_REASON_NORMAL_CLEARING,
				Detail: "answered_on_other_ios_device",
			},
		},
	})

	// Instruct Android gateway to execute Call.answer(STATE_AUDIO_ONLY) and start digital CallAudioTap!
	ansEnv := &bridgev1.Envelope{
		Type:       "call.answer",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallAnswer{
			CallAnswer: &bridgev1.CallAnswer{CallId: msg.CallId},
		},
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, ansEnv)
	if remoteAndroidLeg {
		h.forwardEnvelopeToPeer(ansEnv, false)
	} else {
		// iOS answered on the same node where Android lives; tear down standby ringing session on peer node.
		h.forwardEnvelopeToPeer(&bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
			Payload: &bridgev1.Envelope_CallHangup{
				CallHangup: &bridgev1.CallHangup{
					CallId: msg.CallId,
					Reason: bridgev1.HangupReason_HANGUP_REASON_NORMAL_CLEARING,
					Detail: "answered_on_other_ios_device",
				},
			},
		}, false)
	}
}

func (h *Hub) handleCallReject(ctx context.Context, sender *peerConn, msg *bridgev1.CallReject) {
	if msg == nil || msg.CallId == "" {
		return
	}
	reason := msg.Reason
	if reason == bridgev1.HangupReason_HANGUP_REASON_UNSPECIFIED {
		reason = bridgev1.HangupReason_HANGUP_REASON_IOS_REJECTED
	}

	var logEntry *bridgev1.CallLogEntry
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		c.cancelTimersLocked()
		c.state = bridgev1.CallState_CALL_STATE_ENDED
		c.hangupReason = reason
		c.endedAtMs = time.Now().UnixMilli()
		logEntry = c.toLogEntryLocked()
		h.removeEndedCallLocked(c)
	}
	h.mu.Unlock()

	if h.cfg.Media != nil {
		h.cfg.Media.CloseSession(msg.CallId)
	}
	if ok {
		h.persistCallEntry(ctx, logEntry)
	}

	if sender != nil && sender.role == bridgev1.DeviceRole_DEVICE_ROLE_IOS {
		h.broadcastToOtherIOSPeers(sender, &bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_CallHangup{
				CallHangup: &bridgev1.CallHangup{
					CallId: msg.CallId,
					Reason: reason,
					Detail: "declined_on_other_ios_device",
				},
			},
		})
	}

	rejEnv := &bridgev1.Envelope{
		Type:       "call.reject",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallReject{
			CallReject: &bridgev1.CallReject{
				CallId: msg.CallId,
				Reason: reason,
			},
		},
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, rejEnv)
	h.forwardEnvelopeToPeer(rejEnv, false)
}

func (h *Hub) handleCallDial(ctx context.Context, iosPeer *peerConn, msg *bridgev1.CallDial) {
	if msg == nil || msg.CalleeNumber == "" || iosPeer == nil {
		return
	}
	if msg.CallId == "" {
		msg.CallId = uuid.NewString()
	}
	h.startOutboundDial(ctx, iosPeer, msg)
}

// A nil iosPeer means the iPhone is attached to the other node. Only the
// originating node receives the iOS offer and only the Android node may dial.
func (h *Hub) startOutboundDial(ctx context.Context, iosPeer *peerConn, msg *bridgev1.CallDial) {
	reject := func(reason bridgev1.HangupReason, detail string) {
		h.cfg.Diagnostics.Record(msg.CallId, "dial_rejected", map[string]string{"reason": reason.String()})
		env := &bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_CallHangup{
				CallHangup: &bridgev1.CallHangup{CallId: msg.CallId, Reason: reason, Detail: detail},
			},
		}
		if iosPeer != nil {
			h.sendToPeer(iosPeer, env)
		} else {
			h.forwardEnvelopeToPeer(env, false)
		}
	}

	// Reserve the line before starting Pion. A retry must never renegotiate
	// an existing session, reset its timers, or place a second cellular call.
	peerAndroid := iosPeer != nil && h.isPeerAndroidOnline()
	h.mu.Lock()
	now := time.Now().UnixMilli()
	if h.closed.Load() || h.calls[msg.CallId] != nil || now-h.earlyHangupTombstones[msg.CallId] <= hangupRetentionMs {
		h.mu.Unlock()
		return
	}
	localAndroid := len(h.androidPeers) > 0
	if !localAndroid && !peerAndroid {
		h.rememberHangupLocked(msg.CallId, now)
		h.mu.Unlock()
		reject(bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER, "Android gateway is offline")
		return
	}
	if h.hasOtherLiveCallLocked(msg.CallId) != nil {
		h.rememberHangupLocked(msg.CallId, now)
		h.mu.Unlock()
		reject(bridgev1.HangupReason_HANGUP_REASON_USER_BUSY, "Another cellular call is already active")
		return
	}

	resolvedSlot, resolvedSimLabel := h.resolveSimMetaLocked(msg.SubId)
	call := &activeCall{
		callID:           msg.CallId,
		direction:        "outbound",
		subID:            msg.SubId,
		slotIndex:        resolvedSlot,
		simLabel:         resolvedSimLabel,
		remoteNumber:     msg.CalleeNumber,
		state:            bridgev1.CallState_CALL_STATE_DIALING,
		startedAtMs:      now,
		remoteAndroidLeg: !localAndroid,
		remoteIOSLeg:     iosPeer == nil,
	}
	if iosPeer != nil {
		call.iosDeviceID = iosPeer.deviceID
	}
	h.calls[msg.CallId] = call
	h.cfg.Diagnostics.Record(msg.CallId, "outbound_start", map[string]bool{"remote_android": call.remoteAndroidLeg, "remote_ios": call.remoteIOSLeg})
	h.mu.Unlock()

	abort := func(reason bridgev1.HangupReason, detail string) {
		h.mu.Lock()
		if h.calls[msg.CallId] != call {
			h.mu.Unlock()
			return
		}
		call.cancelTimersLocked()
		call.state = bridgev1.CallState_CALL_STATE_ENDED
		call.endedAtMs = time.Now().UnixMilli()
		call.hangupReason = reason
		entry := call.toLogEntryLocked()
		h.removeEndedCallLocked(call)
		h.mu.Unlock()
		if h.cfg.Media != nil {
			h.cfg.Media.CloseSession(msg.CallId)
		}
		h.persistCallEntry(ctx, entry)
		reject(reason, detail)
	}

	androidOffer, ok := h.prepareOutboundMedia(iosPeer, msg, localAndroid)
	if h.cfg.Media != nil {
		h.cfg.Diagnostics.Record(msg.CallId, "media_setup", map[string]bool{"ok": ok})
	}
	if !ok {
		abort(bridgev1.HangupReason_HANGUP_REASON_MEDIA_FAILURE, "Outbound audio negotiation failed")
		return
	}

	// A hangup or gateway disconnect can race the initial ICE gathering.
	h.mu.Lock()
	if h.calls[msg.CallId] != call {
		h.mu.Unlock()
		return
	}
	dialCtx, dialCancel := context.WithCancel(context.Background())
	call.parkingCancel = dialCancel
	logEntry := call.toLogEntryLocked()
	h.mu.Unlock()
	h.persistCallEntry(ctx, logEntry)

	if iosPeer != nil {
		select {
		case <-iosPeer.closedCh:
			abort(bridgev1.HangupReason_HANGUP_REASON_MEDIA_FAILURE, "iOS disconnected before dialing")
			return
		default:
		}
	}
	dial := &bridgev1.Envelope{
		Type:       "call.dial",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{
				CallId:       msg.CallId,
				SubId:        msg.SubId,
				CalleeNumber: msg.CalleeNumber,
				SdpOffer:     androidOffer,
			},
		},
	}
	// Queue the dial under the same lock that orders hangups. A cancellation
	// during persistence must never be followed by a late cellular dial.
	h.mu.RLock()
	sent := false
	if h.calls[msg.CallId] == call && !h.closed.Load() {
		if localAndroid {
			for _, peer := range h.androidPeers {
				if h.sendToPeer(peer, dial) {
					sent = true
				}
			}
		} else {
			sent = h.sendPeerEnvelope(h.clusterPeer, dial, false)
		}
	}
	h.mu.RUnlock()
	h.cfg.Diagnostics.Record(msg.CallId, "dial_dispatch", map[string]bool{"queued": sent, "via_peer": !localAndroid})
	if !sent {
		abort(bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER, "Android gateway is unavailable")
		return
	}
	go h.runDialingTimer(dialCtx, msg.CallId)
	if localAndroid && h.cfg.Media != nil {
		if sess, ok := h.cfg.Media.GetSession(msg.CallId); ok {
			for _, ice := range sess.LocalICECandidates(media.LegAndroid) {
				h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
					Type:       "rtc.ice",
					SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
					Payload:    &bridgev1.Envelope_RtcIce{RtcIce: ice},
				})
			}
		}
	}
}

func (h *Hub) prepareOutboundMedia(iosPeer *peerConn, msg *bridgev1.CallDial, localAndroid bool) (string, bool) {
	if h.cfg.Media == nil {
		return "", true // Signaling-only hubs do not negotiate WebRTC.
	}
	if iosPeer != nil && !hasDuplexAudio(msg.SdpOffer) {
		return "", false
	}
	// Do not allocate an orphan session after a concurrent hangup.
	h.mu.RLock()
	if h.calls[msg.CallId] == nil {
		h.mu.RUnlock()
		return "", false
	}
	sess, err := h.cfg.Media.GetOrCreateSession(msg.CallId)
	h.mu.RUnlock()
	if err != nil {
		return "", false
	}
	var iosAnswer, androidOffer string
	if iosPeer == nil {
		sess.SetRemotePeerForward(media.LegAndroid, true)
	} else {
		iosAnswer, err = sess.AcceptRemoteOffer(media.LegIOS, msg.SdpOffer)
		if err != nil || !hasDuplexAudio(iosAnswer) {
			return "", false
		}
	}
	if localAndroid {
		androidOffer, err = sess.CreateServerOffer(media.LegAndroid, false)
		if err != nil || androidOffer == "" {
			return "", false
		}
	} else {
		sess.SetRemotePeerForward(media.LegIOS, true)
	}
	if iosPeer != nil {
		if !h.sendToPeer(iosPeer, &bridgev1.Envelope{
			Type:       "rtc.sdp",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_RtcSdp{
				RtcSdp: &bridgev1.RtcSdp{
					CallId:  msg.CallId,
					SdpType: bridgev1.SdpType_SDP_TYPE_ANSWER,
					Sdp:     iosAnswer,
				},
			},
		}) {
			return "", false
		}
		for _, ice := range sess.LocalICECandidates(media.LegIOS) {
			h.sendToPeer(iosPeer, &bridgev1.Envelope{
				Type:       "rtc.ice",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload:    &bridgev1.Envelope_RtcIce{RtcIce: ice},
			})
		}
	}
	return androidOffer, true
}

// Check both descriptions. Pion may answer a disabled audio m-line with
// a nonzero port, or reject an unsupported codec in an otherwise valid SDP.
func hasDuplexAudio(sdp string) bool {
	desc := webrtc.SessionDescription{SDP: sdp}
	parsed, err := desc.Unmarshal()
	if err != nil {
		return false
	}
	// An explicit media direction overrides the session direction. With
	// neither set, SDP defaults to sendrecv.
	_, sessionSendOnly := parsed.Attribute("sendonly")
	_, sessionRecvOnly := parsed.Attribute("recvonly")
	_, sessionInactive := parsed.Attribute("inactive")
	sessionDuplex := !sessionSendOnly && !sessionRecvOnly && !sessionInactive
	for _, m := range parsed.MediaDescriptions {
		if m.MediaName.Media != "audio" || m.MediaName.Port.Value == 0 {
			continue
		}
		_, sendOnly := m.Attribute("sendonly")
		_, recvOnly := m.Attribute("recvonly")
		_, inactive := m.Attribute("inactive")
		_, sendRecv := m.Attribute("sendrecv")
		if !sendOnly && !recvOnly && !inactive && (sendRecv || sessionDuplex) {
			return true
		}
	}
	return false
}

func (h *Hub) handleCallDTMF(sender *peerConn, msg *bridgev1.CallDtmf) {
	if msg == nil {
		return
	}
	target := bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		target = bridgev1.DeviceRole_DEVICE_ROLE_IOS
	}
	dtmfEnv := &bridgev1.Envelope{
		Type:       "call.dtmf",
		SenderRole: sender.role,
		Payload:    &bridgev1.Envelope_CallDtmf{CallDtmf: msg},
	}
	h.broadcastToRole(target, dtmfEnv)
	h.forwardEnvelopeToPeer(dtmfEnv, false)
}

func (h *Hub) handleCallHold(ctx context.Context, sender *peerConn, msg *bridgev1.CallHold) {
	if msg == nil || msg.CallId == "" {
		return
	}
	var logEntry *bridgev1.CallLogEntry
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		if msg.OnHold {
			c.state = bridgev1.CallState_CALL_STATE_HOLDING
		} else {
			c.state = bridgev1.CallState_CALL_STATE_ACTIVE
		}
		logEntry = c.toLogEntryLocked()
	}
	h.mu.Unlock()

	if ok {
		h.persistCallEntry(ctx, logEntry)
	}

	target := bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		target = bridgev1.DeviceRole_DEVICE_ROLE_IOS
	}
	holdEnv := &bridgev1.Envelope{
		Type:       "call.hold",
		SenderRole: sender.role,
		Payload:    &bridgev1.Envelope_CallHold{CallHold: msg},
	}
	h.broadcastToRole(target, holdEnv)
	h.forwardEnvelopeToPeer(holdEnv, false)
}

func (h *Hub) recordPeerSummary(c *activeCall, stats peerAudioSnapshot) {
	if c.remoteAndroidLeg || c.remoteIOSLeg {
		h.cfg.Diagnostics.Record(c.callID, "peer_audio", map[string]any{"rtt_ms": stats.RTTMs, "quic": stats.QUIC, "android_to_ios": stats.AndroidToIOS, "ios_to_android": stats.IOSToAndroid})
		h.log.Info("Cross-node audio summary", "trace", diagnostics.Trace(c.callID), "rtt_ms", stats.RTTMs,
			"android_to_ios", stats.AndroidToIOS, "ios_to_android", stats.IOSToAndroid)
	}
}

// A dial can be retried even after a timeout or an offline cleanup, without
// either endpoint sending an explicit hangup.
func (h *Hub) removeEndedCallLocked(c *activeCall) {
	h.recordPeerSummary(c, h.finishPeerAudioLocked(c))
	delete(h.calls, c.callID)
	if c.direction == "outbound" {
		h.rememberHangupLocked(c.callID, c.endedAtMs)
	}
}

func (h *Hub) rememberHangupLocked(callID string, nowMs int64) {
	for k, ts := range h.earlyHangupTombstones {
		if nowMs-ts > hangupRetentionMs {
			delete(h.earlyHangupTombstones, k)
		}
	}
	h.earlyHangupTombstones[callID] = nowMs
}

func (h *Hub) handleCallHangup(ctx context.Context, sender *peerConn, msg *bridgev1.CallHangup) {
	if msg == nil || msg.CallId == "" {
		return
	}
	reason := msg.Reason
	nowMs := time.Now().UnixMilli()

	var logEntry *bridgev1.CallLogEntry
	var sendOfflineMissedAlert bool
	var missedCaller, missedSim string
	h.mu.Lock()
	for k, rc := range h.recentCanceled {
		if rc.endedAtMs > 0 && nowMs-rc.endedAtMs > 600_000 {
			delete(h.recentCanceled, k)
		}
	}
	c, ok := h.calls[msg.CallId]
	if ok {
		c.cancelTimersLocked()
		if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID &&
			(c.state == bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS || c.state == bridgev1.CallState_CALL_STATE_IOS_RINGING) {
			reason = bridgev1.HangupReason_HANGUP_REASON_REMOTE_CANCEL
			c.deliveredCancelTo = make(map[string]bool)
			h.recentCanceled[msg.CallId] = c
			if len(h.iosPeers) == 0 && !h.isPeerIOSOnlineLocked() {
				sendOfflineMissedAlert = true
				missedCaller = c.remoteNumber
				missedSim = c.simLabel
			}
		} else if reason == bridgev1.HangupReason_HANGUP_REASON_UNSPECIFIED {
			if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
				reason = bridgev1.HangupReason_HANGUP_REASON_REMOTE_HANGUP
			} else {
				reason = bridgev1.HangupReason_HANGUP_REASON_IOS_HANGUP
			}
		}
		c.state = bridgev1.CallState_CALL_STATE_ENDED
		c.hangupReason = reason
		c.endedAtMs = nowMs
		logEntry = c.toLogEntryLocked()
		h.removeEndedCallLocked(c)
	} else {
		h.rememberHangupLocked(msg.CallId, nowMs)
	}
	h.mu.Unlock()

	if h.cfg.Media != nil {
		h.cfg.Media.CloseSession(msg.CallId)
	}
	if ok {
		h.persistCallEntry(ctx, logEntry)
	}
	if sendOfflineMissedAlert {
		h.dispatchOfflineMissedCallAlert(ctx, missedSim, missedCaller)
	}

	target := bridgev1.DeviceRole_DEVICE_ROLE_IOS
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_IOS {
		target = bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	}
	// Note: NEVER send a second PushKit push on hangup! Always signal over WebSocket.
	hangEnv := &bridgev1.Envelope{
		Type:       "call.hangup",
		SenderRole: sender.role,
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: msg.CallId,
				Reason: reason,
				Detail: msg.Detail,
			},
		},
	}
	h.broadcastToRole(target, hangEnv)
	h.forwardEnvelopeToPeer(hangEnv, false)
}

func (h *Hub) handleCallStateChanged(ctx context.Context, sender *peerConn, msg *bridgev1.CallStateChanged) {
	if msg == nil || msg.CallId == "" {
		return
	}
	var logEntry *bridgev1.CallLogEntry
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		c.state = msg.State
		if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID && c.androidDeviceID == "" {
			c.androidDeviceID = sender.deviceID
		}
		if msg.SimLabel != "" {
			c.simLabel = msg.SimLabel
			c.slotIndex = msg.SlotIndex
		}
		if msg.State == bridgev1.CallState_CALL_STATE_ACTIVE {
			if c.parkingCancel != nil {
				c.parkingCancel()
				c.parkingCancel = nil
			}
			if c.answeredAtMs == 0 {
				c.answeredAtMs = time.Now().UnixMilli()
			}
			h.startMaxCallDurationLocked(c)
		}
		logEntry = c.toLogEntryLocked()
	}
	h.mu.Unlock()
	if ok {
		h.persistCallEntry(ctx, logEntry)
	}

	target := bridgev1.DeviceRole_DEVICE_ROLE_IOS
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_IOS {
		target = bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	}
	stEnv := &bridgev1.Envelope{
		Type:       "call.state_changed",
		SenderRole: sender.role,
		Payload:    &bridgev1.Envelope_CallStateChanged{CallStateChanged: msg},
	}
	h.broadcastToRole(target, stEnv)
	h.forwardEnvelopeToPeer(stEnv, false)
}

func (h *Hub) recordSDP(msg *bridgev1.RtcSdp, leg media.Leg, err error) {
	h.cfg.Diagnostics.Record(msg.CallId, "rtc_sdp", map[string]any{"leg": leg.String(), "type": msg.SdpType.String(), "restart": msg.IceRestart, "ok": err == nil})
}

func (h *Hub) handleRtcSDP(sender *peerConn, msg *bridgev1.RtcSdp) {
	if msg == nil || msg.CallId == "" || h.cfg.Media == nil {
		return
	}
	h.mu.RLock()
	_, active := h.calls[msg.CallId]
	h.mu.RUnlock()
	if !active {
		h.log.Debug("Ignoring late rtc.sdp for inactive call", "trace", diagnostics.Trace(msg.CallId))
		return
	}

	leg := media.LegIOS
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		leg = media.LegAndroid
	}

	sess, ok := h.cfg.Media.GetSession(msg.CallId)
	if !ok {
		return
	}

	switch msg.SdpType {
	case bridgev1.SdpType_SDP_TYPE_OFFER:
		// Handles initial Offer as well as Phase 3 ICE Restart re-offers seamlessly!
		ans, err := sess.AcceptRemoteOffer(leg, msg.Sdp)
		h.recordSDP(msg, leg, err)
		if err != nil {
			h.log.Warn("AcceptRemoteOffer failed", "trace", diagnostics.Trace(msg.CallId), "leg", leg.String(), "err_type", fmt.Sprintf("%T", err))
			return
		}
		h.sendToPeer(sender, &bridgev1.Envelope{
			Type:       "rtc.sdp",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_RtcSdp{
				RtcSdp: &bridgev1.RtcSdp{
					CallId:     msg.CallId,
					SdpType:    bridgev1.SdpType_SDP_TYPE_ANSWER,
					Sdp:        ans,
					IceRestart: msg.IceRestart,
				},
			},
		})
	case bridgev1.SdpType_SDP_TYPE_ANSWER:
		err := sess.AcceptRemoteAnswer(leg, msg.Sdp)
		h.recordSDP(msg, leg, err)
		if err != nil {
			h.log.Warn("AcceptRemoteAnswer failed", "trace", diagnostics.Trace(msg.CallId), "leg", leg.String(), "err_type", fmt.Sprintf("%T", err))
		}
	}
}

func (h *Hub) handleRtcICE(sender *peerConn, msg *bridgev1.RtcIce) {
	if msg == nil || msg.CallId == "" || h.cfg.Media == nil {
		return
	}
	sess, ok := h.cfg.Media.GetSession(msg.CallId)
	if !ok {
		return
	}
	leg := media.LegIOS
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		leg = media.LegAndroid
	}
	if err := sess.AddRemoteICECandidate(leg, msg); err != nil {
		h.cfg.Diagnostics.Record(msg.CallId, "ice_add_failed", map[string]string{"leg": leg.String()})
		h.log.Debug("AddRemoteICECandidate warning", "trace", diagnostics.Trace(msg.CallId), "leg", leg.String(), "err_type", fmt.Sprintf("%T", err))
	}
}

func (h *Hub) handleSMSInbound(ctx context.Context, androidPeer *peerConn, seq uint64, msg *bridgev1.SmsInbound) {
	if msg == nil {
		return
	}
	if msg.MsgId == "" {
		msg.MsgId = uuid.NewString()
	}
	if msg.TimestampMs == 0 {
		msg.TimestampMs = time.Now().UnixMilli()
	}

	inserted := true
	canonical := msg
	if h.cfg.Store != nil {
		var err error
		inserted, canonical, err = h.cfg.Store.SaveInboundSMS(ctx, msg)
		if err != nil {
			h.log.Error("SaveInboundSMS failed", "err", err)
			// Android retains the original ID for replay on reconnect. Do not
			// acknowledge or notify anyone until we have a durable record.
			return
		}
	}

	// ACK the gateway's ID even if a different ID won deduplication. Hubs
	// configured without a store retain their live-only acknowledgement.
	h.sendToPeer(androidPeer, &bridgev1.Envelope{
		Ack:        seq,
		Type:       "sms.ack",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload: &bridgev1.Envelope_SmsAck{
			SmsAck: &bridgev1.SmsAck{MsgId: msg.MsgId},
		},
	})

	if !inserted {
		h.log.Debug("Deduplicated duplicate inbound SMS", "msg_id", msg.MsgId)
		return
	}

	// Forward live over WebSocket if iOS is connected.
	smsEnv := &bridgev1.Envelope{
		Type:       "sms.inbound",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_SmsInbound{SmsInbound: canonical},
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, smsEnv)

	delegatePush := h.shouldDelegatePushToPeer()
	if !h.forwardEnvelopeToPeer(smsEnv, delegatePush) {
		delegatePush = false
	}
	// Send encrypted Time-Sensitive APNs notification ONCE (via Global peer when delegated, or locally).
	if !delegatePush {
		h.dispatchSMSAlertPushLocal(ctx, canonical)
	}
}

func (h *Hub) handleSMSOutbound(ctx context.Context, sender *peerConn, msg *bridgev1.SmsOutbound) {
	if msg == nil {
		return
	}
	if msg.MsgId == "" {
		msg.MsgId = uuid.NewString()
	}

	if h.cfg.Store != nil {
		state, err := h.cfg.Store.EnqueueOutboundSMS(ctx, msg)
		if err == nil && state.AlreadySentToAndroid {
			h.log.Debug("Suppressing duplicate outbound SMS retry already dispatched to Android", "msg_id", msg.MsgId)
			if sender != nil && state.CurrentStatus != bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_UNSPECIFIED &&
				state.CurrentStatus != bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_QUEUED {
				h.sendToPeer(sender, &bridgev1.Envelope{
					Type:       "sms.send_result",
					SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
					Payload: &bridgev1.Envelope_SmsSendResult{
						SmsSendResult: &bridgev1.SmsSendResult{
							MsgId:       msg.MsgId,
							Status:      state.CurrentStatus,
							ErrorCode:   state.ErrorCode,
							ErrorDetail: state.ErrorDetail,
							TimestampMs: state.UpdatedAtMs,
						},
					},
				})
			}
			return
		}
	}

	// Mirror outbound SMS to any secondary paired iOS devices so conversation threads stay synchronized across devices.
	if sender != nil && sender.role == bridgev1.DeviceRole_DEVICE_ROLE_IOS {
		h.broadcastToOtherIOSPeers(sender, &bridgev1.Envelope{
			Type:       "sms.outbound",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
			Payload:    &bridgev1.Envelope_SmsOutbound{SmsOutbound: msg},
		})
	}

	outEnv := &bridgev1.Envelope{
		Type:       "sms.outbound",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload:    &bridgev1.Envelope_SmsOutbound{SmsOutbound: msg},
	}
	sentCount := h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, outEnv)

	if sentCount > 0 && h.cfg.Store != nil {
		_ = h.cfg.Store.MarkOutboundSMSSentToAndroid(ctx, msg.MsgId)
	}
	h.forwardEnvelopeToPeer(outEnv, false)
}

func (h *Hub) handleSMSSendResult(ctx context.Context, res *bridgev1.SmsSendResult) {
	if res == nil {
		return
	}
	if h.cfg.Store != nil {
		_ = h.cfg.Store.UpdateOutboundSMSResult(ctx, res)
	}
	resEnv := &bridgev1.Envelope{
		Type:       "sms.send_result",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_SmsSendResult{SmsSendResult: res},
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, resEnv)
	h.forwardEnvelopeToPeer(resEnv, false)
}

func (h *Hub) handleSystemAlert(ctx context.Context, alert *bridgev1.SystemAlert) {
	if alert == nil {
		return
	}
	if alert.AlertId == "" {
		alert.AlertId = uuid.NewString()
	}
	if alert.TimestampMs == 0 {
		alert.TimestampMs = time.Now().UnixMilli()
	}
	alertEnv := &bridgev1.Envelope{
		Type:       "system.alert",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_SystemAlert{SystemAlert: alert},
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, alertEnv)

	delegatePush := h.shouldDelegatePushToPeer()
	if !h.forwardEnvelopeToPeer(alertEnv, delegatePush) {
		delegatePush = false
	}
	if !delegatePush {
		h.dispatchSystemAlertPushLocal(ctx, alert)
	}
}

func (h *Hub) dispatchSystemAlertPushLocal(ctx context.Context, alert *bridgev1.SystemAlert) {
	if h.cfg.Push == nil || h.cfg.Store == nil || alert == nil {
		return
	}
	regs, err := h.cfg.Store.ListPushRegistrations(ctx)
	if err != nil || len(regs) == 0 {
		return
	}
	clonedAlert := &bridgev1.SystemAlert{
		AlertId:     alert.AlertId,
		Severity:    alert.Severity,
		Title:       alert.Title,
		Body:        alert.Body,
		TimestampMs: alert.TimestampMs,
	}
	h.runAsyncPush(func(pushCtx context.Context) {
		for _, reg := range regs {
			if reg.AlertPushToken != "" {
				if err := h.cfg.Push.SendSystemAlert(pushCtx, reg.AlertPushToken, reg.BundleID, reg.Sandbox, clonedAlert); err != nil {
					if errors.Is(err, push.ErrInvalidPushToken) {
						_ = h.cfg.Store.ClearInvalidPushToken(pushCtx, reg.AlertPushToken)
					}
					h.log.Warn("SendSystemAlert push error", "device", reg.DeviceID, "err", err)
				}
			}
		}
	})
}

func (h *Hub) broadcastToOtherIOSPeers(exclude *peerConn, env *bridgev1.Envelope) {
	h.mu.RLock()
	var targets []*peerConn
	for _, p := range h.iosPeers {
		if exclude == nil || p.id != exclude.id {
			targets = append(targets, p)
		}
	}
	h.mu.RUnlock()

	for _, p := range targets {
		h.sendToPeer(p, env)
	}
}

func (h *Hub) dispatchOfflineMissedCallAlert(ctx context.Context, simLabel, caller string) {
	if strings.TrimSpace(simLabel) == "" {
		simLabel = "SIM"
	}
	if strings.TrimSpace(caller) == "" {
		caller = "未知号码"
	}
	missedAlert := &bridgev1.SystemAlert{
		AlertId:     uuid.NewString(),
		Severity:    "warning",
		Title:       fmt.Sprintf("未接来电 · %s", simLabel),
		Body:        fmt.Sprintf("来自 %s 的来电在接听前已挂断", caller),
		TimestampMs: time.Now().UnixMilli(),
	}
	if h.shouldDelegatePushToPeer() {
		if h.forwardEnvelopeToPeer(&bridgev1.Envelope{
			Type:       "system.alert",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload:    &bridgev1.Envelope_SystemAlert{SystemAlert: missedAlert},
		}, true) {
			return
		}
	}
	h.dispatchSystemAlertPushLocal(ctx, missedAlert)
}

func (h *Hub) dispatchVoIPPushLocal(ctx context.Context, call push.VoIPCallPayload) {
	record := func(result string) {
		h.cfg.Diagnostics.Record(call.CallID, "voip_push", map[string]string{"result": result})
	}
	if h.cfg.Push == nil || h.cfg.Store == nil {
		record("disabled")
		return
	}
	regs, err := h.cfg.Store.ListPushRegistrations(ctx)
	if err != nil {
		record("lookup_failed")
		return
	}
	seenTokens := make(map[string]bool)
	var targets []store.PushRegistration
	for _, r := range regs {
		tok := strings.ToLower(strings.TrimSpace(r.VoIPPushToken))
		if tok != "" && !seenTokens[tok] {
			seenTokens[tok] = true
			targets = append(targets, r)
		}
	}
	if len(targets) == 0 {
		record("no_target")
		return
	}
	record("queued")
	h.runAsyncPush(func(pushCtx context.Context) {
		for _, reg := range targets {
			if err := h.cfg.Push.SendVoIPIncomingCall(pushCtx, reg.VoIPPushToken, reg.BundleID, reg.Sandbox, call); err != nil {
				if errors.Is(err, push.ErrInvalidPushToken) {
					_ = h.cfg.Store.ClearInvalidPushToken(pushCtx, reg.VoIPPushToken)
				}
				record("failed")
				h.log.Warn("SendVoIPIncomingCall error", "trace", diagnostics.Trace(call.CallID), "invalid_token", errors.Is(err, push.ErrInvalidPushToken))
			} else {
				record("submitted")
			}
		}
	})
}

func (h *Hub) dispatchSMSAlertPushLocal(ctx context.Context, sms *bridgev1.SmsInbound) {
	if h.cfg.Push == nil || h.cfg.Store == nil {
		return
	}
	regs, err := h.cfg.Store.ListPushRegistrations(ctx)
	if err != nil || len(regs) == 0 {
		return
	}
	clonedSMS := &bridgev1.SmsInbound{
		MsgId:       sms.MsgId,
		SubId:       sms.SubId,
		SlotIndex:   sms.SlotIndex,
		SimLabel:    sms.SimLabel,
		Sender:      sms.Sender,
		Body:        sms.Body,
		TimestampMs: sms.TimestampMs,
		IsFlashSms:  sms.IsFlashSms,
	}
	h.runAsyncPush(func(pushCtx context.Context) {
		for _, reg := range regs {
			if reg.AlertPushToken != "" {
				if err := h.cfg.Push.SendEncryptedSMSAlert(pushCtx, reg.AlertPushToken, reg.BundleID, reg.Sandbox, clonedSMS); err != nil {
					if errors.Is(err, push.ErrInvalidPushToken) {
						_ = h.cfg.Store.ClearInvalidPushToken(pushCtx, reg.AlertPushToken)
					}
					h.log.Warn("SendEncryptedSMSAlert error", "msg_id", clonedSMS.MsgId, "err", err)
				}
			}
		}
	})
}

func (h *Hub) runAsyncPush(fn func(context.Context)) {
	if h.closed.Load() {
		return
	}
	h.pushWG.Add(1)
	go func() {
		defer h.pushWG.Done()
		pushCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		fn(pushCtx)
	}()
}

func (h *Hub) persistCallEntry(ctx context.Context, entry *bridgev1.CallLogEntry) {
	if entry == nil {
		return
	}
	if h.cfg.Diagnostics != nil {
		direction := entry.Direction
		if direction != "inbound" && direction != "outbound" {
			direction = "unknown"
		}
		h.cfg.Diagnostics.Record(entry.CallId, "call_state", map[string]any{
			"direction": direction, "state": entry.FinalState.String(), "reason": entry.HangupReason.String(),
			"started_ms": entry.StartedAtMs, "answered_ms": entry.AnsweredAtMs, "ended_ms": entry.EndedAtMs,
		})
	}
	if h.cfg.Store != nil {
		if err := h.cfg.Store.UpsertCallLog(ctx, entry); err != nil {
			h.cfg.Diagnostics.Record(entry.CallId, "history_write_failed", nil)
		}
	}
}
