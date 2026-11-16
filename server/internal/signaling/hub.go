package signaling

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/cellbridge/server/internal/media"
	"github.com/cellbridge/server/internal/pb"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/push"
	"github.com/cellbridge/server/internal/store"
	"github.com/google/uuid"
	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
)

const (
	DefaultParkingTimeout = 35 * time.Second
	wsWriteWait           = 10 * time.Second
	wsPongWait            = 55 * time.Second
	wsPingPeriod          = 20 * time.Second
)

// HubConfig configures the signaling coordinator, dependencies, and timeouts.
type HubConfig struct {
	Auth           AuthConfig
	Store          *store.Store
	Media          *media.BridgeManager
	TURN           *media.EmbeddedTURN
	Push           *push.Sender
	ParkingTimeout time.Duration
	Logger         *slog.Logger
}

type activeCall struct {
	callID        string
	direction     string // "inbound" | "outbound"
	subID         int32
	slotIndex     int32
	simLabel      string
	remoteNumber  string
	state         bridgev1.CallState
	hangupReason  bridgev1.HangupReason
	iosSDPOffer   string
	startedAtMs   int64
	answeredAtMs  int64
	endedAtMs     int64
	parkingCancel context.CancelFunc
}

type peerConn struct {
	id         string
	role       bridgev1.DeviceRole
	deviceID   string
	format     pb.WireFormat
	ws         *websocket.Conn
	sendCh     chan []byte
	closeOnce  sync.Once
	closedCh   chan struct{}
	lastAckSeq atomic.Uint64
}

func (p *peerConn) wsMessageType() int {
	if p.format == pb.WireFormatJSON {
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

	mu             sync.RWMutex
	androidPeers   map[string]*peerConn
	iosPeers       map[string]*peerConn
	calls          map[string]*activeCall
	recentCanceled map[string]*activeCall // Retained briefly so late PushKit-woken iOS gets immediate REMOTE_CANCEL
	lastThermalPush time.Time
}

// NewHub constructs a new signaling Hub and wires local WebRTC ICE callbacks.
func NewHub(cfg HubConfig) *Hub {
	if cfg.ParkingTimeout <= 0 {
		cfg.ParkingTimeout = DefaultParkingTimeout
	}
	log := cfg.Logger
	if log == nil {
		log = slog.Default()
	}

	return &Hub{
		cfg:  cfg,
		log:  log,
		upgrader: websocket.Upgrader{
			ReadBufferSize:  16 * 1024,
			WriteBufferSize: 16 * 1024,
			CheckOrigin:     func(r *http.Request) bool { return true },
		},
		androidPeers:   make(map[string]*peerConn),
		iosPeers:       make(map[string]*peerConn),
		calls:          make(map[string]*activeCall),
		recentCanceled: make(map[string]*activeCall),
	}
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

// HandleLegState logs WebRTC PeerConnection state transitions.
func (h *Hub) HandleLegState(callID string, leg media.Leg, state webrtc.PeerConnectionState) {
	h.log.Info("WebRTC leg state changed", "call_id", callID, "leg", leg.String(), "state", state.String())
}

// ServeWS authenticates and upgrades an incoming HTTP request into a bidirectional signaling WebSocket.
func (h *Hub) ServeWS(w http.ResponseWriter, r *http.Request) {
	authPeer, err := AuthenticateRequest(h.cfg.Auth, r)
	if err != nil {
		h.log.Warn("Rejected unauthorized WebSocket request", "remote", r.RemoteAddr, "err", err)
		http.Error(w, "unauthorized: "+err.Error(), http.StatusUnauthorized)
		return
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
		id:       uuid.NewString(),
		role:     authPeer.Role,
		deviceID: authPeer.DeviceID,
		format:   wireFmt,
		ws:       ws,
		sendCh:   make(chan []byte, 256),
		closedCh: make(chan struct{}),
	}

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

func (h *Hub) registerPeer(p *peerConn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		h.androidPeers[p.id] = p
	} else {
		h.iosPeers[p.id] = p
	}
}

func (h *Hub) unregisterPeer(p *peerConn) {
	h.mu.Lock()
	if p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		delete(h.androidPeers, p.id)
	} else {
		delete(h.iosPeers, p.id)
	}
	androidOnline := len(h.androidPeers) > 0
	h.mu.Unlock()

	p.close()
	h.log.Info("Peer disconnected", "role", p.role.String(), "device_id", p.deviceID)

	if p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID && !androidOnline {
		// Notify connected iOS peers that OnePlus 11 gateway went offline.
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "system.alert",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_SystemAlert{
				SystemAlert: &bridgev1.SystemAlert{
					AlertId:     uuid.NewString(),
					Severity:    "warning",
					Title:       "一加 11 网关离线",
					Body:        "Android 网关连接暂时中断，正在等待重连。",
					TimestampMs: time.Now().UnixMilli(),
				},
			},
		})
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
		if calls, err := h.cfg.Store.ListRecentCalls(ctx, sinceMs, 50); err == nil {
			snap.RecentCalls = calls
		}
	}

	var immediateHangup *bridgev1.CallHangup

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
		for _, c := range h.recentCanceled {
			immediateHangup = &bridgev1.CallHangup{
				CallId: c.callID,
				Reason: c.hangupReason,
				Detail: "caller cancelled before iOS WebSocket attached",
			}
			break
		}
	}
	h.mu.Unlock()

	h.sendToPeer(p, &bridgev1.Envelope{
		Type:       "sync.snapshot",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload:    &bridgev1.Envelope_SyncSnapshot{SyncSnapshot: snap},
	})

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

		inFmt := p.format
		if msgType == websocket.TextMessage {
			inFmt = pb.WireFormatJSON
			p.format = pb.WireFormatJSON
		} else if msgType == websocket.BinaryMessage {
			inFmt = pb.WireFormatProtobuf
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
	encoded, err := pb.EncodeEnvelope(cloned, p.format)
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

func (h *Hub) isAndroidOnline() bool {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.androidPeers) > 0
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
		h.handleCallReject(ctx, payload.CallReject)

	case *bridgev1.Envelope_CallDial:
		h.handleCallDial(ctx, sender, payload.CallDial)

	case *bridgev1.Envelope_CallDtmf:
		h.handleCallDTMF(sender, payload.CallDtmf)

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
		}

	case *bridgev1.Envelope_SmsOutbound:
		h.handleSMSOutbound(ctx, payload.SmsOutbound)

	case *bridgev1.Envelope_SmsSendResult:
		h.handleSMSSendResult(ctx, payload.SmsSendResult)

	case *bridgev1.Envelope_DeviceCommand:
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
			Type:       "device.command",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
			Payload:    &bridgev1.Envelope_DeviceCommand{DeviceCommand: payload.DeviceCommand},
		})

	case *bridgev1.Envelope_DeviceCommandResult:
		h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
			Type:       "device.command_result",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			Payload:    &bridgev1.Envelope_DeviceCommandResult{DeviceCommandResult: payload.DeviceCommandResult},
		})

	case *bridgev1.Envelope_SystemAlert:
		h.handleSystemAlert(ctx, payload.SystemAlert)
	}
}

