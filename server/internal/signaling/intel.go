package signaling

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/store"
	"google.golang.org/protobuf/proto"
)

const (
	FederatedSpamTTLMs      = 90 * 24 * 3600 * 1000 // 90 days sliding decay for federated OEM hits
	WebhookPositiveTTLMs    = 30 * 24 * 3600 * 1000 // 30 days cache for positive webhook spam hits
	WebhookNegativeCacheTTL = 30 * time.Minute
	maxRemoteFeedBytes      = 5 << 20 // 5 MiB per remote feed
)

type jsonSpamFeedDoc struct {
	Numbers  []string            `json:"numbers"`
	Prefixes []string            `json:"prefixes"`
	Entries  []jsonSpamFeedEntry `json:"entries"`
}

type jsonSpamFeedEntry struct {
	Pattern  string `json:"pattern"`
	Number   string `json:"number"`
	Prefix   string `json:"prefix"`
	IsPrefix bool   `json:"is_prefix"`
	Category string `json:"category"`
	Label    string `json:"label"`
}

// ParseRemoteSpamFeed parses TXT/CSV/Adblock-style phone lists or JSON feed documents into SpamIntelRecords.
func ParseRemoteSpamFeed(body string, feedURL string) []store.SpamIntelRecord {
	trimmed := strings.TrimSpace(body)
	if trimmed == "" {
		return nil
	}

	var out []store.SpamIntelRecord
	if strings.HasPrefix(trimmed, "{") {
		var doc jsonSpamFeedDoc
		if err := json.Unmarshal([]byte(trimmed), &doc); err == nil {
			for _, n := range doc.Numbers {
				if rec, ok := buildFeedRecord(n, false, "REMOTE_FEED", "", feedURL); ok {
					out = append(out, rec)
				}
			}
			for _, p := range doc.Prefixes {
				if rec, ok := buildFeedRecord(p, true, "REMOTE_FEED", "", feedURL); ok {
					out = append(out, rec)
				}
			}
			for _, e := range doc.Entries {
				pat := strings.TrimSpace(e.Pattern)
				isPref := e.IsPrefix
				if pat == "" && e.Prefix != "" {
					pat = e.Prefix
					isPref = true
				} else if pat == "" {
					pat = e.Number
				}
				if rec, ok := buildFeedRecord(pat, isPref, e.Category, e.Label, feedURL); ok {
					out = append(out, rec)
				}
			}
			return out
		}
	} else if strings.HasPrefix(trimmed, "[") {
		var arr []string
		if err := json.Unmarshal([]byte(trimmed), &arr); err == nil {
			for _, item := range arr {
				if rec, ok := buildFeedRecord(item, false, "REMOTE_FEED", "", feedURL); ok {
					out = append(out, rec)
				}
			}
			return out
		}
		var entryArr []jsonSpamFeedEntry
		if err := json.Unmarshal([]byte(trimmed), &entryArr); err == nil {
			for _, e := range entryArr {
				pat := e.Pattern
				if pat == "" {
					pat = e.Number
				}
				if rec, ok := buildFeedRecord(pat, e.IsPrefix, e.Category, e.Label, feedURL); ok {
					out = append(out, rec)
				}
			}
			return out
		}
	}

	// Line-oriented TXT / CSV / comment-annotated format:
	// Examples:
	//   95213488
	//   9528* # 高频AI贷款推销
	//   prefix:0216 # 固话营销号段
	//   17099887766,FRAUD,仿冒客服诈骗
	for _, rawLine := range strings.Split(trimmed, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, "//") || strings.HasPrefix(line, ";") || strings.HasPrefix(line, "!") {
			continue
		}
		label := ""
		if hashIdx := strings.Index(line, "#"); hashIdx >= 0 {
			label = strings.TrimSpace(line[hashIdx+1:])
			line = strings.TrimSpace(line[:hashIdx])
		}
		if line == "" {
			continue
		}

		isPref := false
		lower := strings.ToLower(line)
		if strings.HasPrefix(lower, "prefix:") {
			isPref = true
			line = strings.TrimSpace(line[len("prefix:"):])
		}

		cat := "REMOTE_FEED"
		parts := strings.SplitN(line, ",", 3)
		patToken := strings.TrimSpace(parts[0])
		if len(parts) >= 2 && strings.TrimSpace(parts[1]) != "" {
			cat = strings.TrimSpace(parts[1])
		}
		if len(parts) == 3 && strings.TrimSpace(parts[2]) != "" {
			label = strings.TrimSpace(parts[2])
		}
		if rec, ok := buildFeedRecord(patToken, isPref, cat, label, feedURL); ok {
			out = append(out, rec)
		}
	}
	return out
}

