package signaling

import (
	"math"
	"regexp"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protoreflect"
)

// Deliberately exclude candidate addresses, arbitrary strings and device identifiers.
var qualityPath = regexp.MustCompile(`^(?:(?:host|relay|srflx|prflx|unknown)/)?(?:udp|tcp|unknown)(?:->(?:(?:host|relay|srflx|prflx|unknown)/)?(?:udp|tcp|unknown))?$`)

func validQuality(q *bridgev1.CallQuality) bool {
	if q == nil || q.CallId == "" || len(q.CallId) > 250 || len(q.ProtoReflect().GetUnknown()) > 0 ||
		(q.Transport != nil && !qualityPath.MatchString(*q.Transport)) {
		return false
	}
	if q.Phase != nil {
		switch q.GetPhase() {
		case "dialing", "ringing", "active", "held", "ended":
		default:
			return false
		}
	}
	if v := q.GetConcealmentPct(); math.IsNaN(v) || v < 0 || v > 100 {
		return false
	}
	// RTP lost counters can be negative after duplicates. Do not reinterpret them as zero.
	return q.GetPacketsReceived() >= 0 && q.GetPacketsSent() >= 0 &&
		q.GetRttMs() >= 0 && q.GetRemoteRttMs() >= 0 && q.GetJitterMs() >= 0 && q.GetBufferMs() >= 0 &&
		q.GetQueueMs() >= 0 && q.GetTxQueueMs() >= 0 && q.GetDropped() >= 0 && q.GetTxDropped() >= 0 &&
		q.GetRouteSwitches() >= 0 && q.GetRouteSwitchMaxMs() >= 0 &&
		q.GetTxWriteMaxMs() >= 0 && q.GetRxGapMs() >= 0 && q.GetRxFillFrames() >= 0 && q.GetTxSkipped() >= 0 &&
		q.GetWriteErrors() >= 0 && q.GetRxErrors() >= 0
}

func qualityEnvelope(q *bridgev1.CallQuality) *bridgev1.Envelope {
	return &bridgev1.Envelope{Type: "call.quality", SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload: &bridgev1.Envelope_CallQuality{CallQuality: q}}
}

// A relay's sent counter covers the local -> peer direction. Its received counter
// covers the reverse direction. Neither is a measurement of end-device packet loss.
func relayQuality(id string, s peerAudioSnapshot, android bool, phase *string) *bridgev1.CallQuality {
	src, tx, rx := "relay_ios", s.IOSToAndroid, s.AndroidToIOS
	if android {
		src, tx, rx = "relay_android", rx, tx
	}
	q := &bridgev1.CallQuality{
		CallId: id, Source: src, Phase: phase, Transport: proto.String("tcp"),
		PacketsSent: proto.Int32(int32(tx.Sent)), PacketsReceived: proto.Int32(int32(rx.Received)),
		Dropped: proto.Int32(int32(tx.Dropped)), WriteErrors: proto.Int32(int32(tx.WriteErrors)),
		RxErrors: proto.Int32(int32(rx.InjectErrors)),
	}
	if s.QUIC {
		// Existing iOS clients allow "udp" and "tcp"; expose QUIC details
		// on the server without changing the signed client wire contract.
		q.Transport = proto.String("udp")
	}
	// Gaps on this hop are measurable only after the first v1 frame.
	// They include sender queue drops and can shrink after reordering.
	if rx.Sequenced != 0 {
		q.PacketsLost = proto.Int32(int32(min(rx.Sequence.Lost, math.MaxInt32)))
	}
	if tx.Sent > 0 {
		q.QueueMs = proto.Int32(int32(tx.WindowQueueMs))
	}
	if s.RTTMs > 0 {
		q.RttMs = proto.Int32(int32(s.RTTMs))
	}
	return q
}

// Only called with validated Android or locally generated relay samples.
// Copy the present scalar fields now, including measured zeroes. Never
// queue the live protobuf, unknown fields, or the raw call identifier.
func (h *Hub) recordQuality(q *bridgev1.CallQuality) {
	if h.cfg.Diagnostics == nil {
		return
	}
	data := make(map[string]any, 24)
	q.ProtoReflect().Range(func(f protoreflect.FieldDescriptor, v protoreflect.Value) bool {
		if n := f.Number(); n >= 3 && n <= 27 {
			data[string(f.Name())] = v.Interface()
		}
		return true
	})
	h.cfg.Diagnostics.Record(q.CallId, q.Source+"_quality", data)
}

// Use the gateway's sampling cadence on both relays. No polling on idle nodes,
// offline replay or fan-out to other paired devices.
func (h *Hub) handleCallQuality(sender *peerConn, q *bridgev1.CallQuality) {
	if sender.role != bridgev1.DeviceRole_DEVICE_ROLE_ANDROID || !validQuality(q) || q.Source != "android" {
		return
	}
	h.mu.Lock()
	c := h.calls[q.CallId]
	if c == nil || c.remoteAndroidLeg || c.androidDeviceID == "" || c.androidDeviceID != sender.deviceID ||
		h.androidPeers[sender.id] != sender || time.Since(c.lastQualityAt) < 750*time.Millisecond {
		h.mu.Unlock()
		return
	}
	c.lastQualityAt = time.Now()
	remote, target := c.remoteIOSLeg, c.iosDeviceID
	peer := h.clusterPeer
	var snapshot peerAudioSnapshot
	if remote && peer != nil {
		snapshot = h.peerAudioSnapshotLocked(c)
	}
	h.mu.Unlock()

	h.recordQuality(q)
	if !remote {
		h.deliverQuality(target, q)
		return
	}
	if peer != nil {
		relay := relayQuality(q.CallId, snapshot, true, q.Phase)
		h.recordQuality(relay)
		if len(peer.ctrlCh) < cap(peer.ctrlCh)/2 {
			h.sendPeerEnvelope(peer, qualityEnvelope(q), false)
			h.sendPeerEnvelope(peer, qualityEnvelope(relay), false)
		}
	}
}

// Called only for the mTLS peer, never for direct client frames.
func (h *Hub) handlePeerQuality(q *bridgev1.CallQuality) {
	if !validQuality(q) || (q.Source != "android" && q.Source != "relay_android") {
		return
	}
	h.mu.RLock()
	c := h.calls[q.CallId]
	if c == nil || !c.remoteAndroidLeg || c.remoteIOSLeg || c.iosDeviceID == "" {
		h.mu.RUnlock()
		return
	}
	target := c.iosDeviceID
	var snapshot peerAudioSnapshot
	if q.Source == "android" {
		snapshot = h.peerAudioSnapshotLocked(c)
	}
	h.mu.RUnlock()
	h.deliverQuality(target, q)
	if q.Source == "android" {
		relay := relayQuality(q.CallId, snapshot, false, q.Phase)
		h.recordQuality(relay)
		h.deliverQuality(target, relay)
	}
}

func (h *Hub) deliverQuality(owner string, q *bridgev1.CallQuality) {
	if owner == "" {
		return
	}
	h.mu.RLock()
	var target *peerConn
	for _, p := range h.iosPeers {
		if p.deviceID == owner {
			target = p
			break
		}
	}
	h.mu.RUnlock()
	if target != nil && len(target.sendCh) < cap(target.sendCh)/2 {
		h.sendToPeer(target, qualityEnvelope(q))
	}
}
