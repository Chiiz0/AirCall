package store

import (
	"context"
	"path/filepath"
	"testing"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

func TestStoreWALIdempotencyCallLogsAndSnapshots(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "wal_store.sqlite"))
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	defer st.Close()

	// 1. Inbound SMS 5s window deduplication + ACK lifecycle
	msg1 := &bridgev1.SmsInbound{
		MsgId:       "m-1",
		SubId:       1,
		SlotIndex:   0,
		SimLabel:    "SIM1 中国移动",
		Sender:      "10086",
		Body:        "验证码 778899",
		TimestampMs: 1700000001000,
	}
	inserted, _, err := st.SaveInboundSMS(ctx, msg1)
	if err != nil || !inserted {
		t.Fatalf("expected first SaveInboundSMS to insert: inserted=%v err=%v", inserted, err)
	}

	dup := &bridgev1.SmsInbound{
		MsgId:       "m-2",
		SubId:       1,
		Sender:      "10086",
		Body:        "验证码 778899",
		TimestampMs: 1700000001500, // same 5s bucket
	}
	insertedDup, canonical, err := st.SaveInboundSMS(ctx, dup)
	if err != nil || insertedDup || canonical.MsgId != "m-1" {
		t.Fatalf("expected duplicate to be suppressed and return canonical m-1, got inserted=%v id=%s", insertedDup, canonical.GetMsgId())
	}

	unacked, err := st.ListUnackedOrRecentInboundSMS(ctx, 0, 50)
	if err != nil || len(unacked) != 1 {
		t.Fatalf("expected 1 unacked SMS, got %d (%v)", len(unacked), err)
	}

	if err := st.AckInboundSMS(ctx, "m-1"); err != nil {
		t.Fatal(err)
	}
	afterAck, err := st.ListUnackedOrRecentInboundSMS(ctx, 0, 50)
	if err != nil || len(afterAck) != 0 {
		t.Fatalf("expected 0 unacked SMS after AckInboundSMS, got %d", len(afterAck))
	}

	// 2. Call log upsert & query
	if err := st.UpsertCallLog(ctx, &bridgev1.CallLogEntry{
		CallId:       "c-100",
		Direction:    "inbound",
		SubId:        2,
		SimLabel:     "SIM2 联通",
		RemoteNumber: "+8613800138000",
		FinalState:   bridgev1.CallState_CALL_STATE_PARKING_FOR_IOS,
		StartedAtMs:  1700000010000,
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertCallLog(ctx, &bridgev1.CallLogEntry{
		CallId:       "c-100",
		Direction:    "inbound",
		SubId:        2,
		SimLabel:     "SIM2 联通",
		RemoteNumber: "+8613800138000",
		FinalState:   bridgev1.CallState_CALL_STATE_ENDED,
		HangupReason: bridgev1.HangupReason_HANGUP_REASON_NORMAL_CLEARING,
		StartedAtMs:  1700000010000,
		AnsweredAtMs: 1700000012000,
		EndedAtMs:    1700000042000,
	}); err != nil {
		t.Fatal(err)
	}

	calls, err := st.ListRecentCalls(ctx, 0, 10)
	if err != nil || len(calls) != 1 || calls[0].AnsweredAtMs != 1700000012000 {
		t.Fatalf("unexpected call logs: %+v err=%v", calls, err)
	}

	// 3. Device telemetry snapshot persistence
	if err := st.SaveDeviceStatus(ctx, &bridgev1.SimStatusSync{
		DeviceModel: "PHB110",
		Battery: &bridgev1.BatteryTelemetry{
			LevelPercent: 50,
			TemperatureC: 32.5,
		},
	}); err != nil {
		t.Fatal(err)
	}
	loaded, err := st.LoadLatestDeviceStatus(ctx)
	if err != nil || loaded == nil || loaded.DeviceModel != "PHB110" || loaded.Battery.LevelPercent != 50 {
		t.Fatalf("unexpected device snapshot: %+v err=%v", loaded, err)
	}
}
