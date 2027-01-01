package signaling

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/cellbridge/server/internal/media"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/push"
	"github.com/cellbridge/server/internal/store"
	"github.com/gorilla/websocket"
	"google.golang.org/protobuf/proto"
)

const (
	peerRTPMagicByte            byte = 0x52 // 'R'
	peerRTPDirAndroidToIOS      byte = 1
	peerRTPDirIOSToAndroid      byte = 2
	peerControlChanBuffer            = 256
	peerRTPChanBuffer                = 512
	peerReconnectInitialBackoff      = 1 * time.Second
	peerReconnectMaxBackoff          = 15 * time.Second
)

// ClusterConfig configures Active-Active CN <-> Global server federation over a single TLS 1.3 mTLS `:8443` trunk.
type ClusterConfig struct {
	NodeID             string // Unique node identifier, e.g. "cn" or "global"
	Region             string // "cn" | "global" | "auto"
	AdvertisedHostPort string // Public host:port of this node for client WSS/HTTPS URLs
	AltPublicHostPort  string // Static fallback host:port of the peer node (auto-learned on peer handshake too)
	PeerURL            string // Optional outbound peer trunk URL, e.g. "wss://global.example.com:8443/ws/peer"
	CAPEM              []byte // Shared Cluster Root CA PEM
	PeerCertPEM        []byte // Dedicated Cluster Peer mTLS certificate PEM (`Org = CellBridge Cluster Peer`)
	PeerKeyPEM         []byte // Dedicated Cluster Peer mTLS private key PEM
}

type peerWireFrame struct {
	Kind               string                     `json:"kind"` // "hello" | "snapshot" | "presence" | "request_sync" | "envelope"
	NodeID             string                     `json:"node_id,omitempty"`
	Region             string                     `json:"region,omitempty"`
	AdvertisedHostPort string                     `json:"advertised_host_port,omitempty"`
	PushEnabled        bool                       `json:"push_enabled,omitempty"`
	AndroidOnline      bool                       `json:"android_online,omitempty"`
	IOSOnline          bool                       `json:"ios_online,omitempty"`
	SimStatusProto     []byte                     `json:"sim_status_proto,omitempty"`
	Snapshot           *store.ClusterSyncSnapshot `json:"snapshot,omitempty"`
	EnvelopeProto      []byte                     `json:"envelope_proto,omitempty"`
	PushDelegated      bool                       `json:"push_delegated,omitempty"`
}

type clusterPeerConn struct {
	id                 string
	ws                 *websocket.Conn
	ctrlCh             chan []byte
	rtpCh              chan []byte
	closedCh           chan struct{}
	closeOnce          sync.Once
	mu                 sync.RWMutex
	remoteNodeID       string
	remoteRegion       string
	remoteHostPort     string
	remotePushEnabled  bool
	remoteAndroidAlive bool
	remoteIOSAlive     bool
}

func (p *clusterPeerConn) close() {
	p.closeOnce.Do(func() {
		close(p.closedCh)
		_ = p.ws.Close()
	})
}

func setWebSocketTCPNoDelay(ws *websocket.Conn) {
	if ws == nil {
		return
	}
	nc := ws.NetConn()
	if tcp, ok := nc.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
	}
}

// AlternatePublicHostPort returns the known host:port of the peered cluster node (learned dynamically or via static config).
func (h *Hub) AlternatePublicHostPort() string {
	h.mu.RLock()
	peer := h.clusterPeer
	cfgAlt := strings.TrimSpace(h.cfg.Cluster.AltPublicHostPort)
	localAdv := strings.TrimSpace(h.cfg.Cluster.AdvertisedHostPort)
	h.mu.RUnlock()

	if peer != nil {
		peer.mu.RLock()
		dynHost := strings.TrimSpace(peer.remoteHostPort)
		peer.mu.RUnlock()
		if dynHost != "" && !strings.EqualFold(dynHost, localAdv) {
			return dynHost
		}
	}
	if cfgAlt != "" && !strings.EqualFold(cfgAlt, localAdv) {
		return cfgAlt
	}
	return ""
}

func (h *Hub) isPeerConnected() bool {
	h.mu.RLock()
	ok := h.clusterPeer != nil
	h.mu.RUnlock()
	return ok
}

func (h *Hub) isPeerAndroidOnline() bool {
	h.mu.RLock()
	peer := h.clusterPeer
	h.mu.RUnlock()
	if peer == nil {
		return false
	}
	peer.mu.RLock()
	alive := peer.remoteAndroidAlive
	peer.mu.RUnlock()
	return alive
}

func (h *Hub) isPeerIOSOnline() bool {
	h.mu.RLock()
	alive := h.isPeerIOSOnlineLocked()
	h.mu.RUnlock()
	return alive
}

func (h *Hub) isPeerIOSOnlineLocked() bool {
	if h.clusterPeer == nil {
		return false
	}
	h.clusterPeer.mu.RLock()
	alive := h.clusterPeer.remoteIOSAlive
	h.clusterPeer.mu.RUnlock()
	return alive
}

