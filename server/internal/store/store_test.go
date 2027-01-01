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

	// Straddle across 5000ms bucket boundary (4950ms vs 5050ms = 100ms apart) + +86 prefix normalization!
	boundaryMsg := &bridgev1.SmsInbound{
		MsgId:       "m-boundary-1",
		SubId:       2,
		Sender:      "+86 138-0013-8000",
		Body:        "【银行】动态码 654321",
		TimestampMs: 1700000004950,
	}
	insB1, _, err := st.SaveInboundSMS(ctx, boundaryMsg)
	if err != nil || !insB1 {
		t.Fatalf("expected boundaryMsg insert: %v", err)
	}
	boundaryDup := &bridgev1.SmsInbound{
		MsgId:       "m-boundary-2",
		SubId:       2,
		Sender:      "13800138000",
		Body:        "【银行】动态码 654321",
		TimestampMs: 1700000005050,
	}
	insB2, canB2, err := st.SaveInboundSMS(ctx, boundaryDup)
	if err != nil || insB2 || canB2.GetMsgId() != "m-boundary-1" {
		t.Fatalf("expected 5s boundary straddle + +86 sender duplicate to be suppressed, got ins=%v id=%s", insB2, canB2.GetMsgId())
	}

	unacked, err := st.ListUnackedOrRecentInboundSMS(ctx, 0, 50)
	if err != nil || len(unacked) != 2 {
		t.Fatalf("expected 2 unacked SMS, got %d (%v)", len(unacked), err)
	}

	if err := st.AckInboundSMS(ctx, "m-1"); err != nil {
		t.Fatal(err)
	}
	if err := st.AckInboundSMS(ctx, "m-boundary-1"); err != nil {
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

	// 4. Push token registration & selective invalid token cleanup
	if err := st.UpsertPushRegistration(ctx, PushRegistration{
		DeviceID:       "iphone-1",
		VoIPPushToken:  "voip-tok-123",
		AlertPushToken: "alert-tok-456",
		BundleID:       "com.cellbridge.ios",
		CallUIMode:     "live_communication_kit",
		Sandbox:        true,
	}); err != nil {
		t.Fatal(err)
	}
	targets, err := st.ListPushRegistrations(ctx)
	if err != nil || len(targets) != 1 || targets[0].VoIPPushToken != "voip-tok-123" || targets[0].AlertPushToken != "alert-tok-456" {
		t.Fatalf("unexpected push targets: %+v err=%v", targets, err)
	}
	if err := st.ClearInvalidPushToken(ctx, "voip-tok-123"); err != nil {
		t.Fatal(err)
	}
	targetsAfterVoIPClear, err := st.ListPushRegistrations(ctx)
	if err != nil || len(targetsAfterVoIPClear) != 1 || targetsAfterVoIPClear[0].VoIPPushToken != "" || targetsAfterVoIPClear[0].AlertPushToken != "alert-tok-456" {
		t.Fatalf("expected voip token cleared and alert token preserved, got %+v err=%v", targetsAfterVoIPClear, err)
	}
	if err := st.ClearInvalidPushToken(ctx, "alert-tok-456"); err != nil {
		t.Fatal(err)
	}
	targetsAfterBothClear, err := st.ListPushRegistrations(ctx)
	if err != nil || len(targetsAfterBothClear) != 1 || targetsAfterBothClear[0].AlertPushToken != "" {
		t.Fatalf("expected both tokens cleared on registration row, got %+v err=%v", targetsAfterBothClear, err)
	}

	// 5. Outbound SMS at-most-once dispatch idempotency & cached carrier status replay
	outMsg := &bridgev1.SmsOutbound{
		MsgId:     "out-100",
		SubId:     1,
		Recipient: "+8613800138000",
		Body:      "测试防重发",
	}
	st1, err := st.EnqueueOutboundSMS(ctx, outMsg)
	if err != nil || st1.AlreadySentToAndroid || st1.CurrentStatus != bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_QUEUED {
		t.Fatalf("expected initial EnqueueOutboundSMS AlreadySent=false QUEUED, got %+v err=%v", st1, err)
	}
	if err := st.MarkOutboundSMSSentToAndroid(ctx, "out-100"); err != nil {
		t.Fatal(err)
	}
	st2, err := st.EnqueueOutboundSMS(ctx, outMsg)
	if err != nil || !st2.AlreadySentToAndroid {
		t.Fatalf("expected duplicate EnqueueOutboundSMS to report AlreadySentToAndroid=true, got %+v err=%v", st2, err)
	}
	if err := st.UpdateOutboundSMSResult(ctx, &bridgev1.SmsSendResult{
		MsgId:  "out-100",
		Status: bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_SENT_TO_CARRIER,
	}); err != nil {
		t.Fatal(err)
	}
	st3, err := st.EnqueueOutboundSMS(ctx, outMsg)
	if err != nil || st3.CurrentStatus != bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_SENT_TO_CARRIER {
		t.Fatalf("expected cached CurrentStatus=SENT_TO_CARRIER on retry, got %+v err=%v", st3, err)
	}
}