func buildFeedRecord(rawPattern string, forcePrefix bool, category string, label string, feedURL string) (store.SpamIntelRecord, bool) {
	p := strings.TrimSpace(rawPattern)
	if p == "" {
		return store.SpamIntelRecord{}, false
	}
	isPref := forcePrefix || strings.HasSuffix(p, "*") || strings.HasSuffix(p, "^")
	p = strings.TrimSuffix(strings.TrimSuffix(p, "*"), "^")

	digitCount := 0
	var cleaned strings.Builder
	for i, r := range p {
		if r >= '0' && r <= '9' {
			cleaned.WriteRune(r)
			digitCount++
		} else if r == '+' && i == 0 {
			cleaned.WriteRune(r)
		}
	}
	minDigits := 5
	if isPref {
		minDigits = 3
	}
	if digitCount < minDigits {
		return store.SpamIntelRecord{}, false
	}
	if strings.TrimSpace(category) == "" {
		category = "REMOTE_FEED"
	}
	return store.SpamIntelRecord{
		Pattern:  cleaned.String(),
		IsPrefix: isPref,
		Category: strings.TrimSpace(category),
		Label:    strings.TrimSpace(label),
		Source:   "remote_feed",
		FeedURL:  feedURL,
	}, true
}

// attachSpamIntelTelemetryLocked copies live SQLite spam intelligence counts onto out.
func (h *Hub) attachSpamIntelTelemetry(ctx context.Context, out *bridgev1.CallShieldPolicy) {
	if out == nil || h.cfg.Store == nil {
		return
	}
	stats, err := h.cfg.Store.GetSpamIntelStats(ctx, time.Now().UnixMilli())
	if err != nil {
		return
	}
	out.CloudIntelTotalCount = stats.TotalCount
	out.CloudIntelFederatedCount = stats.FederatedCount
	out.LastFeedSyncAtMs = stats.LastFeedSyncAtMs
	out.LastFeedSyncStatus = stats.LastFeedSyncStatus
}

// RefreshRemoteShieldFeeds fetches all configured remote_feed_urls, updates SQLite spam_intelligence,
// and returns the refreshed telemetry stats.
func (h *Hub) RefreshRemoteShieldFeeds(ctx context.Context) store.SpamIntelStats {
	if h.cfg.Store == nil {
		return store.SpamIntelStats{}
	}
	h.mu.RLock()
	var urls []string
	if h.shieldPolicy != nil {
		urls = append(urls, h.shieldPolicy.RemoteFeedUrls...)
	}
	h.mu.RUnlock()

	nowMs := time.Now().UnixMilli()
	if len(urls) == 0 {
		_ = h.cfg.Store.ReplaceRemoteFeedSpamIntel(ctx, nil, nowMs, "未配置远程规则订阅源")
		st, _ := h.cfg.Store.GetSpamIntelStats(ctx, nowMs)
		return st
	}

	client := &http.Client{Timeout: 10 * time.Second}
	var allRecords []store.SpamIntelRecord
	okFeeds := 0
	var errSummaries []string

	for _, u := range urls {
		reqCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, u, nil)
		if err != nil {
			cancel()
			errSummaries = append(errSummaries, "URL无效")
			continue
		}
		req.Header.Set("User-Agent", "CellBridge-CallShield/1.1")
		resp, err := client.Do(req)
		if err != nil {
			cancel()
			errSummaries = append(errSummaries, "请求失败")
			continue
		}
		rawBytes, readErr := io.ReadAll(io.LimitReader(resp.Body, maxRemoteFeedBytes))
		_ = resp.Body.Close()
		cancel()

		if readErr != nil || resp.StatusCode < 200 || resp.StatusCode >= 300 {
			errSummaries = append(errSummaries, fmt.Sprintf("HTTP %d", resp.StatusCode))
			continue
		}
		parsed := ParseRemoteSpamFeed(string(rawBytes), u)
		allRecords = append(allRecords, parsed...)
		okFeeds++
	}

	status := fmt.Sprintf("已更新 %d/%d 个订阅源 (%d 条规则)", okFeeds, len(urls), len(allRecords))
	if okFeeds == 0 && len(errSummaries) > 0 {
		// Preserve existing remote_feed rows on transient network outage instead of wiping them!
		st, _ := h.cfg.Store.GetSpamIntelStats(ctx, nowMs)
		st.LastFeedSyncStatus = fmt.Sprintf("订阅拉取失败 (%s)，已保留本地缓存", strings.Join(errSummaries, ", "))
		return st
	}

	if err := h.cfg.Store.ReplaceRemoteFeedSpamIntel(ctx, allRecords, nowMs, status); err != nil {
		h.log.Warn("ReplaceRemoteFeedSpamIntel error", "err", err)
	}
	st, _ := h.cfg.Store.GetSpamIntelStats(ctx, nowMs)
	return st
}