func (h *Hub) handleSimStatusSync(ctx context.Context, st *bridgev1.SimStatusSync) {
	if st == nil {
		return
	}
	if h.cfg.Store != nil {
		_ = h.cfg.Store.SaveDeviceStatus(ctx, st)
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
		Type:       "sim.status_sync",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_SimStatusSync{SimStatusSync: st},
	})

	// Thermal safety check: push high-priority alert if OnePlus 11 battery >= 42.0°C (rate-limited to 10m).
	if st.Battery != nil && st.Battery.TemperatureC >= 42.0 {
		h.mu.Lock()
		shouldPush := time.Since(h.lastThermalPush) > 10*time.Minute
		if shouldPush {
			h.lastThermalPush = time.Now()
		}
		h.mu.Unlock()
		if shouldPush {
			alert := &bridgev1.SystemAlert{
				AlertId:     uuid.NewString(),
				Severity:    "critical",
				Title:       "一加 11 高温断电保护触发",
				Body:        fmt.Sprintf("当前电池温度 %.1f°C (>=42°C)，已自动切断充电回路。", st.Battery.TemperatureC),
				TimestampMs: time.Now().UnixMilli(),
			}
			h.handleSystemAlert(ctx, alert)
		}
	}
}

func (h *Hub) handleCallInboundRinging(ctx context.Context, androidPeer *peerConn, msg *bridgev1.CallInboundRinging) {
	if msg == nil || msg.CallId == "" {
		return
	}
	nowMs := time.Now().UnixMilli()

	var iosOfferSDP string
	if h.cfg.Media != nil {
		sess, err := h.cfg.Media.GetOrCreateSession(msg.CallId)
		if err != nil {
			h.log.Error("Failed allocating WebRTC BridgeSession", "call_id", msg.CallId, "err", err)
		} else {
			// Negotiate Android uplink in muted standby if SDP Offer was attached.
			if msg.SdpOffer != "" {
				if ans, err := sess.AcceptRemoteOffer(media.LegAndroid, msg.SdpOffer); err == nil {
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
					h.log.Warn("AcceptRemoteOffer(Android) failed", "call_id", msg.CallId, "err", err)
				}
			}
			// Pre-generate Server SDP Offer for iOS to accelerate PushKit wakeup handshake (<500ms).
			if offer, err := sess.CreateServerOffer(media.LegIOS, false); err == nil {
				iosOfferSDP = offer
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

	h.mu.Lock()
	h.calls[msg.CallId] = call
	iosConnected := len(h.iosPeers) > 0
	if iosConnected {
		call.state = bridgev1.CallState_CALL_STATE_IOS_RINGING
	}
	h.mu.Unlock()

	h.persistCall(ctx, call)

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

	// Dispatch PushKit VoIP wake push (single push per CallID enforced by Sender!).
	h.dispatchVoIPPush(ctx, push.VoIPCallPayload{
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
		delete(h.calls, callID)
		h.recentCanceled[callID] = c
		h.mu.Unlock()

		if h.cfg.Media != nil {
			h.cfg.Media.CloseSession(callID)
		}
		h.persistCall(context.Background(), c)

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
	}
}

func (h *Hub) handleCallAnswer(ctx context.Context, iosPeer *peerConn, msg *bridgev1.CallAnswer) {
	if msg == nil || msg.CallId == "" {
		return
	}
	var pendingIOSOffer string
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		if c.parkingCancel != nil {
			c.parkingCancel()
		}
		c.state = bridgev1.CallState_CALL_STATE_ACTIVE
		c.answeredAtMs = time.Now().UnixMilli()
		pendingIOSOffer = c.iosSDPOffer
	}
	h.mu.Unlock()

	if h.cfg.Media != nil {
		if sess, exists := h.cfg.Media.GetSession(msg.CallId); exists {
			if msg.SdpAnswer != "" {
				if err := sess.AcceptRemoteAnswer(media.LegIOS, msg.SdpAnswer); err != nil {
					h.log.Warn("AcceptRemoteAnswer(iOS) failed", "call_id", msg.CallId, "err", err)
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
				}
			}
		}
	}

	if ok {
		h.persistCall(ctx, c)
	}

	// Instruct OnePlus 11 to execute Call.answer(STATE_AUDIO_ONLY) and start digital CallAudioTap!
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
		Type:       "call.answer",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallAnswer{
			CallAnswer: &bridgev1.CallAnswer{CallId: msg.CallId},
		},
	})
}

func (h *Hub) handleCallReject(ctx context.Context, msg *bridgev1.CallReject) {
	if msg == nil || msg.CallId == "" {
		return
	}
	reason := msg.Reason
	if reason == bridgev1.HangupReason_HANGUP_REASON_UNSPECIFIED {
		reason = bridgev1.HangupReason_HANGUP_REASON_IOS_REJECTED
	}

	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		if c.parkingCancel != nil {
			c.parkingCancel()
		}
		c.state = bridgev1.CallState_CALL_STATE_ENDED
		c.hangupReason = reason
		c.endedAtMs = time.Now().UnixMilli()
		delete(h.calls, msg.CallId)
	}
	h.mu.Unlock()

	if h.cfg.Media != nil {
		h.cfg.Media.CloseSession(msg.CallId)
	}
	if ok {
		h.persistCall(ctx, c)
	}

	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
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

func (h *Hub) handleCallDial(ctx context.Context, iosPeer *peerConn, msg *bridgev1.CallDial) {
	if msg == nil || msg.CalleeNumber == "" {
		return
	}
	if msg.CallId == "" {
		msg.CallId = uuid.NewString()
	}
	if !h.isAndroidOnline() {
		h.sendToPeer(iosPeer, &bridgev1.Envelope{
			Type:       "call.hangup",
			SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
			Payload: &bridgev1.Envelope_CallHangup{
				CallHangup: &bridgev1.CallHangup{
					CallId: msg.CallId,
					Reason: bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER,
					Detail: "Android gateway is offline",
				},
			},
		})
		return
	}

	var androidOfferSDP string
	if h.cfg.Media != nil {
		sess, err := h.cfg.Media.GetOrCreateSession(msg.CallId)
		if err == nil {
			if msg.SdpOffer != "" {
				if ans, err := sess.AcceptRemoteOffer(media.LegIOS, msg.SdpOffer); err == nil {
					h.sendToPeer(iosPeer, &bridgev1.Envelope{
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
				}
			}
			if offer, err := sess.CreateServerOffer(media.LegAndroid, false); err == nil {
				androidOfferSDP = offer
			}
		}
	}

	call := &activeCall{
		callID:       msg.CallId,
		direction:    "outbound",
		subID:        msg.SubId,
		remoteNumber: msg.CalleeNumber,
		state:        bridgev1.CallState_CALL_STATE_DIALING,
		startedAtMs:  time.Now().UnixMilli(),
	}
	h.mu.Lock()
	h.calls[msg.CallId] = call
	h.mu.Unlock()
	h.persistCall(ctx, call)

	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
		Type:       "call.dial",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{
				CallId:       msg.CallId,
				SubId:        msg.SubId,
				CalleeNumber: msg.CalleeNumber,
				SdpOffer:     androidOfferSDP,
			},
		},
	})
}