// shouldDelegatePushToPeer implements the Single-Push Iron Law across CN + Global nodes:
// returns true ONLY when the peer trunk is live, the remote peer has APNs configured, AND either
// local APNs is disabled or the remote peer is the "global" node (direct <15ms route to Apple APNs).
func (h *Hub) shouldDelegatePushToPeer() bool {
	h.mu.RLock()
	peer := h.clusterPeer
	h.mu.RUnlock()
	if peer == nil {
		return false
	}
	peer.mu.RLock()
	remotePush := peer.remotePushEnabled
	remoteRegion := strings.ToLower(strings.TrimSpace(peer.remoteRegion))
	peer.mu.RUnlock()
	if !remotePush {
		return false
	}
	localPush := h.cfg.Push != nil && h.cfg.Push.Enabled()
	if !localPush {
		return true
	}
	localRegion := strings.ToLower(strings.TrimSpace(h.cfg.Cluster.Region))
	return remoteRegion == "global" && localRegion != "global"
}

// ServePeerWS handles inbound `/ws/peer` TLS 1.3 mTLS federation connections from a sibling cluster node.
func (h *Hub) ServePeerWS(w http.ResponseWriter, r *http.Request) {
	if h.closed.Load() {
		http.Error(w, "server shutting down", http.StatusServiceUnavailable)
		return
	}
	peerCN, err := VerifyClusterPeerMTLS(r)
	if err != nil {
		h.log.Warn("Rejected unauthorized /ws/peer connection", "remote", r.RemoteAddr, "err", err)
		http.Error(w, "cluster peer mTLS required", http.StatusUnauthorized)
		return
	}

	ws, err := h.upgrader.Upgrade(w, r, nil)
	if err != nil {
		h.log.Warn("Peer WebSocket upgrade failed", "remote", r.RemoteAddr, "err", err)
		return
	}
	setWebSocketTCPNoDelay(ws)
	h.log.Info("Accepted inbound cluster peer mTLS trunk", "peer_cn", peerCN, "remote", r.RemoteAddr)
	h.runClusterPeerSession(r.Context(), ws)
}

func (h *Hub) startOutboundPeerLoop(ctx context.Context) {
	peerURL := strings.TrimSpace(h.cfg.Cluster.PeerURL)
	if peerURL == "" {
		return
	}
	if len(h.cfg.Cluster.CAPEM) == 0 || len(h.cfg.Cluster.PeerCertPEM) == 0 || len(h.cfg.Cluster.PeerKeyPEM) == 0 {
		h.log.Warn("Cluster PeerURL configured without CAPEM/PeerCertPEM/PeerKeyPEM; outbound mTLS peering disabled", "peer_url", peerURL)
		return
	}

	go func() {
		backoff := peerReconnectInitialBackoff
		for {
			if ctx.Err() != nil || h.closed.Load() {
				return
			}
			// Avoid opening a duplicate outbound trunk if an inbound peer trunk is already healthy.
			if h.isPeerConnected() {
				select {
				case <-ctx.Done():
					return
				case <-time.After(2 * time.Second):
				}
				continue
			}

			ws, err := h.dialClusterPeer(ctx, peerURL)
			if err != nil {
				h.log.Debug("Outbound cluster peer dial retry", "peer_url", peerURL, "backoff", backoff, "err", err)
				select {
				case <-ctx.Done():
					return
				case <-time.After(backoff):
				}
				backoff *= 2
				if backoff > peerReconnectMaxBackoff {
					backoff = peerReconnectMaxBackoff
				}
				continue
			}
			backoff = peerReconnectInitialBackoff
			setWebSocketTCPNoDelay(ws)
			h.log.Info("Connected outbound cluster peer mTLS trunk", "peer_url", peerURL)
			h.runClusterPeerSession(ctx, ws)
		}
	}()
}

func (h *Hub) dialClusterPeer(ctx context.Context, peerURL string) (*websocket.Conn, error) {
	cert, err := tls.X509KeyPair(h.cfg.Cluster.PeerCertPEM, h.cfg.Cluster.PeerKeyPEM)
	if err != nil {
		return nil, err
	}
	// Trust both public system CAs (e.g. Let's Encrypt ISRG Root X1) and the private CellBridge Root CA.
	pool, sysErr := x509.SystemCertPool()
	if sysErr != nil || pool == nil {
		pool = x509.NewCertPool()
	}
	if !pool.AppendCertsFromPEM(h.cfg.Cluster.CAPEM) {
		return nil, errors.New("invalid cluster CA PEM")
	}
	dialCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()

	dialer := websocket.Dialer{
		HandshakeTimeout: 8 * time.Second,
		TLSClientConfig: &tls.Config{
			MinVersion:   tls.VersionTLS13,
			RootCAs:      pool,
			Certificates: []tls.Certificate{cert},
		},
	}
	ws, _, err := dialer.DialContext(dialCtx, peerURL, nil)
	return ws, err
}