func (h *Hub) runPeriodicShieldFeedRefresh(ctx context.Context) {
	ticker := time.NewTicker(15 * time.Minute)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if h.cfg.Store == nil {
				continue
			}
			h.mu.RLock()
			pol := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
			h.mu.RUnlock()
			if pol == nil || len(pol.RemoteFeedUrls) == 0 {
				continue
			}
			intervalHours := int64(pol.FeedRefreshIntervalHours)
			if intervalHours <= 0 {
				intervalHours = 12
			}
			nowMs := time.Now().UnixMilli()
			stats, _ := h.cfg.Store.GetSpamIntelStats(ctx, nowMs)
			if nowMs-stats.LastFeedSyncAtMs >= intervalHours*3600*1000 {
				h.RefreshRemoteShieldFeeds(ctx)
				h.broadcastUpdatedPolicyTelemetry(ctx)
			}
		}
	}
}

func (h *Hub) broadcastUpdatedPolicyTelemetry(ctx context.Context) {
	h.mu.Lock()
	if h.shieldPolicy == nil {
		h.mu.Unlock()
		return
	}
	h.attachSpamIntelTelemetry(ctx, h.shieldPolicy)
	copyPol := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
	h.mu.Unlock()

	h.broadcastToRole(bridgev1.DeviceRole_DEVICE_ROLE_IOS, &bridgev1.Envelope{
		Type:        "shield.policy_sync",
		TimestampMs: time.Now().UnixMilli(),
		SenderRole:  bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload:     &bridgev1.Envelope_CallShieldPolicy{CallShieldPolicy: copyPol},
	})
}

// EvaluateFullShieldWithCloudIntel runs local rules first, then checks the self-hosted SQLite spam_intelligence DB
// and optional custom HTTP webhook for unknown callers.
func (h *Hub) EvaluateFullShieldWithCloudIntel(
	ctx context.Context,
	pol *bridgev1.CallShieldPolicy,
	slotIndex int32,
	subID int32,
	rawCaller string,
	repeatedWithinWindow bool,
	nowMs int64,
	allowWebhook bool,
) ShieldDecision {
	localDec := EvaluateCallShield(pol, slotIndex, subID, rawCaller, repeatedWithinWindow, time.UnixMilli(nowMs))
	if localDec.Blocked {
		return localDec
	}
	if pol == nil || !pol.Enabled || !pol.CloudLookupEnabled {
		return ShieldDecision{Blocked: false}
	}
	simRule := resolveSimShieldRule(pol, slotIndex, subID)
	if simRule == nil || !simRule.Enabled {
		return ShieldDecision{Blocked: false}
	}
	if isAnonymousOrHiddenCaller(rawCaller) {
		return ShieldDecision{Blocked: false}
	}
	// Whitelist, Known Contacts, and 3-minute Repeated-Call Breakthrough always bypass Cloud Spam DB!
	if matchesNumberList(rawCaller, pol.WhitelistNumbers) || isKnownContactHash(rawCaller, pol.ContactHashes) {
		return ShieldDecision{Blocked: false}
	}
	if simRule.AllowRepeatedCalls && repeatedWithinWindow {
		return ShieldDecision{Blocked: false}
	}

	// 1. Sub-millisecond SQLite B-Tree lookup (Federated OEM marks + Cron Remote Feeds + Cached Webhooks)
	if h.cfg.Store != nil {
		if rec, err := h.cfg.Store.LookupSpamIntel(ctx, rawCaller, nowMs); err == nil && rec != nil {
			rule, detail := formatSpamIntelDecision(rec)
			return ShieldDecision{
				Blocked: true,
				Rule:    rule,
				Detail:  detail,
			}
		}
	}

	// 2. Optional Pluggable Real-Time Webhook Lookup (bounded to <=180ms so CallScreeningService never stalls)
	webhookURL := strings.TrimSpace(pol.CustomLookupWebhookUrl)
	if allowWebhook && webhookURL != "" {
		if dec := h.queryCustomSpamWebhook(ctx, webhookURL, rawCaller, slotIndex, nowMs); dec.Blocked {
			return dec
		}
	}
	return ShieldDecision{Blocked: false}
}

