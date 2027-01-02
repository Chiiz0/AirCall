package signaling

import (
	"bytes"
	"context"
	"strings"
	"testing"
	"time"

	"github.com/cellbridge/server/internal/diagnostics"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

func TestInboundDiagnosticsAfterExpiredHangup(t *testing.T) {
	dir := t.TempDir()
	r, err := diagnostics.Open(dir, "cn", 7, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	h, _, android := newDialTestHub(t, false)
	h.cfg.Diagnostics = r
	const callID = "inbound-private-id"
	h.earlyHangupTombstones[callID] = time.Now().UnixMilli() - hangupRetentionMs - 100
	ctx := context.Background()
	h.handleCallInboundRinging(ctx, android, &bridgev1.CallInboundRinging{CallId: callID, CallerNumber: "5550145", CallerName: "SecretName", SimLabel: "PrivateCarrier"})
	h.handleCallHangup(ctx, android, &bridgev1.CallHangup{CallId: callID, Reason: bridgev1.HangupReason_HANGUP_REASON_REMOTE_CANCEL, Detail: "SensitivePayload"})
	r.Close()
	var out bytes.Buffer
	if err := diagnostics.Export(&out, dir, diagnostics.Trace(callID)); err != nil {
		t.Fatal(err)
	}
	for _, tag := range []string{"inbound_start", "voip_route", "voip_push", "disabled", "CALL_STATE_ENDED"} {
		if !strings.Contains(out.String(), tag) {
			t.Errorf("missing %s", tag)
		}
	}
	for _, v := range []string{callID, "5550145", "SecretName", "PrivateCarrier", "SensitivePayload"} {
		if strings.Contains(out.String(), v) {
			t.Error("private call data in timeline")
		}
	}
}