func (h *Hub) runClusterPeerSession(ctx context.Context, ws *websocket.Conn) {
	peer := &clusterPeerConn{
		id:       "peer-" + time.Now().UTC().Format("150405.000"),
		ws:       ws,
		ctrlCh:   make(chan []byte, peerControlChanBuffer),
		rtpCh:    make(chan []byte, peerRTPChanBuffer),
		closedCh: make(chan struct{}),
	}

	h.mu.Lock()
	prev := h.clusterPeer
	h.clusterPeer = peer
	h.mu.Unlock()
	if prev != nil {
		prev.close()
	}

	defer func() {
		peer.close()
		var notifyIOSOffline bool
		h.mu.Lock()
		if h.clusterPeer == peer {
			h.clusterPeer = nil
			notifyIOSOffline = len(h.androidPeers) == 0 && len(h.iosPeers) > 0
		}
		h.mu.Unlock()
		if notifyIOSOffline {
			// Push updated SyncSnapshot so local iOS clients reflect Android offline if peer dropped
			h.pushPresenceSnapshotToLocalIOS(context.Background())
		}
		h.log.Info("Cluster peer mTLS trunk disconnected", "peer_id", peer.id)
	}()

	go h.writeClusterPeerPump(peer)

	// Immediately exchange Hello + Full SQLite State Snapshot upon trunk establishment!
	h.sendPeerHello(peer)
	h.sendPeerClusterSnapshot(context.Background(), peer)

	ws.SetReadLimit(16 << 20)
	_ = ws.SetReadDeadline(time.Now().Add(wsPongWait))
	ws.SetPongHandler(func(string) error {
		_ = ws.SetReadDeadline(time.Now().Add(wsPongWait))
		return nil
	})

	for {
		msgType, data, err := ws.ReadMessage()
		if err != nil {
			return
		}
		_ = ws.SetReadDeadline(time.Now().Add(wsPongWait))

		if msgType == websocket.BinaryMessage {
			h.handlePeerBinaryRTP(data)
			continue
		}

		var frame peerWireFrame
		if err := json.Unmarshal(data, &frame); err != nil {
			continue
		}
		h.handlePeerControlFrame(ctx, peer, &frame)
	}
}

func (h *Hub) writeClusterPeerPump(peer *clusterPeerConn) {
	pingTicker := time.NewTicker(wsPingPeriod)
	defer func() {
		pingTicker.Stop()
		peer.close()
	}()

	for {
		// Prioritize draining control frames and low-latency RTP voice packets
		select {
		case <-peer.closedCh:
			return
		case ctrlData := <-peer.ctrlCh:
			_ = peer.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
			if err := peer.ws.WriteMessage(websocket.TextMessage, ctrlData); err != nil {
				return
			}
		case rtpFrame := <-peer.rtpCh:
			_ = peer.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
			if err := peer.ws.WriteMessage(websocket.BinaryMessage, rtpFrame); err != nil {
				return
			}
		case <-pingTicker.C:
			_ = peer.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
			if err := peer.ws.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		}
	}
}

func (h *Hub) sendPeerControl(peer *clusterPeerConn, frame *peerWireFrame) bool {
	if peer == nil || frame == nil {
		return false
	}
	raw, err := json.Marshal(frame)
	if err != nil {
		return false
	}
	select {
	case <-peer.closedCh:
		return false
	case peer.ctrlCh <- raw:
		return true
	default:
		return false
	}
}

func (h *Hub) broadcastPeerControl(frame *peerWireFrame) bool {
	h.mu.RLock()
	peer := h.clusterPeer
	h.mu.RUnlock()
	return h.sendPeerControl(peer, frame)
}

func (h *Hub) sendPeerHello(peer *clusterPeerConn) {
	h.mu.RLock()
	andAlive := len(h.androidPeers) > 0
	iosAlive := len(h.iosPeers) > 0
	var simBytes []byte
	if h.latestSimStatus != nil {
		simBytes, _ = proto.Marshal(h.latestSimStatus)
	}
	h.mu.RUnlock()

	h.sendPeerControl(peer, &peerWireFrame{
		Kind:               "hello",
		NodeID:             h.nodeID(),
		Region:             h.cfg.Cluster.Region,
		AdvertisedHostPort: h.cfg.Cluster.AdvertisedHostPort,
		PushEnabled:        h.cfg.Push != nil && h.cfg.Push.Enabled(),
		AndroidOnline:      andAlive,
		IOSOnline:          iosAlive,
		SimStatusProto:     simBytes,
	})
}

// BroadcastLocalPresenceToPeer notifies the sibling cluster node whenever Android/iOS connects or disconnects locally.
func (h *Hub) BroadcastLocalPresenceToPeer() {
	h.mu.RLock()
	peer := h.clusterPeer
	andAlive := len(h.androidPeers) > 0
	iosAlive := len(h.iosPeers) > 0
	var simBytes []byte
	if h.latestSimStatus != nil {
		simBytes, _ = proto.Marshal(h.latestSimStatus)
	}
	h.mu.RUnlock()
	if peer == nil {
		return
	}
	h.sendPeerControl(peer, &peerWireFrame{
		Kind:           "presence",
		NodeID:         h.nodeID(),
		AndroidOnline:  andAlive,
		IOSOnline:      iosAlive,
		SimStatusProto: simBytes,
	})
}

// TriggerClusterStateSync replicates enrollment tokens, enrolled/revoked devices, and push registrations to the peer node.
func (h *Hub) TriggerClusterStateSync(ctx context.Context) {
	h.mu.RLock()
	peer := h.clusterPeer
	h.mu.RUnlock()
	if peer == nil {
		return
	}
	h.sendPeerClusterSnapshot(ctx, peer)
}

