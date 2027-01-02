package signaling

import (
	"database/sql"
	"encoding/json"
	"path/filepath"
	"testing"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/store"
)

func TestInboundSMSRequiresPersistenceBeforeAckAndPush(t *testing.T) {
	ctx := t.Context()
	path := filepath.Join(t.TempDir(), "sms.sqlite")
	st, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	h, ios, android := newDialTestHub(t, false)
	h.cfg.Store = st
	peer := &clusterPeerConn{ctrlCh: make(chan []byte, 4), remotePushEnabled: true}
	h.clusterPeer = peer
	sms := &bridgev1.SmsInbound{MsgId: "gateway-id", Sender: "10086", Body: "test", TimestampMs: 1700000000000}

	// Simulate both a failed write and an ignored insert without a canonical
	// row. Neither may retire the gateway retry or trigger a delegated push.
	for _, failure := range []string{"RAISE(ABORT, 'write failed')", "RAISE(IGNORE)"} {
		if _, err := db.ExecContext(ctx, "CREATE TRIGGER reject_sms BEFORE INSERT ON sms_messages BEGIN SELECT "+failure+"; END"); err != nil {
			t.Fatal(err)
		}
		h.handleSMSInbound(ctx, android, 1, sms)
		if len(android.sendCh) != 0 || len(ios.sendCh) != 0 || len(peer.ctrlCh) != 0 {
			t.Fatalf("%s: failed write was acknowledged, delivered, or delegated", failure)
		}
		if _, err := db.ExecContext(ctx, "DROP TRIGGER reject_sms"); err != nil {
			t.Fatal(err)
		}
	}

	// Replay after recovery, then replay a lost ACK and a second observation
	// of the same SMS. Every accepted ID gets its own ACK, with one delivery.
	for i, id := range []string{"gateway-id", "gateway-id", "observer-id"} {
		sms.MsgId = id
		seq := uint64(i + 2)
		h.handleSMSInbound(ctx, android, seq, sms)
		ack := queuedDialEnvelope(t, android.sendCh, false)
		if ack.Type != "sms.ack" || ack.Ack != seq || ack.GetSmsAck().GetMsgId() != id ||
			ack.SenderRole != bridgev1.DeviceRole_DEVICE_ROLE_SERVER {
			t.Fatalf("invalid ack for sequence %d", seq)
		}
	}
	if len(android.sendCh) != 0 || len(ios.sendCh) != 1 || len(peer.ctrlCh) != 1 {
		t.Fatal("expected exactly one delivery and one push delegation")
	}
	var frame peerWireFrame
	if err := json.Unmarshal(<-peer.ctrlCh, &frame); err != nil || !frame.PushDelegated {
		t.Fatalf("missing delegated push: %v", err)
	}
	if got, err := st.ListUnackedOrRecentInboundSMS(ctx, 0, 10); err != nil || len(got) != 1 || got[0].MsgId != "gateway-id" {
		t.Fatalf("expected one durable SMS available for iOS catch-up: %v", err)
	}
}

func TestInboundSMSCannotAckAnOutboundRecord(t *testing.T) {
	st, err := store.Open(":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if _, err := st.EnqueueOutboundSMS(t.Context(), &bridgev1.SmsOutbound{MsgId: "shared-id"}); err != nil {
		t.Fatal(err)
	}
	h, ios, android := newDialTestHub(t, false)
	h.cfg.Store = st
	h.handleSMSInbound(t.Context(), android, 1, &bridgev1.SmsInbound{MsgId: "shared-id", Body: "incoming"})
	if len(android.sendCh) != 0 || len(ios.sendCh) != 0 {
		t.Fatal("outbound ID collision passed as a saved inbound SMS")
	}
}

func TestInboundSMSWithoutStoreRetainsLiveDelivery(t *testing.T) {
	h, ios, android := newDialTestHub(t, false)
	sms := &bridgev1.SmsInbound{MsgId: "live-only", Sender: "10086", Body: "test"}
	h.handleSMSInbound(t.Context(), android, 1, sms)
	if queuedDialEnvelope(t, android.sendCh, false).GetSmsAck().GetMsgId() != sms.MsgId ||
		queuedDialEnvelope(t, ios.sendCh, false).GetSmsInbound().GetMsgId() != sms.MsgId {
		t.Fatal("live-only hub must acknowledge and relay the original SMS")
	}
}
