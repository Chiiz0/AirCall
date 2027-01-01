package signaling

import (
	"math"
	"testing"

	"github.com/cellbridge/server/internal/pb"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"google.golang.org/protobuf/proto"
)

func TestCallQualityIsPrivateAndBestEffort(t *testing.T) {
	h := NewHub(HubConfig{})
	// Unregistered connections are represented by channels here, not real sockets.
	defer h.turnRefreshCancel()
	android := &peerConn{id: "a", deviceID: "gateway", role: bridgev1.DeviceRole_DEVICE_ROLE_ANDROID}
	phone := &peerConn{id: "i", deviceID: "owner", role: bridgev1.DeviceRole_DEVICE_ROLE_IOS, sendCh: make(chan []byte, 4)}
	other := &peerConn{id: "o", deviceID: "other", role: bridgev1.DeviceRole_DEVICE_ROLE_IOS, sendCh: make(chan []byte, 4)}
	h.androidPeers[android.id] = android
	h.iosPeers[phone.id], h.iosPeers[other.id] = phone, other
	call := &activeCall{callID: "test", iosDeviceID: phone.deviceID, androidDeviceID: android.deviceID}
	h.calls[call.callID] = call
	rejected := []*bridgev1.CallQuality{
		{CallId: "test", Source: "android", Phase: proto.String("extra sensitive text")},
		{CallId: "test", Source: "android", RxGapMs: proto.Int32(-1)},
		{CallId: "test", Source: "android", TxSkipped: proto.Int32(-1)},
		{CallId: "stale", Source: "android"},
		{CallId: "test", Source: "relay_android"},
		{CallId: "test", Source: "android", Transport: proto.String("host/udp->192.0.2.1")},
		{CallId: "test", Source: "android", ConcealmentPct: proto.Float64(math.NaN())},
		{CallId: "test", Source: "android", Dropped: proto.Int32(-1)},
	}
	for _, q := range rejected {
		h.handleCallQuality(android, q)
	}
	q := &bridgev1.CallQuality{CallId: "test", Source: "android", Transport: proto.String("host/udp->srflx/udp"), RttMs: proto.Int32(47)}
	h.handleCallQuality(phone, q)
	h.handleCallQuality(&peerConn{id: "a", deviceID: android.deviceID, role: android.role}, q)
	h.handlePeerQuality(q)
	if len(phone.sendCh) != 0 {
		t.Fatal("accepted invalid report")
	}
	h.handleCallQuality(android, q)
	h.handleCallQuality(android, q)
	if len(phone.sendCh) != 1 || len(other.sendCh) != 0 {
		t.Fatal("report replay or delivery to wrong phone")
	}
	frame, err := pb.DecodeEnvelope(<-phone.sendCh, pb.WireFormatProtobuf)
	if err != nil || !proto.Equal(frame.GetCallQuality(), q) {
		t.Fatalf("unexpected frame %v, %v", frame, err)
	}
	for len(phone.sendCh) < cap(phone.sendCh) {
		phone.sendCh <- []byte("control")
	}
	if h.sendToPeer(phone, qualityEnvelope(q)) {
		t.Fatal("delivered quality on full connection")
	}
}

func TestRelayQualityDirections(t *testing.T) {
	s := peerAudioSnapshot{AndroidToIOS: peerAudioDirectionSnapshot{Sent: 92, Dropped: 3, WindowQueueMs: 4},
		IOSToAndroid: peerAudioDirectionSnapshot{Received: 101, InjectErrors: 2}}
	q := relayQuality("test", s, true, nil)
	if q.GetPacketsSent() != 92 || q.GetPacketsReceived() != 101 || q.GetQueueMs() != 4 || q.GetRxErrors() != 2 || q.GetDropped() != 3 || q.RttMs != nil || q.PacketsLost != nil {
		t.Fatalf("mixed send and receive counters: %v", q)
	}
}
