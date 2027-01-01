package signaling

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/store"
)

func TestCallShieldCrossRomPolicyEvaluationAndStorePersistence(t *testing.T) {
	contactHashes := ContactNumberHashes("+86 181-6525-1159")
	if len(contactHashes) == 0 || len(contactHashes[0]) != 16 {
		t.Fatalf("expected 16-hex contact hash, got %v", contactHashes)
	}

	policy := SanitizeCallShieldPolicy(&bridgev1.CallShieldPolicy{
		Enabled: true,
		SimRules: []*bridgev1.SimShieldRule{
			{
				SlotIndex:        0,
				SubId:            10,
				Enabled:          true,
				BlockAllIncoming: true, // SIM 1 roaming protection: block all except whitelist
			},
			{
				SlotIndex:             1,
				SubId:                 2,
				Enabled:               true,
				BlockAllIncoming:      false,
				BlockAnonymous:        true,
				BlockStrangers:        true,
				BlockMarketing:        true,
				BlockVirtualOperators: true,
				BlockInternational:    true,
				AllowRepeatedCalls:    true,
				QuietHoursEnabled:     true,
				QuietStartMinute:      23 * 60,
				QuietEndMinute:        8 * 60,
			},
		},
		WhitelistNumbers: []string{"+86 139 0000 1111", "95555"},
		BlacklistNumbers: []string{"18800009999"},
		BlockedPrefixes:  []string{"0216*"},
		ContactHashes:    contactHashes,
	})

	dayTime := time.Date(2027, 1, 1, 14, 30, 0, 0, time.UTC)
	nightTime := time.Date(2027, 1, 1, 2, 15, 0, 0, time.UTC)

	// 1. SIM 1 (slot 0) blocks all incoming calls EXCEPT whitelist (never affects SIM 2!)
	if dec := EvaluateCallShield(policy, 0, 10, "+16505551234", true, dayTime); !dec.Blocked || dec.Rule != "BLOCK_ALL" {
		t.Fatalf("expected SIM1 BLOCK_ALL even on repeated call, got %+v", dec)
	}
	if dec := EvaluateCallShield(policy, 0, 10, "13900001111", false, nightTime); dec.Blocked {
		t.Fatalf("expected whitelist number to pass SIM1 BLOCK_ALL, got %+v", dec)
	}

	// 2. SIM 2 (slot 1) allows synced iPhone Contact hash during daytime, blocks strangers
	if dec := EvaluateCallShield(policy, 1, 2, "18165251159", false, dayTime); dec.Blocked {
		t.Fatalf("expected synced iPhone contact to pass SIM2 stranger filter, got %+v", dec)
	}
	if dec := EvaluateCallShield(policy, 1, 2, "13712345678", false, dayTime); !dec.Blocked || dec.Rule != "STRANGER" {
		t.Fatalf("expected unknown stranger to be blocked on SIM2, got %+v", dec)
	}
	// Repeated call within 3 minutes breaks through stranger / marketing / quiet-hours rules!
	if dec := EvaluateCallShield(policy, 1, 2, "13712345678", true, nightTime); dec.Blocked {
		t.Fatalf("expected 3-min repeated call to break through on SIM2, got %+v", dec)
	}

	// 3. Marketing 95 (7-8 digits) / 400 / Virtual Carrier / International / Custom Prefix / Blacklist
	strangerOffPol := SanitizeCallShieldPolicy(policy)
	strangerOffPol.SimRules[1].BlockStrangers = false
	strangerOffPol.SimRules[1].QuietHoursEnabled = false

	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "95555", false, dayTime); dec.Blocked {
		t.Fatalf("expected 5-digit bank 95555 to be allowed, got %+v", dec)
	}
	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "95588", false, dayTime); dec.Blocked {
		t.Fatalf("expected 5-digit bank 95588 to be allowed, got %+v", dec)
	}
	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "95213488", false, dayTime); !dec.Blocked || dec.Rule != "MARKETING_95_400" {
		t.Fatalf("expected 8-digit 95213488 robocall to be blocked, got %+v", dec)
	}
	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "4008123456", false, dayTime); !dec.Blocked || dec.Rule != "MARKETING_95_400" {
		t.Fatalf("expected 400 hotline to be blocked, got %+v", dec)
	}
	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "17090123456", false, dayTime); !dec.Blocked || dec.Rule != "VIRTUAL_CARRIER" {
		t.Fatalf("expected 170 virtual operator to be blocked, got %+v", dec)
	}
	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "+85261234567", false, dayTime); !dec.Blocked || dec.Rule != "INTERNATIONAL" {
		t.Fatalf("expected non-CN international prefix to be blocked, got %+v", dec)
	}
	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "02161234567", false, dayTime); !dec.Blocked || dec.Rule != "PREFIX:0216" {
		t.Fatalf("expected custom prefix 0216 to be blocked, got %+v", dec)
	}
	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "+8618800009999", true, dayTime); !dec.Blocked || dec.Rule != "BLACKLIST" {
		t.Fatalf("expected blacklist to block even on repeated call, got %+v", dec)
	}
	if dec := EvaluateCallShield(strangerOffPol, 1, 2, "Unknown", false, dayTime); !dec.Blocked || dec.Rule != "ANONYMOUS" {
		t.Fatalf("expected anonymous caller to be blocked, got %+v", dec)
	}

	// 4. SQLite persistence & +/-8s idempotent deduplication of intercepted calls
	st, err := store.Open(filepath.Join(t.TempDir(), "shield.sqlite"))
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()

	ctx := context.Background()
	if err := st.SaveCallShieldPolicy(ctx, policy); err != nil {
		t.Fatalf("SaveCallShieldPolicy: %v", err)
	}
	loadedPol, err := st.LoadCallShieldPolicy(ctx)
	if err != nil || loadedPol == nil || !loadedPol.Enabled || !loadedPol.SimRules[0].BlockAllIncoming {
		t.Fatalf("LoadCallShieldPolicy mismatch: err=%v pol=%+v", err, loadedPol)
	}

	nowMs := time.Now().UnixMilli()
	inserted1, saved1, err := st.SaveInterceptedCall(ctx, &bridgev1.CallLogEntry{
		CallId:          "int-1",
		SlotIndex:       1,
		SubId:           2,
		SimLabel:        "SIM2 中国电信",
		RemoteNumber:    "+8695213488",
		StartedAtMs:     nowMs,
		InterceptRule:   "MARKETING_95_400",
		InterceptDetail: "营销号段拦截",
	})
	if err != nil || !inserted1 || saved1.HangupReason != bridgev1.HangupReason_HANGUP_REASON_SPAM_INTERCEPTED {
		t.Fatalf("SaveInterceptedCall first insert failed: inserted=%v err=%v", inserted1, err)
	}
	inserted2, _, err := st.SaveInterceptedCall(ctx, &bridgev1.CallLogEntry{
		CallId:          "int-dup-from-observer",
		SlotIndex:       1,
		SubId:           2,
		SimLabel:        "SIM2 中国电信",
		RemoteNumber:    "95213488",
		StartedAtMs:     nowMs + 1200,
		InterceptRule:   "OEM_SYSTEM_BLOCKER",
		InterceptDetail: "底层重复上报",
	})
	if err != nil || inserted2 {
		t.Fatalf("expected sliding-window dedup to suppress duplicate observer row, got inserted=%v err=%v", inserted2, err)
	}

	recent, err := st.ListRecentCalls(ctx, 0, 10)
	if err != nil || len(recent) != 1 || recent[0].InterceptRule != "MARKETING_95_400" {
		t.Fatalf("unexpected recent calls: err=%v recent=%+v", err, recent)
	}
}