func formatSpamIntelDecision(rec *store.SpamIntelRecord) (rule string, detail string) {
	label := strings.TrimSpace(rec.Label)
	switch rec.Source {
	case "remote_feed":
		rule = "CLOUD_INTEL_FEED"
		if rec.IsPrefix {
			if label != "" {
				detail = fmt.Sprintf("云端订阅号段拦截 (%s*: %s)", rec.Pattern, label)
			} else {
				detail = fmt.Sprintf("云端订阅号段拦截 (%s*)", rec.Pattern)
			}
		} else if label != "" {
			detail = fmt.Sprintf("云端订阅规则库拦截 (%s)", label)
		} else {
			detail = "云端订阅规则库自动拦截"
		}
	case "webhook_cache":
		rule = "CLOUD_INTEL_WEBHOOK"
		if label != "" {
			detail = fmt.Sprintf("云端实时查号拦截 (%s)", label)
		} else {
			detail = "云端实时查号接口判定骚扰拦截"
		}
	default:
		rule = "CLOUD_INTEL_FEDERATED"
		if label != "" {
			detail = fmt.Sprintf("自建云端联邦情报库拦截 (%s)", label)
		} else {
			detail = "自建云端联邦情报库拦截 (多设备共享标记)"
		}
	}
	return rule, detail
}

func (h *Hub) queryCustomSpamWebhook(
	ctx context.Context,
	webhookURL string,
	rawCaller string,
	slotIndex int32,
	nowMs int64,
) ShieldDecision {
	norm := store.NormalizePhoneNumber(rawCaller)
	if norm == "" {
		return ShieldDecision{Blocked: false}
	}

	h.mu.Lock()
	if exp, ok := h.webhookNegCache[norm]; ok && nowMs < exp {
		h.mu.Unlock()
		return ShieldDecision{Blocked: false}
	}
	h.mu.Unlock()

	reqCtx, cancel := context.WithTimeout(ctx, 180*time.Millisecond)
	defer cancel()

	var req *http.Request
	var err error
	if strings.Contains(webhookURL, "{number}") {
		target := strings.ReplaceAll(webhookURL, "{number}", url.QueryEscape(rawCaller))
		req, err = http.NewRequestWithContext(reqCtx, http.MethodGet, target, nil)
	} else {
		payload, _ := json.Marshal(map[string]any{
			"number":     rawCaller,
			"normalized": norm,
			"slot_index": slotIndex,
		})
		req, err = http.NewRequestWithContext(reqCtx, http.MethodPost, webhookURL, bytes.NewReader(payload))
		if req != nil {
			req.Header.Set("Content-Type", "application/json")
		}
	}
	if err != nil {
		return ShieldDecision{Blocked: false}
	}

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return ShieldDecision{Blocked: false}
	}
	rawBody, _ := io.ReadAll(io.LimitReader(resp.Body, 16*1024))
	_ = resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return ShieldDecision{Blocked: false}
	}

	var parsed struct {
		Blocked  bool   `json:"blocked"`
		Block    bool   `json:"block"`
		IsSpam   bool   `json:"is_spam"`
		Category string `json:"category"`
		Label    string `json:"label"`
		Detail   string `json:"detail"`
	}
	if err := json.Unmarshal(rawBody, &parsed); err != nil {
		return ShieldDecision{Blocked: false}
	}

	isBlocked := parsed.Blocked || parsed.Block || parsed.IsSpam
	if !isBlocked {
		h.mu.Lock()
		if len(h.webhookNegCache) > 2048 {
			h.webhookNegCache = make(map[string]int64)
		}
		h.webhookNegCache[norm] = nowMs + int64(WebhookNegativeCacheTTL/time.Millisecond)
		h.mu.Unlock()
		return ShieldDecision{Blocked: false}
	}

	lbl := strings.TrimSpace(parsed.Label)
	if lbl == "" {
		lbl = strings.TrimSpace(parsed.Detail)
	}
	cat := strings.TrimSpace(parsed.Category)
	if cat == "" {
		cat = "WEBHOOK_SPAM"
	}

	if h.cfg.Store != nil {
		_, _ = h.cfg.Store.UpsertFederatedSpamIntel(ctx, []store.SpamIntelRecord{{
			Pattern:  norm,
			IsPrefix: false,
			Category: cat,
			Label:    lbl,
			Source:   "webhook_cache",
		}}, WebhookPositiveTTLMs)
	}
	detail := "云端实时查号接口判定骚扰拦截"
	if lbl != "" {
		detail = fmt.Sprintf("云端实时查号拦截 (%s)", lbl)
	}
	return ShieldDecision{
		Blocked: true,
		Rule:    "CLOUD_INTEL_WEBHOOK",
		Detail:  detail,
	}
}