func (h *Hub) handleCallDTMF(sender *peerConn, msg *bridgev1.CallDtmf) {
	if msg == nil {
		return
	}
	target := bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		target = bridgev1.DeviceRole_DEVICE_ROLE_IOS
	}
	h.broadcastToRole(target, &bridgev1.Envelope{
		Type:       "call.dtmf",
		SenderRole: sender.role,
		Payload:    &bridgev1.Envelope_CallDtmf{CallDtmf: msg},
	})
}

func (h *Hub) handleCallHangup(ctx context.Context, sender *peerConn, msg *bridgev1.CallHangup) {
	if msg == nil || msg.CallId == "" {
		return
	}
	reason := msg.Reason
	nowMs := time.Now().UnixMilli()

	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		if c.parkingCancel != nil {
			c.parkingCancel()
		}
		if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID &&
			(c.state == bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS || c.state == bridgev1.CallState_CALL_STATE_IOS_RINGING) {
			reason = bridgev1.HangupReason_HANGUP_REASON_REMOTE_CANCEL
			h.recentCanceled[msg.CallId] = c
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
		delete(h.calls, msg.CallId)
	}
	h.mu.Unlock()

	if h.cfg.Media != nil {
		h.cfg.Media.CloseSession(msg.CallId)
	}
	if ok {
		h.persistCall(ctx, c)
	}

	target := bridgev1.DeviceRole_DEVICE_ROLE_IOS
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_IOS {
		target = bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	}
	// Note: NEVER send a second PushKit push on hangup! Always signal over WebSocket.
	h.broadcastToRole(target, &bridgev1.Envelope{
		Type:       "call.hangup",
		SenderRole: sender.role,
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: msg.CallId,
				Reason: reason,
				Detail: msg.Detail,
			},
		},
	})
}