func (h *Hub) sendPeerClusterSnapshot(ctx context.Context, peer *clusterPeerConn) {
	if peer == nil || h.cfg.Store == nil {
		return
	}
	snap, err := h.cfg.Store.ExportClusterSyncSnapshot(ctx)
	if err != nil || snap == nil {
		return
	}
	h.sendPeerControl(peer, &peerWireFrame{
		Kind:     "snapshot",
		NodeID:   h.nodeID(),
		Snapshot: snap,
	})
}

func (h *Hub) forwardEnvelopeToPeer(env *bridgev1.Envelope, pushDelegated bool) bool {
	if env == nil {
		return false
	}
	h.mu.RLock()
	peer := h.clusterPeer
	h.mu.RUnlock()
	if peer == nil {
		return false
	}
	rawProto, err := proto.Marshal(env)
	if err != nil {
		return false
	}
	return h.sendPeerControl(peer, &peerWireFrame{
		Kind:          "envelope",
		NodeID:        h.nodeID(),
		EnvelopeProto: rawProto,
		PushDelegated: pushDelegated,
	})
}

// ForwardLocalTrackRTP streams raw zero-transcode 20ms Opus RTP packets across the CN <-> Global `:8443` mTLS trunk.
func (h *Hub) ForwardLocalTrackRTP(callID string, fromLeg media.Leg, rawRTP []byte) {
	if len(callID) == 0 || len(callID) > 250 || len(rawRTP) == 0 {
		return
	}
	h.mu.RLock()
	peer := h.clusterPeer
	h.mu.RUnlock()
	if peer == nil {
		return
	}

	dirByte := peerRTPDirAndroidToIOS
	if fromLeg == media.LegIOS {
		dirByte = peerRTPDirIOSToAndroid
	}
	idLen := len(callID)
	frame := make([]byte, 3+idLen+len(rawRTP))
	frame[0] = peerRTPMagicByte
	frame[1] = dirByte
	frame[2] = byte(idLen)
	copy(frame[3:3+idLen], callID)
	copy(frame[3+idLen:], rawRTP)

	select {
	case <-peer.closedCh:
	case peer.rtpCh <- frame:
	default:
		// Drop oldest RTP voice frame rather than stalling Pion real-time audio loop on transient TCP jitter
	}
}

func (h *Hub) handlePeerBinaryRTP(data []byte) {
	if len(data) < 5 || data[0] != peerRTPMagicByte || h.cfg.Media == nil {
		return
	}
	dirByte := data[1]
	idLen := int(data[2])
	if len(data) <= 3+idLen {
		return
	}
	callID := string(data[3 : 3+idLen])
	rawRTP := data[3+idLen:]

	sess, ok := h.cfg.Media.GetSession(callID)
	if !ok || sess == nil {
		return
	}
	toLeg := media.LegIOS
	if dirByte == peerRTPDirIOSToAndroid {
		toLeg = media.LegAndroid
	}
	_ = sess.InjectRemotePeerRTP(toLeg, rawRTP)
}

func (h *Hub) handlePeerControlFrame(ctx context.Context, peer *clusterPeerConn, frame *peerWireFrame) {
	switch frame.Kind {
	case "hello":
		peer.mu.Lock()
		peer.remoteNodeID = frame.NodeID
		peer.remoteRegion = frame.Region
		peer.remoteHostPort = frame.AdvertisedHostPort
		peer.remotePushEnabled = frame.PushEnabled
		peer.remoteAndroidAlive = frame.AndroidOnline
		peer.remoteIOSAlive = frame.IOSOnline
		peer.mu.Unlock()
		h.log.Info("Cluster peer handshake complete",
			"remote_node", frame.NodeID,
			"remote_region", frame.Region,
			"remote_host", frame.AdvertisedHostPort,
			"remote_android_online", frame.AndroidOnline,
			"remote_ios_online", frame.IOSOnline)
		h.applyPeerSimStatusIfPresent(ctx, frame.SimStatusProto)
		if frame.AndroidOnline {
			h.cancelAndroidOfflineGraceTimer()
			h.pushPresenceSnapshotToLocalIOS(ctx)
		}

	case "presence":
		peer.mu.Lock()
		wasAndroid := peer.remoteAndroidAlive
		peer.remoteAndroidAlive = frame.AndroidOnline
		peer.remoteIOSAlive = frame.IOSOnline
		peer.mu.Unlock()
		h.applyPeerSimStatusIfPresent(ctx, frame.SimStatusProto)
		if frame.AndroidOnline {
			h.cancelAndroidOfflineGraceTimer()
		}
		if wasAndroid != frame.AndroidOnline {
			h.pushPresenceSnapshotToLocalIOS(ctx)
		}

	case "snapshot":
		if h.cfg.Store == nil || frame.Snapshot == nil {
			return
		}
		updatedPol, err := h.cfg.Store.ApplyClusterSyncSnapshot(ctx, frame.Snapshot)
		if err != nil {
			h.log.Warn("ApplyClusterSyncSnapshot warning", "err", err)
			return
		}
		// Drop devices revoked on the peer node before anything below is sent to them.
		h.EnforceRevocations(ctx)
		if updatedPol != nil {
			san := SanitizeCallShieldPolicy(updatedPol)
			h.mu.Lock()
			h.shieldPolicy = san
			h.attachSpamIntelTelemetry(ctx, h.shieldPolicy)
			copyPol := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
			h.mu.Unlock()

			syncEnv := &bridgev1.Envelope{
				Type:        "shield.policy_sync",
				TimestampMs: time.Now().UnixMilli(),
				SenderRole:  bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload:     &bridgev1.Envelope_CallShieldPolicy{CallShieldPolicy: copyPol},
			}
			h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, syncEnv)
			h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, syncEnv)
		}
		// Flush any replicated pending outbound SMS if Android is connected to THIS node!
		h.flushPendingOutboundSMSToLocalAndroid(ctx)
		// Refresh local iOS clients with newly replicated SMS / call logs!
		h.pushPresenceSnapshotToLocalIOS(ctx)

	case "request_sync":
		h.sendPeerClusterSnapshot(ctx, peer)

	case "envelope":
		if len(frame.EnvelopeProto) == 0 {
			return
		}
		env := &bridgev1.Envelope{}
		if err := proto.Unmarshal(frame.EnvelopeProto, env); err != nil {
			return
		}
		h.handlePeerForwardedEnvelope(ctx, env, frame.PushDelegated)
	}
}

