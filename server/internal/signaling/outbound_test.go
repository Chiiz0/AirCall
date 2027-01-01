package signaling

import (
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cellbridge/server/internal/media"
	"github.com/cellbridge/server/internal/pb"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

// Capture exactly what the hub queues for each leg, without timeouts or
// relying on a real phone to detect an unintended cellular dial.
func newDialTestHub(t *testing.T, withMedia bool) (*Hub, *peerConn, *peerConn) {
	t.Helper()
	var cfg HubConfig
	if withMedia {
		mgr, err := media.NewBridgeManager(media.BridgeManagerConfig{UDPListenAddr: "127.0.0.1:0"})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(mgr.CloseAll)
		cfg.Media = mgr
	}
	h := NewHub(cfg)
	ios := &peerConn{role: bridgev1.DeviceRole_DEVICE_ROLE_IOS, deviceID: "ios", sendCh: make(chan []byte, 64)}
	android := &peerConn{role: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID, deviceID: "android", sendCh: make(chan []byte, 64)}
	h.iosPeers[ios.deviceID] = ios
	h.androidPeers[android.deviceID] = android
	t.Cleanup(func() {
		// These in-memory queues have no underlying WebSocket to close.
		h.mu.Lock()
		h.iosPeers, h.androidPeers, h.clusterPeer = nil, nil, nil
		h.mu.Unlock()
		h.Close()
	})
	return h, ios, android
}

func dialTestOffer(t *testing.T) string {
	t.Helper()
	pc, _ := createTestOpusPeer(t)
	t.Cleanup(func() { _ = pc.Close() })
	offer, err := pc.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	return offer.SDP
}

func queuedDialEnvelope(t *testing.T, q <-chan []byte, peer bool) *bridgev1.Envelope {
	t.Helper()
	select {
	case raw := <-q:
		if peer {
			var frame peerWireFrame
			if err := json.Unmarshal(raw, &frame); err != nil {
				t.Fatal(err)
			}
			raw = frame.EnvelopeProto
		}
		env, err := pb.DecodeEnvelope(raw, pb.WireFormatProtobuf)
		if err != nil {
			t.Fatal(err)
		}
		return env
	default:
		t.Fatal("expected a queued signaling message")
		return nil
	}
}

func TestOutboundDialRejectsUnusableMedia(t *testing.T) {
	offer := dialTestOffer(t)
	for name, sdp := range map[string]string{
		"missing":   "",
		"malformed": "v=0\r\n",
		"rejected":  strings.Replace(offer, "m=audio 9 ", "m=audio 0 ", 1),
		"one-way":   strings.Replace(offer, "a=sendrecv", "a=sendonly", 1),
		"no-opus":   strings.Replace(offer, "opus/48000/2", "PCMA/8000", 1),
	} {
		t.Run(name, func(t *testing.T) {
			h, ios, android := newDialTestHub(t, true)
			msg := &bridgev1.CallDial{CallId: "bad-media", CalleeNumber: "10086", SdpOffer: sdp}
			h.handleCallDial(t.Context(), ios, msg)
			hangup := queuedDialEnvelope(t, ios.sendCh, false).GetCallHangup()
			if hangup.GetCallId() != msg.CallId || hangup.GetReason() != bridgev1.HangupReason_HANGUP_REASON_MEDIA_FAILURE {
				t.Fatal("expected MEDIA_FAILURE on the originating iPhone")
			}
			if _, live := h.cfg.Media.GetSession(msg.CallId); live || len(h.calls) != 0 || len(android.sendCh) != 0 {
				t.Fatal("failed negotiation retained a session or reached Android")
			}
		})
	}
}

func TestOutboundDialSDPDirectionInheritance(t *testing.T) {
	offer := dialTestOffer(t)
	noDirection := strings.Replace(offer, "a=sendrecv\r\n", "", 1)
	if !hasDuplexAudio(noDirection) {
		t.Fatal("SDP without a direction must default to sendrecv")
	}
	for _, direction := range []string{"sendonly", "recvonly", "inactive"} {
		t.Run(direction, func(t *testing.T) {
			addSessionDirection := func(sdp string) string {
				return strings.Replace(sdp, "m=audio ", "a="+direction+"\r\nm=audio ", 1)
			}
			if hasDuplexAudio(addSessionDirection(noDirection)) {
				t.Error("audio did not inherit the session direction")
			}
			if !hasDuplexAudio(addSessionDirection(offer)) {
				t.Error("explicit media sendrecv did not override the session direction")
			}
		})
	}
}

func TestOutboundDialEarlyRejectionSuppressesRetry(t *testing.T) {
	for _, route := range []string{"local", "peer"} {
		for _, state := range []string{"offline", "busy"} {
			t.Run(route+"/"+state, func(t *testing.T) {
				h, ios, android := newDialTestHub(t, false)
				reply := ios.sendCh
				if route == "peer" {
					reply = make(chan []byte, 4)
					h.clusterPeer = &clusterPeerConn{ctrlCh: reply}
				}
				dial := func(id string) {
					msg := &bridgev1.CallDial{CallId: id, CalleeNumber: "10086"}
					if route == "peer" {
						h.handlePeerCallDial(t.Context(), msg)
					} else {
						h.handleCallDial(t.Context(), ios, msg)
					}
				}
				want := bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER
				if state == "offline" {
					delete(h.androidPeers, android.deviceID)
				} else {
					h.calls["other"] = &activeCall{callID: "other", state: bridgev1.CallState_CALL_STATE_ACTIVE}
					want = bridgev1.HangupReason_HANGUP_REASON_USER_BUSY
				}
				dial("rejected")
				end := queuedDialEnvelope(t, reply, route == "peer").GetCallHangup()
				if end.GetCallId() != "rejected" || end.GetReason() != want {
					t.Fatal("unexpected early rejection")
				}
				h.androidPeers[android.deviceID] = android
				delete(h.calls, "other")
				dial("rejected")
				if len(h.calls) != 0 || len(android.sendCh) != 0 {
					t.Fatal("rejected dial was replayed after the line became available")
				}
				dial("new")
				if queuedDialEnvelope(t, android.sendCh, false).GetCallDial().GetCallId() != "new" {
					t.Fatal("a fresh call must still be allowed")
				}
			})
		}
	}
}

func TestOutboundDialDisconnectedIOSDoesNotReachAndroid(t *testing.T) {
	h, ios, android := newDialTestHub(t, true)
	ios.closedCh = make(chan struct{})
	close(ios.closedCh)
	msg := &bridgev1.CallDial{CallId: "ios-disconnected", CalleeNumber: "10086", SdpOffer: dialTestOffer(t)}
	h.handleCallDial(t.Context(), ios, msg)
	if _, live := h.cfg.Media.GetSession(msg.CallId); live || len(h.calls) != 0 || len(android.sendCh) != 0 {
		t.Fatal("disconnected iPhone left a live call or queued a cellular dial")
	}
}

func TestOutboundDialTimeoutSuppressesRetry(t *testing.T) {
	h, ios, android := newDialTestHub(t, false)
	h.cfg.DialingTimeout = 20 * time.Millisecond
	msg := &bridgev1.CallDial{CallId: "dial-timeout", CalleeNumber: "10086"}
	h.handleCallDial(t.Context(), ios, msg)
	if queuedDialEnvelope(t, android.sendCh, false).GetCallDial().GetCallId() != msg.CallId {
		t.Fatal("missing initial dial")
	}
	waitFor(t, "dial timeout", func() bool { return len(android.sendCh) > 0 })
	if queuedDialEnvelope(t, android.sendCh, false).GetCallHangup().GetReason() != bridgev1.HangupReason_HANGUP_REASON_PARKING_TIMEOUT {
		t.Fatal("missing timeout hangup")
	}
	h.handleCallDial(t.Context(), ios, msg)
	if h.RuntimeStatus()["active_calls"] != 0 || len(android.sendCh) != 0 {
		t.Fatal("late retry redialed after timeout")
	}
}

func TestOutboundDialPeerMediaFailureClearsBothNodes(t *testing.T) {
	origin, ios, _ := newDialTestHub(t, true)
	gateway, _, android := newDialTestHub(t, true)
	origin.androidPeers = nil
	origin.clusterPeer = &clusterPeerConn{ctrlCh: make(chan []byte, 4), remoteAndroidAlive: true}
	gateway.clusterPeer = &clusterPeerConn{ctrlCh: make(chan []byte, 4)}
	msg := &bridgev1.CallDial{CallId: "cross-node", CalleeNumber: "10086", SdpOffer: dialTestOffer(t)}
	origin.handleCallDial(t.Context(), ios, msg)
	dial := queuedDialEnvelope(t, origin.clusterPeer.ctrlCh, true)
	if dial.GetCallDial().GetCallId() != msg.CallId || dial.GetCallDial().GetSdpOffer() != "" {
		t.Fatal("expected peer dial without the iOS SDP")
	}
	// Force CreateServerOffer to fail after the originating leg negotiated.
	session, err := gateway.cfg.Media.GetOrCreateSession(msg.CallId)
	if err != nil {
		t.Fatal(err)
	}
	session.Close()
	gateway.handlePeerForwardedEnvelope(t.Context(), dial, false)
	hangup := queuedDialEnvelope(t, gateway.clusterPeer.ctrlCh, true)
	origin.handlePeerForwardedEnvelope(t.Context(), hangup, false)
	if len(android.sendCh) != 0 {
		t.Fatal("gateway dialed despite failing to generate the Android offer")
	}
	for _, hub := range []*Hub{origin, gateway} {
		if _, live := hub.cfg.Media.GetSession(msg.CallId); live || len(hub.calls) != 0 {
			t.Fatal("peer negotiation failure left a busy line or media session")
		}
	}
	for len(ios.sendCh) > 0 {
		end := queuedDialEnvelope(t, ios.sendCh, false).GetCallHangup()
		if end.GetCallId() == msg.CallId && end.GetReason() == bridgev1.HangupReason_HANGUP_REASON_MEDIA_FAILURE {
			return
		}
	}
	t.Fatal("peer failure did not reach the originating iPhone")
}

func TestOutboundDialRetryDoesNotRedialOrResetActiveCall(t *testing.T) {
	for _, route := range []string{"local", "peer"} {
		t.Run(route, func(t *testing.T) {
			h, ios, android := newDialTestHub(t, false)
			ctx := t.Context()
			msg := &bridgev1.CallDial{CallId: "dial-once", CalleeNumber: "10086"}
			dial := func() {
				if route == "peer" {
					h.handlePeerCallDial(ctx, msg)
				} else {
					h.handleCallDial(ctx, ios, msg)
				}
			}
			var wg sync.WaitGroup
			for range 8 {
				wg.Go(dial)
			}
			wg.Wait()
			if queuedDialEnvelope(t, android.sendCh, false).GetCallDial().GetCallId() != msg.CallId || len(android.sendCh) != 0 {
				t.Fatal("concurrent retries must queue exactly one cellular dial")
			}
			h.handleCallStateChanged(ctx, android, &bridgev1.CallStateChanged{
				CallId: msg.CallId, State: bridgev1.CallState_CALL_STATE_ACTIVE,
			})
			active := h.calls[msg.CallId]
			dial()
			if h.calls[msg.CallId] != active || active.state != bridgev1.CallState_CALL_STATE_ACTIVE ||
				active.maxDurationCancel == nil || active.parkingCancel != nil || len(android.sendCh) != 0 {
				t.Fatal("retry replaced the active call, reset timers, or dialed again")
			}
			end := &bridgev1.CallHangup{CallId: msg.CallId, Reason: bridgev1.HangupReason_HANGUP_REASON_IOS_HANGUP}
			if route == "peer" {
				h.handlePeerCallHangup(ctx, end, ios.role)
			} else {
				h.handleCallHangup(ctx, ios, end)
			}
			if queuedDialEnvelope(t, android.sendCh, false).GetCallHangup().GetCallId() != msg.CallId {
				t.Fatal("missing hangup on Android")
			}
			dial()
			if len(h.calls) != 0 || len(android.sendCh) != 0 {
				t.Fatal("late retry resurrected a terminated call")
			}
		})
	}
}