func TestPlanCCloudSpamIntelFederatedFeedsAndWebhook(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "cloud_intel.sqlite"))
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()

	// 1. Remote Feed Server (TXT with comments, prefixes, CSV, plus unsafe <3-digit prefix that MUST be rejected)
	txtFeedSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`
# CellBridge Community Spam Feed
1* # UNSAFE 1-digit prefix must be rejected!
05718899* # 杭州高频贷款电销号段
13599887766,FRAUD,仿冒公检法诈骗
`))
	}))
	defer txtFeedSrv.Close()

	jsonFeedSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{
			"numbers": ["+86 159-0011-2233"],
			"prefixes": ["075529*"],
			"entries": [{"pattern": "0208333*", "is_prefix": true, "category": "MARKETING", "label": "广州房产推销"}]
		}`))
	}))
	defer jsonFeedSrv.Close()

	// 2. Pluggable Real-Time Webhook Server (verifies caching so repeated calls don't re-hit webhook)
	var webhookHits atomic.Int32
	webhookSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		webhookHits.Add(1)
		var body struct {
			Normalized string `json:"normalized"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.Header().Set("Content-Type", "application/json")
		if body.Normalized == "13144556677" {
			_, _ = w.Write([]byte(`{"blocked":true,"category":"FRAUD","label":"Webhook实时识别高危诈骗"}`))
			return
		}
		_, _ = w.Write([]byte(`{"blocked":false}`))
	}))
	defer webhookSrv.Close()

	hub := NewHub(HubConfig{Store: st})
	defer hub.Close()

	contactHashes := ContactNumberHashes("+8618165251159")
	pol := SanitizeCallShieldPolicy(&bridgev1.CallShieldPolicy{
		Enabled:                  true,
		CloudLookupEnabled:       true,
		FederatedLearningEnabled: true,
		RemoteFeedUrls:           []string{txtFeedSrv.URL, jsonFeedSrv.URL},
		FeedRefreshIntervalHours: 12,
		CustomLookupWebhookUrl:   webhookSrv.URL,
		WhitelistNumbers:         []string{"95555"},
		ContactHashes:            contactHashes,
		SimRules: []*bridgev1.SimShieldRule{
			DefaultSimShieldRule(0, 10),
			DefaultSimShieldRule(1, 2),
		},
	})
	hub.handleCallShieldPolicy(ctx, nil, "shield.policy_update", pol)

	// Verify feeds automatically synced on policy_update
	nowMs := time.Now().UnixMilli()
	stats, err := st.GetSpamIntelStats(ctx, nowMs)
	if err != nil || stats.TotalCount != 5 {
		t.Fatalf("expected 5 valid feed rules (rejecting unsafe '1*'), got stats=%+v err=%v", stats, err)
	}

	// Normal 138xxxx mobile MUST NOT be blocked (proving '1*' was rejected!)
	hub.mu.RLock()
	activePol := hub.shieldPolicy
	hub.mu.RUnlock()
	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "13812345678", false, nowMs, true); dec.Blocked {
		t.Fatalf("expected normal caller 13812345678 to pass, got %+v", dec)
	}
	// Second lookup of benign 13812345678 hits 30-min negative webhook cache (no extra HTTP call!)
	hitsAfterFirstBenign := webhookHits.Load()
	_ = hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "13812345678", false, nowMs+500, true)
	if webhookHits.Load() != hitsAfterFirstBenign {
		t.Fatalf("expected negative webhook cache to prevent 2nd HTTP call")
	}

	// TXT prefix & exact number & JSON prefix matches
	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "057188991234", false, nowMs, false); !dec.Blocked || dec.Rule != "CLOUD_INTEL_FEED" {
		t.Fatalf("expected TXT feed prefix 05718899* to block, got %+v", dec)
	}
	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "+8613599887766", false, nowMs, false); !dec.Blocked || dec.Rule != "CLOUD_INTEL_FEED" {
		t.Fatalf("expected TXT CSV exact number to block, got %+v", dec)
	}
	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "02083339999", false, nowMs, false); !dec.Blocked || dec.Rule != "CLOUD_INTEL_FEED" {
		t.Fatalf("expected JSON entry prefix 0208333* to block, got %+v", dec)
	}

	// Webhook positive spam caller 13144556677 blocked AND persisted into SQLite spam_intelligence!
	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "13144556677", false, nowMs, true); !dec.Blocked || dec.Rule != "CLOUD_INTEL_WEBHOOK" {
		t.Fatalf("expected webhook spam hit, got %+v", dec)
	}
	// Subsequent lookup even with allowWebhook=false hits SQLite cache!
	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "13144556677", false, nowMs+1000, false); !dec.Blocked || dec.Rule != "CLOUD_INTEL_WEBHOOK" {
		t.Fatalf("expected persisted webhook cache hit in SQLite, got %+v", dec)
	}

	// 3. Federated OEM Learning: OnePlus 11 reports OEM_CLOUD_MARK -> automatically protects Pixel / other ROMs!
	hub.handleCallIntercepted(ctx, &bridgev1.CallLogEntry{
		CallId:          "oneplus-oem-mark-1",
		SlotIndex:       1,
		SubId:           2,
		RemoteNumber:    "+8616677889900",
		StartedAtMs:     nowMs,
		InterceptRule:   "OEM_CLOUD_MARK",
		InterceptDetail: "系统云端号码标记库自动拦截",
	})
	// Non-spam BLOCK_ALL (e.g. SIM1 roaming shield) MUST NEVER poison federated spam intelligence!
	hub.handleCallIntercepted(ctx, &bridgev1.CallLogEntry{
		CallId:          "sim1-roaming-block-friend",
		SlotIndex:       0,
		SubId:           10,
		RemoteNumber:    "+8613988887777",
		StartedAtMs:     nowMs,
		InterceptRule:   "BLOCK_ALL",
		InterceptDetail: "漫游卡全拦",
	})

	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "16677889900", false, nowMs+5000, false); !dec.Blocked || dec.Rule != "CLOUD_INTEL_FEDERATED" {
		t.Fatalf("expected OnePlus OEM_CLOUD_MARK caller to be blocked via federated DB on other ROMs, got %+v", dec)
	}
	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, activePol, 1, 2, "13988887777", false, nowMs+5000, false); dec.Blocked {
		t.Fatalf("BLOCK_ALL caller MUST NOT poison shared federated spam DB, got %+v", dec)
	}

	// Whitelisting 16677889900 purges it from federated spam intelligence immediately!
	polWithWhitelist := SanitizeCallShieldPolicy(activePol)
	polWithWhitelist.WhitelistNumbers = append(polWithWhitelist.WhitelistNumbers, "16677889900")
	hub.handleCallShieldPolicy(ctx, nil, "shield.policy_update", polWithWhitelist)

	hub.mu.RLock()
	updatedPol := hub.shieldPolicy
	hub.mu.RUnlock()
	if dec := hub.EvaluateFullShieldWithCloudIntel(ctx, updatedPol, 1, 2, "16677889900", false, nowMs+6000, false); dec.Blocked {
		t.Fatalf("expected whitelisted number to purge federated mark and pass, got %+v", dec)
	}
}
