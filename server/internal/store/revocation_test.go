package store

import (
	"context"
	"path/filepath"
	"testing"
)

// A peer node that has not yet heard of a revocation still replicates the device's push tokens.
func TestClusterSnapshotDoesNotRestorePushTokensOfRevokedDevice(t *testing.T) {
	ctx := context.Background()
	s, err := Open(filepath.Join(t.TempDir(), "s.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	reg := func(id string) PushRegistration {
		return PushRegistration{DeviceID: id, VoIPPushToken: "voip-" + id, AlertPushToken: "alert-" + id, UpdatedAtMs: 1}
	}
	for _, id := range []string{"lost", "kept"} {
		if err := s.RegisterEnrolledDevice(ctx, id, "ios", "ed25519-jwt", "fp-"+id, ""); err != nil {
			t.Fatal(err)
		}
	}
	if ok, err := s.RevokeDevice(ctx, "lost"); err != nil || !ok {
		t.Fatalf("RevokeDevice ok=%v err=%v", ok, err)
	}
	if _, err := s.ApplyClusterSyncSnapshot(ctx, &ClusterSyncSnapshot{
		PushRegistrations: []PushRegistration{reg("lost"), reg("kept")},
	}); err != nil {
		t.Fatal(err)
	}
	regs, err := s.ListPushRegistrations(ctx)
	if err != nil || len(regs) != 1 || regs[0].DeviceID != "kept" {
		t.Fatalf("expected only the active device's push tokens, got %+v (err=%v)", regs, err)
	}
}
