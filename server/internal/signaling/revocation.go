package signaling

import (
	"context"
	"strings"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

// runRevocationWatch applies revocations written to SQLite by the separate `devices revoke` process to live
// sessions, and replicates new ones to the cluster peer so the device cannot simply move to the other node.
func (h *Hub) runRevocationWatch(ctx context.Context) {
	ticker := time.NewTicker(h.cfg.RevocationInterval)
	defer ticker.Stop()
	lastCreds, lastDevices, _ := h.cfg.Store.RevocationCounts(ctx)
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			h.EnforceRevocations(ctx)
			creds, devices, err := h.cfg.Store.RevocationCounts(ctx)
			if err != nil {
				continue
			}
			// Only on growth: peers merge revocations additively, so syncing an unrevoke would echo it back as revoked.
			if creds > lastCreds || devices > lastDevices {
				h.TriggerClusterStateSync(ctx)
			}
			lastCreds, lastDevices = creds, devices
		}
	}
}

// EnforceRevocations disconnects every live session whose device or credential has been revoked.
func (h *Hub) EnforceRevocations(ctx context.Context) int {
	if h.cfg.Store == nil || h.closed.Load() {
		return 0
	}
	var revoked []*peerConn
	for _, p := range h.livePeers() {
		hit, err := h.cfg.Store.IsDeviceOrCredentialRevoked(ctx, p.deviceID, p.verifiedSubject, p.credentialFP)
		if err != nil {
			if ctx.Err() == nil {
				h.log.Warn("Revocation check failed for live session", "device_id", p.deviceID, "err", err)
			}
			continue
		}
		if hit {
			revoked = append(revoked, p)
		}
	}
	if len(revoked) == 0 {
		return 0
	}
	h.evictPeers(ctx, revoked)
	if err := h.cfg.Store.PurgeRevokedPushRegistrations(ctx); err != nil {
		h.log.Warn("Purging push tokens of revoked devices failed", "err", err)
	}
	return len(revoked)
}

// EvictDevice forcibly disconnects all live WebSocket sessions matching deviceID and ends the calls they carry.
func (h *Hub) EvictDevice(deviceID string) int {
	target := strings.TrimSpace(deviceID)
	if target == "" {
		return 0
	}
	var matched []*peerConn
	for _, p := range h.livePeers() {
		if strings.EqualFold(p.deviceID, target) || strings.EqualFold(p.verifiedSubject, target) {
			matched = append(matched, p)
		}
	}
	h.evictPeers(context.Background(), matched)
	return len(matched)
}

func (h *Hub) livePeers() []*peerConn {
	h.mu.RLock()
	defer h.mu.RUnlock()
	peers := make([]*peerConn, 0, len(h.androidPeers)+len(h.iosPeers))
	for _, p := range h.androidPeers {
		peers = append(peers, p)
	}
	for _, p := range h.iosPeers {
		peers = append(peers, p)
	}
	return peers
}

// evictPeers closes each session and hangs up its calls. Closing the WebSocket alone is not enough: call audio
// runs over a separate WebRTC connection that would otherwise keep streaming to the evicted device.
func (h *Hub) evictPeers(ctx context.Context, peers []*peerConn) {
	for _, p := range peers {
		h.log.Warn("Evicting live session of revoked device", "role", p.role.String(), "device_id", p.deviceID)
		reason := bridgev1.HangupReason_HANGUP_REASON_IOS_HANGUP
		var callIDs []string
		h.mu.RLock()
		for id, c := range h.calls {
			owner := c.iosDeviceID
			if p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
				owner = c.androidDeviceID
			}
			if owner != "" && owner == p.deviceID {
				callIDs = append(callIDs, id)
			}
		}
		h.mu.RUnlock()
		if p.role == bridgev1.DeviceRole_DEVICE_ROLE_ANDROID {
			reason = bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER
		}

		p.close()
		for _, id := range callIDs {
			h.handleCallHangup(ctx, p, &bridgev1.CallHangup{CallId: id, Reason: reason, Detail: "device_revoked"})
		}
		h.unregisterPeer(p)
	}
}