func (h *Hub) applyPeerSimStatusIfPresent(ctx context.Context, raw []byte) {
	if len(raw) == 0 {
		return
	}
	st := &bridgev1.SimStatusSync{}
	if proto.Unmarshal(raw, st) != nil {
		return
	}
	h.mu.Lock()
	// Only overwrite local SimStatus if no Android gateway is directly attached locally
	shouldApply := len(h.androidPeers) == 0
	if shouldApply {
		h.latestSimStatus = st
	}
	h.mu.Unlock()
	if shouldApply {
		if h.cfg.Store != nil {
			_ = h.cfg.Store.SaveDeviceStatus(ctx, st)
		}
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "sim.status_sync",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			Payload:    &bridgev1.Envelope_SimStatusSync{SimStatusSync: st},
		})
	}
}

func (h *Hub) cancelAndroidOfflineGraceTimer() {
	h.mu.Lock()
	if h.offlineGraceCancel != nil {
		h.offlineGraceCancel()
		h.offlineGraceCancel = nil
	}
	h.mu.Unlock()
}

func (h *Hub) flushPendingOutboundSMSToLocalAndroid(ctx context.Context) {
	if h.cfg.Store == nil {
		return
	}
	h.mu.RLock()
	hasLocalAndroid := len(h.androidPeers) > 0
	h.mu.RUnlock()
	if !hasLocalAndroid {
		return
	}
	pending, err := h.cfg.Store.ListPendingOutboundSMS(ctx, 100)
	if err != nil || len(pending) == 0 {
		return
	}
	for _, outSMS := range pending {
		sent := h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
			Type:       "sms.outbound",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload:    &bridgev1.Envelope_SmsOutbound{SmsOutbound: outSMS},
		})
		if sent > 0 {
			_ = h.cfg.Store.MarkOutboundSMSSentToAndroid(ctx, outSMS.MsgId)
		}
	}
}

func (h *Hub) pushPresenceSnapshotToLocalIOS(ctx context.Context) {
	h.mu.RLock()
	peers := make([]*peerConn, 0, len(h.iosPeers))
	for _, p := range h.iosPeers {
		peers = append(peers, p)
	}
	h.mu.RUnlock()
	for _, p := range peers {
		h.sendSyncSnapshot(ctx, p, 0)
	}
}

func (h *Hub) nodeID() string {
	if id := strings.TrimSpace(h.cfg.Cluster.NodeID); id != "" {
		return id
	}
	return "primary"
}