func (h *Hub) handleShieldLookupRequest(ctx context.Context, sender *peerConn, req *bridgev1.ShieldLookupRequest) {
	if sender == nil || req == nil {
		return
	}
	nowMs := time.Now().UnixMilli()
	normCaller := store.NormalizePhoneNumber(req.CallerNumber)
	key := fmt.Sprintf("%d|%s", req.SlotIndex, normCaller)

	h.mu.Lock()
	h.pruneCallerAttemptsLocked(nowMs)
	lastTs, seenBefore := h.recentCallerAttempts[key]
	repeated := normCaller != "" && seenBefore && (nowMs-lastTs <= RepeatedCallBreakthroughWindowMs)
	pol := proto.Clone(h.shieldPolicy).(*bridgev1.CallShieldPolicy)
	h.mu.Unlock()

	dec := h.EvaluateFullShieldWithCloudIntel(ctx, pol, req.SlotIndex, req.SubId, req.CallerNumber, repeated, nowMs, true)
	// Record attempt timestamp only if NOT blocked here (when blocked, Android sends call.intercepted which records it;
	// recording on non-blocked ensures 2nd call within 3 minutes gets breakthrough if needed).
	if !dec.Blocked && normCaller != "" {
		h.mu.Lock()
		h.recentCallerAttempts[key] = nowMs
		h.mu.Unlock()
	}

	h.sendToPeer(sender, &bridgev1.Envelope{
		Type:        "shield.lookup_resp",
		TimestampMs: time.Now().UnixMilli(),
		SenderRole:  bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
		Payload: &bridgev1.Envelope_ShieldLookupResponse{
			ShieldLookupResponse: &bridgev1.ShieldLookupResponse{
				RequestId: req.RequestId,
				Blocked:   dec.Blocked,
				Rule:      dec.Rule,
				Detail:    dec.Detail,
			},
		},
	})
}

func (h *Hub) handleShieldIntelReport(ctx context.Context, sender *peerConn, report *bridgev1.ShieldIntelReport) {
	h.handleShieldIntelReportInternal(ctx, report, false)
}

func (h *Hub) handleShieldIntelReportInternal(ctx context.Context, report *bridgev1.ShieldIntelReport, fromPeer bool) {
	if report == nil || len(report.Entries) == 0 || h.cfg.Store == nil {
		return
	}
	h.mu.RLock()
	fedEnabled := h.shieldPolicy == nil || h.shieldPolicy.FederatedLearningEnabled
	whitelist := append([]string(nil), h.shieldPolicy.GetWhitelistNumbers()...)
	h.mu.RUnlock()
	if !fedEnabled {
		return
	}

	var records []store.SpamIntelRecord
	for _, e := range report.Entries {
		if e == nil || strings.TrimSpace(e.Pattern) == "" {
			continue
		}
		if !e.IsPrefix && matchesNumberList(e.Pattern, whitelist) {
			continue
		}
		lbl := strings.TrimSpace(e.Label)
		if e.SourceDevice != "" && lbl != "" && !strings.Contains(lbl, e.SourceDevice) {
			lbl = fmt.Sprintf("%s [%s]", lbl, e.SourceDevice)
		}
		records = append(records, store.SpamIntelRecord{
			Pattern:  e.Pattern,
			IsPrefix: e.IsPrefix,
			Category: e.Category,
			Label:    lbl,
			Source:   "federated_oem",
		})
	}
	added, err := h.cfg.Store.UpsertFederatedSpamIntel(ctx, records, FederatedSpamTTLMs)
	if err == nil && added > 0 {
		h.log.Info("Ingested federated OEM spam intelligence", "entries", added)
		h.broadcastUpdatedPolicyTelemetry(ctx)
		if !fromPeer {
			h.forwardEnvelopeToPeer(&bridgev1.Envelope{
				Type:       "shield.intel_report",
				SenderRole: bridgev1.DeviceRole_DEVICE_ROLE_SERVER,
				Payload:    &bridgev1.Envelope_ShieldIntelReport{ShieldIntelReport: report},
			}, false)
		}
	}
}