func (h *Hub) handleCallStateChanged(ctx context.Context, sender *peerConn, msg *bridgev1.CallStateChanged) {
	if msg == nil || msg.CallId == "" {
		return
	}
	h.mu.Lock()
	c, ok := h.calls[msg.CallId]
	if ok {
		c.state = msg.State
		if msg.State == bridgev1.CallState_CALL_STATE_ACTIVE && c.answeredAtMs == 0 {
			c.answeredAtMs = time.Now().UnixMilli()
		}
	}
	h.mu.Unlock()
	if ok {
		h.persistCall(ctx, c)
	}

	target := bridgev1.DeviceRole_DEVICE_ROLE_IOS
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_IOS {
		target = bridgev1.DeviceRole_DEVICE_ROLE_ANDROID
	}
	h.broadcastToRole(target, &bridgev1.Envelope{
		Type:       "call.state_changed",
		SenderRole: sender.role,
		Payload:    &bridgev1.Envelope_CallStateChanged{CallStateChanged: msg},
	})
}

func (h *Hub) handleRtcSDP(sender *peerConn, msg *bridgev1.RtcSdp) {
	if msg == nil || msg.CallId == "" || h.cfg.Media == nil {
		return
	}
	leg := media.LegIOS
	if sender.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
		leg = media.LegAndroid
	}

	sess, err := h.cfg.Media.GetOrCreateSession(msg.CallId)
	if err != nil {
		h.log.Error("GetOrCreateSession failed on rtc.sdp", "call_id", msg.CallId, "err", err)
		return
	}

	switch msg.SdpType {
	case bridgev1.SdpType_SDP_TYPE_OFFER:
		// Handles initial Offer as well as Phase 3 ICE Restart re-offers seamlessly!
		ans, err := sess.AcceptRemoteOffer(leg, msg.Sdp)
		if err != nil {
			h.log.Warn("AcceptRemoteOffer failed", "call_id", msg.CallId, "leg", leg.String(), "err", err)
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
		if err := sess.AcceptRemoteAnswer(leg, msg.Sdp); err != nil {
			h.log.Warn("AcceptRemoteAnswer failed", "call_id", msg.CallId, "leg", leg.String(), "err", err)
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
		h.log.Debug("AddRemoteICECandidate warning", "call_id", msg.CallId, "leg", leg.String(), "err", err)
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
		ins, can, err := h.cfg.Store.SaveInboundSMS(ctx, msg)
		if err != nil {
			h.log.Error("SaveInboundSMS failed", "err", err)
		} else {
			inserted = ins
			canonical = can
		}
	}

	// Acknowledge receipt to Android so its local retry queue can release the item.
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
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
		Type:       "sms.inbound",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_SmsInbound{SmsInbound: canonical},
	})

	// Always send encrypted Time-Sensitive APNs notification so locked iPhone wakes NotificationServiceExt!
	h.dispatchSMSAlertPush(ctx, canonical)
}