// handlePeerForwardedEnvelope executes signaling, persistence, WebRTC leg allocation, and delegated APNs
// on the receiving cluster node WITHOUT re-forwarding back across the peer trunk.
func (h *Hub) handlePeerForwardedEnvelope(ctx context.Context, env *bridgev1.Envelope, pushDelegated bool) {
	switch payload := env.Payload.(type) {
	case *bridgev1.Envelope_SimStatusSync:
		st := payload.SimStatusSync
		if st == nil {
			return
		}
		h.mu.Lock()
		h.latestSimStatus = st
		h.mu.Unlock()
		if h.cfg.Store != nil {
			_ = h.cfg.Store.SaveDeviceStatus(ctx, st)
		}
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "sim.status_sync",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			Payload:    &bridgev1.Envelope_SimStatusSync{SimStatusSync: st},
		})

	case *bridgev1.Envelope_SmsInbound:
		sms := payload.SmsInbound
		if sms == nil {
			return
		}
		canonical := sms
		if h.cfg.Store != nil {
			if _, can, err := h.cfg.Store.SaveInboundSMS(ctx, sms); err == nil && can != nil {
				canonical = can
			}
		}
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "sms.inbound",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			Payload:    &bridgev1.Envelope_SmsInbound{SmsInbound: canonical},
		})
		if pushDelegated {
			h.dispatchSMSAlertPushLocal(ctx, canonical)
		}

	case *bridgev1.Envelope_SmsAck:
		if h.cfg.Store != nil && payload.SmsAck != nil {
			_ = h.cfg.Store.AckInboundSMS(ctx, payload.SmsAck.MsgId)
		}

	case *bridgev1.Envelope_SmsOutbound:
		out := payload.SmsOutbound
		if out == nil {
			return
		}
		if h.cfg.Store != nil {
			state, err := h.cfg.Store.EnqueueOutboundSMS(ctx, out)
			if err == nil && state.AlreadySentToAndroid {
				return
			}
		}
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "sms.outbound",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
			Payload:    &bridgev1.Envelope_SmsOutbound{SmsOutbound: out},
		})
		sent := h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
			Type:       "sms.outbound",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
			Payload:    &bridgev1.Envelope_SmsOutbound{SmsOutbound: out},
		})
		if sent > 0 && h.cfg.Store != nil {
			_ = h.cfg.Store.MarkOutboundSMSSentToAndroid(ctx, out.MsgId)
		}

	case *bridgev1.Envelope_SmsSendResult:
		res := payload.SmsSendResult
		if res == nil {
			return
		}
		if h.cfg.Store != nil {
			_ = h.cfg.Store.UpdateOutboundSMSResult(ctx, res)
		}
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "sms.send_result",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			Payload:    &bridgev1.Envelope_SmsSendResult{SmsSendResult: res},
		})

	case *bridgev1.Envelope_DeviceCommand:
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
			Type:       "device.command",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
			Payload:    &bridgev1.Envelope_DeviceCommand{DeviceCommand: payload.DeviceCommand},
		})

	case *bridgev1.Envelope_DeviceCommandResult:
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "device.command_result",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			Payload:    &bridgev1.Envelope_DeviceCommandResult{DeviceCommandResult: payload.DeviceCommandResult},
		})

	case *bridgev1.Envelope_SystemAlert:
		alert := payload.SystemAlert
		if alert == nil {
			return
		}
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "system.alert",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			Payload:    &bridgev1.Envelope_SystemAlert{SystemAlert: alert},
		})
		if pushDelegated {
			h.dispatchSystemAlertPushLocal(ctx, alert)
		}

	case *bridgev1.Envelope_CallShieldPolicy:
		pol := SanitizeCallShieldPolicy(payload.CallShieldPolicy)
		h.mu.Lock()
		if h.shieldPolicy != nil && pol.UpdatedAtMs < h.shieldPolicy.UpdatedAtMs {
			h.mu.Unlock()
			return
		}
		h.shieldPolicy = pol
		if h.cfg.Store != nil && len(pol.WhitelistNumbers) > 0 {
			_ = h.cfg.Store.DeleteSpamIntelForWhitelist(ctx, pol.WhitelistNumbers)
		}
		h.attachSpamIntelTelemetry(ctx, h.shieldPolicy)
		copyPol := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
		h.mu.Unlock()
		if h.cfg.Store != nil {
			_ = h.cfg.Store.SaveCallShieldPolicy(ctx, copyPol)
		}
		syncEnv := &bridgev1.Envelope{
			Type:        "shield.policy_sync",
			TimestampMs: copyPol.UpdatedAtMs,
			SenderRole:  bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload:     &bridgev1.Envelope_CallShieldPolicy{CallShieldPolicy: copyPol},
		}
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, syncEnv)
		h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, syncEnv)

	case *bridgev1.Envelope_CallIntercepted:
		h.handleCallInterceptedInternal(ctx, payload.CallIntercepted, true)

	case *bridgev1.Envelope_ShieldIntelReport:
		h.handleShieldIntelReportInternal(ctx, payload.ShieldIntelReport, true)

	case *bridgev1.Envelope_CallInboundRinging:
		h.handlePeerCallInboundRinging(ctx, payload.CallInboundRinging, pushDelegated)

	case *bridgev1.Envelope_CallDial:
		h.handlePeerCallDial(ctx, payload.CallDial)

	case *bridgev1.Envelope_CallAnswer:
		h.handlePeerCallAnswer(ctx, payload.CallAnswer)

	case *bridgev1.Envelope_CallReject:
		h.handlePeerCallReject(ctx, payload.CallReject)

	case *bridgev1.Envelope_CallHangup:
		h.handlePeerCallHangup(ctx, payload.CallHangup, env.SenderRole)

	case *bridgev1.Envelope_CallStateChanged:
		h.handlePeerCallStateChanged(ctx, payload.CallStateChanged, env.SenderRole)

	case *bridgev1.Envelope_CallDtmf:
		target := bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
		if env.SenderRole == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
			target = bridgev1.DeviceRole_DEVICE_ROLE_IOS
		}
		h.broadcastToLocalRole(target, &bridgev1.Envelope{
			Type:       "call.dtmf",
			SenderRole: env.SenderRole,
			Payload:    &bridgev1.Envelope_CallDtmf{CallDtmf: payload.CallDtmf},
		})

	case *bridgev1.Envelope_CallHold:
		h.handlePeerCallHold(ctx, payload.CallHold, env.SenderRole)
	}
}

func (h *Hub) handlePeerCallInboundRinging(ctx context.Context, msg *bridgev1.CallInboundRinging, pushDelegated bool) {
	if msg == nil || msg.CallId == "" {
		return
	}
	nowMs := time.Now().UnixMilli()

	// Allocate a local WebRTC iOS leg on THIS server node so an iPhone connected to this region
	// pairs WebRTC ICE locally (`<25ms`) and pumps zero-transcode RTP over the `:8443` mTLS peer trunk!
	var localIOSOfferSDP string
	if h.cfg.Media != nil {
		if sess, err := h.cfg.Media.GetOrCreateSession(msg.CallId); err == nil {
			sess.SetRemotePeerForward(media.LegIOS, true)
			if offer, oErr := sess.CreateServerOffer(media.LegIOS, false); oErr == nil {
				localIOSOfferSDP = offer
			}
		}
	}

	parkCtx, parkCancel := context.WithCancel(context.Background())
	call := &activeCall{
		callID:           msg.CallId,
		direction:        "inbound",
		subID:            msg.SubId,
		slotIndex:        msg.SlotIndex,
		simLabel:         msg.SimLabel,
		remoteNumber:     msg.CallerNumber,
		state:            bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS,
		iosSDPOffer:      localIOSOfferSDP,
		startedAtMs:      nowMs,
		parkingCancel:    parkCancel,
		remoteAndroidLeg: true,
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
	go h.runParkingTimer(parkCtx, msg.CallId)

	outMsg := &bridgev1.CallInboundRinging{
		CallId:       msg.CallId,
		SubId:        msg.SubId,
		SlotIndex:    msg.SlotIndex,
		CallerNumber: msg.CallerNumber,
		CallerName:   msg.CallerName,
		SimLabel:     msg.SimLabel,
		SdpOffer:     localIOSOfferSDP,
	}
	h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
		Type:       "call.inbound_ringing",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload:    &bridgev1.Envelope_CallInboundRinging{CallInboundRinging: outMsg},
	})
	if iosConnected && h.cfg.Media != nil {
		if sess, ok := h.cfg.Media.GetSession(msg.CallId); ok {
			for _, ice := range sess.LocalICECandidates(media.LegIOS) {
				h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
					Type:       "rtc.ice",
					SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
					Payload:    &bridgev1.Envelope_RtcIce{RtcIce: ice},
				})
			}
		}
	}

	if pushDelegated {
		h.dispatchVoIPPushLocal(ctx, push.VoIPCallPayload{
			CallID:       msg.CallId,
			CallerNumber: msg.CallerNumber,
			CallerName:   msg.CallerName,
			SubID:        msg.SubId,
			SlotIndex:    msg.SlotIndex,
			SimLabel:     msg.SimLabel,
			SDPOffer:     localIOSOfferSDP,
			SentAtMs:     nowMs,
		})
	}
}

func (h *Hub) handlePeerCallDial(ctx context.Context, msg *bridgev1.CallDial) {
	if msg == nil || msg.CallId == "" {
		return
	}
	h.mu.RLock()
	hasLocalAndroid := len(h.androidPeers) > 0
	h.mu.RUnlock()
	if !hasLocalAndroid {
		return
	}

	var localAndroidOfferSDP string
	if h.cfg.Media != nil {
		if sess, err := h.cfg.Media.GetOrCreateSession(msg.CallId); err == nil {
			sess.SetRemotePeerForward(media.LegAndroid, true)
			if offer, oErr := sess.CreateServerOffer(media.LegAndroid, false); oErr == nil {
				localAndroidOfferSDP = offer
			}
		}
	}

	dialCtx, dialCancel := context.WithCancel(context.Background())
	h.mu.Lock()
	resolvedSlot, resolvedSimLabel := h.resolveSimMetaLocked(msg.SubId)
	call := &activeCall{
		callID:        msg.CallId,
		direction:     "outbound",
		subID:         msg.SubId,
		slotIndex:     resolvedSlot,
		simLabel:      resolvedSimLabel,
		remoteNumber:  msg.CalleeNumber,
		state:         bridgev1.CallState_CALL_STATE_DIALING,
		startedAtMs:   time.Now().UnixMilli(),
		parkingCancel: dialCancel,
		remoteIOSLeg:  true,
	}
	if prev, exists := h.calls[msg.CallId]; exists {
		prev.cancelTimersLocked()
	}
	h.calls[msg.CallId] = call
	logEntry := call.toLogEntryLocked()
	h.mu.Unlock()
	h.persistCallEntry(ctx, logEntry)

	go h.runDialingTimer(dialCtx, msg.CallId)

	h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
		Type:       "call.dial",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{
				CallId:       msg.CallId,
				SubId:        msg.SubId,
				CalleeNumber: msg.CalleeNumber,
				SdpOffer:     localAndroidOfferSDP,
			},
		},
	})
	if h.cfg.Media != nil {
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

func (h *Hub) handlePeerCallAnswer(ctx context.Context, msg *bridgev1.CallAnswer) {
	if msg == nil || msg.CallId == "" {
		return
	}
	var logEntry *bridgev1.CallLogEntry
	var hasLocalAndroidLeg bool
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		if c.parkingCancel != nil {
			c.parkingCancel()
			c.parkingCancel = nil
		}
		c.state = bridgev1.CallState_CALL_STATE_ACTIVE
		c.answeredAtMs = time.Now().UnixMilli()
		c.remoteIOSLeg = true
		hasLocalAndroidLeg = !c.remoteAndroidLeg
		h.startMaxCallDurationLocked(c)
		logEntry = c.toLogEntryLocked()
	}
	h.mu.Unlock()

	if ok {
		h.persistCallEntry(ctx, logEntry)
	}
	if hasLocalAndroidLeg && h.cfg.Media != nil {
		if sess, exists := h.cfg.Media.GetSession(msg.CallId); exists {
			sess.SetRemotePeerForward(media.LegAndroid, true)
		}
	}

	// Stop ringing any secondary iOS device attached to THIS node ("answered elsewhere").
	h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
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

	// Instruct local Android gateway (if attached to THIS node) to answer the cellular call!
	h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
		Type:       "call.answer",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallAnswer{
			CallAnswer: &bridgev1.CallAnswer{CallId: msg.CallId},
		},
	})
}