func (h *Hub) handleSMSOutbound(ctx context.Context, msg *bridgev1.SmsOutbound) {
	if msg == nil {
		return
	}
	if msg.MsgId == "" {
		msg.MsgId = uuid.NewString()
	}

	sentCount := h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, &bridgev1.Envelope{
		Type:       "sms.outbound",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_IOS,
		Payload:    &bridgev1.Envelope_SmsOutbound{SmsOutbound: msg},
	})

	if h.cfg.Store != nil {
		_ = h.cfg.Store.EnqueueOutboundSMS(ctx, msg, sentCount > 0)
	}
}

func (h *Hub) handleSMSSendResult(ctx context.Context, res *bridgev1.SmsSendResult) {
	if res == nil {
		return
	}
	if h.cfg.Store != nil {
		_ = h.cfg.Store.UpdateOutboundSMSResult(ctx, res)
	}
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
		Type:       "sms.send_result",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_SmsSendResult{SmsSendResult: res},
	})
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
	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
		Type:       "system.alert",
		SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
		Payload:    &bridgev1.Envelope_SystemAlert{SystemAlert: alert},
	})

	if h.cfg.Push == nil || h.cfg.Store == nil {
		return
	}
	regs, err := h.cfg.Store.ListPushRegistrations(ctx)
	if err != nil {
		return
	}
	for _, reg := range regs {
		if reg.AlertPushToken != "" {
			if err := h.cfg.Push.SendSystemAlert(ctx, reg.AlertPushToken, reg.BundleID, reg.Sandbox, alert); err != nil {
				h.log.Warn("SendSystemAlert push error", "device", reg.DeviceID, "err", err)
			}
		}
	}
}

func (h *Hub) dispatchVoIPPush(ctx context.Context, call push.VoIPCallPayload) {
	if h.cfg.Push == nil || h.cfg.Store == nil {
		return
	}
	regs, err := h.cfg.Store.ListPushRegistrations(ctx)
	if err != nil || len(regs) == 0 {
		// Even with no token registered yet, invoke dry-run on empty token? No, wait for registered device.
		return
	}
	// Dispatch to primary registered iOS device (single-push guarantee inside Push.Sender).
	primary := regs[0]
	if primary.VoIPPushToken != "" {
		if err := h.cfg.Push.SendVoIPIncomingCall(ctx, primary.VoIPPushToken, primary.BundleID, primary.Sandbox, call); err != nil {
			h.log.Warn("SendVoIPIncomingCall error", "call_id", call.CallID, "err", err)
		}
	}
}

func (h *Hub) dispatchSMSAlertPush(ctx context.Context, sms *bridgev1.SmsInbound) {
	if h.cfg.Push == nil || h.cfg.Store == nil {
		return
	}
	regs, err := h.cfg.Store.ListPushRegistrations(ctx)
	if err != nil {
		return
	}
	for _, reg := range regs {
		if reg.AlertPushToken != "" {
			if err := h.cfg.Push.SendEncryptedSMSAlert(ctx, reg.AlertPushToken, reg.BundleID, reg.Sandbox, sms); err != nil {
				h.log.Warn("SendEncryptedSMSAlert error", "msg_id", sms.MsgId, "err", err)
			}
		}
	}
}

func (h *Hub) persistCall(ctx context.Context, c *activeCall) {
	if h.cfg.Store == nil || c == nil {
		return
	}
	_ = h.cfg.Store.UpsertCallLog(ctx, &bridgev1.CallLogEntry{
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
	})
}