func (h *Hub) handlePeerCallReject(ctx context.Context, msg *bridgev1.CallReject) {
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
		delete(h.calls, msg.CallId)
	}
	h.mu.Unlock()

	if h.cfg.Media != nil {
		h.cfg.Media.CloseSession(msg.CallId)
	}
	if ok {
		h.persistCallEntry(ctx, logEntry)
	}

	h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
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
	h.broadcastToLocalRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
		Type:       "call.reject",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallReject{
			CallReject: &bridgev1.CallReject{
				CallId: msg.CallId,
				Reason: reason,
			},
		},
	})
}

func (h *Hub) handlePeerCallHangup(ctx context.Context, msg *bridgev1.CallHangup, senderRole bridgev1.DeviceRole) {
	if msg == nil || msg.CallId == "" {
		return
	}
	nowMs := time.Now().UnixMilli()
	reason := msg.Reason

	var logEntry *bridgev1.CallLogEntry
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		c.cancelTimersLocked()
		if senderRole == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID &&
			(c.state == bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS || c.state == bridgev1.CallState_CALL_STATE_IOS_RINGING) {
			reason = bridgev1.HangupReason_HANGUP_REASON_REMOTE_CANCEL
			c.deliveredCancelTo = make(map[string]bool)
			h.recentCanceled[msg.CallId] = c
		} else if reason == bridgev1.HangupReason_HANGUP_REASON_UNSPECIFIED {
			if senderRole == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
				reason = bridgev1.HangupReason_HANGUP_REASON_REMOTE_HANGUP
			} else {
				reason = bridgev1.HangupReason_HANGUP_REASON_IOS_HANGUP
			}
		}
		c.state = bridgev1.CallState_CALL_STATE_ENDED
		c.hangupReason = reason
		c.endedAtMs = nowMs
		logEntry = c.toLogEntryLocked()
		delete(h.calls, msg.CallId)
	} else if senderRole == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		h.earlyHangupTombstones[msg.CallId] = nowMs
	}
	h.mu.Unlock()

	if h.cfg.Media != nil {
		h.cfg.Media.CloseSession(msg.CallId)
	}
	if ok {
		h.persistCallEntry(ctx, logEntry)
	}

	target := bridgev1.DeviceRole_DEVICE_ROLE_IOS
	if senderRole == bridgev1.DeviceRole_DEVICE_ROLE_IOS {
		target = bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	}
	h.broadcastToLocalRole(target, &bridgev1.Envelope{
		Type:       "call.hangup",
		SenderRole: senderRole,
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: msg.CallId,
				Reason: reason,
				Detail: msg.Detail,
			},
		},
	})
}

func (h *Hub) handlePeerCallStateChanged(ctx context.Context, msg *bridgev1.CallStateChanged, senderRole bridgev1.DeviceRole) {
	if msg == nil || msg.CallId == "" {
		return
	}
	var logEntry *bridgev1.CallLogEntry
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		c.state = msg.State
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
	if senderRole == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		target = bridgev1.DeviceRole_DEVICE_ROLE_IOS
	} else if senderRole == bridgev1.DeviceRole_DEVICE_ROLE_IOS {
		target = bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	}
	h.broadcastToLocalRole(target, &bridgev1.Envelope{
		Type:       "call.state_changed",
		SenderRole: senderRole,
		Payload:    &bridgev1.Envelope_CallStateChanged{CallStateChanged: msg},
	})
}

func (h *Hub) handlePeerCallHold(ctx context.Context, msg *bridgev1.CallHold, senderRole bridgev1.DeviceRole) {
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
	if senderRole == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		target = bridgev1.DeviceRole_DEVICE_ROLE_IOS
	}
	h.broadcastToLocalRole(target, &bridgev1.Envelope{
		Type:       "call.hold",
		SenderRole: senderRole,
		Payload:    &bridgev1.Envelope_CallHold{CallHold: msg},
	})
}
