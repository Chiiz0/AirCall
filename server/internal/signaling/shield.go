package signaling

import (
	"crypto/sha256"
	"encoding/hex"
	"strings"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/store"
	"google.golang.org/protobuf/proto"
)

const RepeatedCallBreakthroughWindowMs = 3 * 60 * 1000 // 3 minutes

// ShieldDecision describes whether an incoming cellular call should be silently intercepted before ringing iOS.
type ShieldDecision struct {
	Blocked bool
	Rule    string
	Detail  string
}

// DefaultSimShieldRule builds the standard per-slot anti-spam baseline ready for 1-tap activation.
func DefaultSimShieldRule(slotIndex int32, subID int32) *bridgev1.SimShieldRule {
	return &bridgev1.SimShieldRule{
		SlotIndex:             slotIndex,
		SubId:                 subID,
		Enabled:               true,
		BlockAllIncoming:      false,
		BlockAnonymous:        true,
		BlockStrangers:        false,
		BlockMarketing:        true,
		BlockVirtualOperators: true,
		BlockInternational:    false,
		AllowRepeatedCalls:    true,
		QuietHoursEnabled:     false,
		QuietStartMinute:      23 * 60, // 23:00
		QuietEndMinute:        8 * 60,  // 08:00
	}
}

// DefaultCallShieldPolicy returns an OS-independent dual-SIM CallShieldPolicy baseline.
func DefaultCallShieldPolicy() *bridgev1.CallShieldPolicy {
	return &bridgev1.CallShieldPolicy{
		Enabled: false,
		SimRules: []*bridgev1.SimShieldRule{
			DefaultSimShieldRule(0, 0),
			DefaultSimShieldRule(1, 0),
		},
		CloudLookupEnabled:       true,
		FederatedLearningEnabled: true,
		FeedRefreshIntervalHours: 12,
	}
}

// SanitizeCallShieldPolicy deduplicates lists, clamps quiet-hour ranges, and ensures slot 0 & slot 1 rules exist.
func SanitizeCallShieldPolicy(in *bridgev1.CallShieldPolicy) *bridgev1.CallShieldPolicy {
	if in == nil {
		return DefaultCallShieldPolicy()
	}
	out := proto.Clone(in).(*bridgev1.CallShieldPolicy)
	bySlot := make(map[int32]*bridgev1.SimShieldRule)
	var ordered []*bridgev1.SimShieldRule
	for _, r := range out.SimRules {
		if r == nil {
			continue
		}
		slot := r.SlotIndex
		if slot < 0 {
			slot = 0
		}
		r.SlotIndex = slot
		if r.QuietStartMinute < 0 || r.QuietStartMinute >= 1440 {
			r.QuietStartMinute = 23 * 60
		}
		if r.QuietEndMinute < 0 || r.QuietEndMinute >= 1440 {
			r.QuietEndMinute = 8 * 60
		}
		if _, dup := bySlot[slot]; !dup {
			bySlot[slot] = r
			ordered = append(ordered, r)
		}
	}
	for _, mustSlot := range []int32{0, 1} {
		if _, ok := bySlot[mustSlot]; !ok {
			r := DefaultSimShieldRule(mustSlot, 0)
			bySlot[mustSlot] = r
			ordered = append(ordered, r)
		}
	}
	out.SimRules = ordered
	out.WhitelistNumbers = cleanUniqueList(out.WhitelistNumbers, false)
	out.BlacklistNumbers = cleanUniqueList(out.BlacklistNumbers, false)
	out.BlockedPrefixes = cleanUniqueList(out.BlockedPrefixes, false)
	out.ContactHashes = cleanUniqueList(out.ContactHashes, true)
	out.RemoteFeedUrls = sanitizeHTTPURLList(out.RemoteFeedUrls)
	if out.FeedRefreshIntervalHours <= 0 {
		out.FeedRefreshIntervalHours = 12
	} else if out.FeedRefreshIntervalHours > 168 {
		out.FeedRefreshIntervalHours = 168
	}
	out.CustomLookupWebhookUrl = sanitizeSingleHTTPURL(out.CustomLookupWebhookUrl)
	return out
}

func sanitizeSingleHTTPURL(raw string) string {
	s := strings.TrimSpace(raw)
	lower := strings.ToLower(s)
	if strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "http://") {
		return s
	}
	return ""
}

func sanitizeHTTPURLList(items []string) []string {
	seen := make(map[string]struct{}, len(items))
	var out []string
	for _, raw := range items {
		u := sanitizeSingleHTTPURL(raw)
		if u == "" {
			continue
		}
		if _, dup := seen[u]; dup {
			continue
		}
		seen[u] = struct{}{}
		out = append(out, u)
	}
	return out
}

func cleanUniqueList(items []string, lowercase bool) []string {
	seen := make(map[string]struct{}, len(items))
	var out []string
	for _, raw := range items {
		s := strings.TrimSpace(raw)
		if s == "" {
			continue
		}
		if lowercase {
			s = strings.ToLower(s)
		}
		if _, exists := seen[s]; exists {
			continue
		}
		seen[s] = struct{}{}
		out = append(out, s)
	}
	return out
}

// ContactNumberHashes returns the privacy-preserving 16-hex-char SHA-256 tokens for a raw phone number.
func ContactNumberHashes(raw string) []string {
	keys := phoneMatchKeys(raw)
	out := make([]string, 0, len(keys))
	for _, k := range keys {
		sum := sha256.Sum256([]byte("cb-contact-v1:" + k))
		out = append(out, hex.EncodeToString(sum[:8]))
	}
	return out
}

func phoneMatchKeys(raw string) []string {
	norm := store.NormalizePhoneNumber(raw)
	if norm == "" {
		return nil
	}
	keys := []string{norm}
	digits := digitsOnly(norm)
	if len(digits) >= 11 {
		tail11 := digits[len(digits)-11:]
		if tail11 != norm {
			keys = append(keys, tail11)
		}
	}
	return keys
}

func digitsOnly(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func matchesNumberList(rawCaller string, list []string) bool {
	if len(list) == 0 {
		return false
	}
	callerKeys := phoneMatchKeys(rawCaller)
	if len(callerKeys) == 0 {
		return false
	}
	for _, item := range list {
		for _, itemKey := range phoneMatchKeys(item) {
			for _, ck := range callerKeys {
				if ck == itemKey {
					return true
				}
			}
		}
	}
	return false
}

func isKnownContactHash(rawCaller string, hashes []string) bool {
	if len(hashes) == 0 {
		return false
	}
	candidateHashes := ContactNumberHashes(rawCaller)
	if len(candidateHashes) == 0 {
		return false
	}
	set := make(map[string]struct{}, len(hashes))
	for _, h := range hashes {
		set[strings.ToLower(strings.TrimSpace(h))] = struct{}{}
	}
	for _, ch := range candidateHashes {
		if _, ok := set[ch]; ok {
			return true
		}
	}
	return false
}

func isAnonymousOrHiddenCaller(rawCaller string) bool {
	trimmed := strings.TrimSpace(rawCaller)
	if trimmed == "" {
		return true
	}
	lower := strings.ToLower(trimmed)
	switch lower {
	case "unknown", "private", "restricted", "anonymous", "unavailable", "payphone", "未知", "未知号码", "私人号码", "-1", "-2":
		return true
	}
	return digitsOnly(trimmed) == ""
}

func isInternationalNonCNCaller(rawCaller string) bool {
	trimmed := strings.TrimSpace(rawCaller)
	var cleaned strings.Builder
	for i, r := range trimmed {
		if r >= '0' && r <= '9' {
			cleaned.WriteRune(r)
		} else if r == '+' && i == 0 {
			cleaned.WriteRune(r)
		}
	}
	s := cleaned.String()
	if strings.HasPrefix(s, "+") {
		return !strings.HasPrefix(s, "+86")
	}
	if strings.HasPrefix(s, "00") {
		return !strings.HasPrefix(s, "0086")
	}
	return false
}

// isMarketingHotline detects 400*, 800*, 1010*, and 7-8+ digit 95* AI robocall ranges
// while exempting 5-digit official bank/carrier service shortcodes (e.g. 95555, 95588, 10086, 10010, 12306).
func isMarketingHotline(rawCaller string) bool {
	norm := digitsOnly(store.NormalizePhoneNumber(rawCaller))
	if len(norm) < 7 {
		return false
	}
	candidates := []string{norm}
	// Strip optional 3- or 4-digit domestic area code (010/02x/0xxx) prefixed onto 95/400/1010 lines.
	if strings.HasPrefix(norm, "0") && len(norm) >= 10 {
		if strings.HasPrefix(norm, "010") || strings.HasPrefix(norm, "02") {
			candidates = append(candidates, norm[3:])
		} else if len(norm) >= 11 {
			candidates = append(candidates, norm[4:])
		}
	}
	for _, c := range candidates {
		if (strings.HasPrefix(c, "400") || strings.HasPrefix(c, "800")) && len(c) >= 10 {
			return true
		}
		if strings.HasPrefix(c, "1010") && len(c) >= 8 {
			return true
		}
		if strings.HasPrefix(c, "95") && len(c) >= 7 && !strings.HasPrefix(c, "955") {
			return true
		}
	}
	return false
}

func isVirtualOperatorNumber(rawCaller string) bool {
	norm := digitsOnly(store.NormalizePhoneNumber(rawCaller))
	if len(norm) > 11 {
		norm = norm[len(norm)-11:]
	}
	if len(norm) != 11 {
		return false
	}
	for _, p := range []string{"170", "171", "162", "165", "167"} {
		if strings.HasPrefix(norm, p) {
			return true
		}
	}
	return false
}

func matchBlockedPrefix(rawCaller string, prefixes []string) string {
	if len(prefixes) == 0 {
		return ""
	}
	var rawClean strings.Builder
	for i, r := range strings.TrimSpace(rawCaller) {
		if r >= '0' && r <= '9' {
			rawClean.WriteRune(r)
		} else if r == '+' && i == 0 {
			rawClean.WriteRune(r)
		}
	}
	rawStr := rawClean.String()
	normStr := store.NormalizePhoneNumber(rawCaller)

	for _, prefRaw := range prefixes {
		p := strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(prefRaw), "*"))
		if p == "" {
			continue
		}
		if (rawStr != "" && strings.HasPrefix(rawStr, p)) || (normStr != "" && strings.HasPrefix(normStr, p)) {
			return p
		}
	}
	return ""
}

func isWithinQuietHours(now time.Time, startMin int32, endMin int32) bool {
	if startMin < 0 || startMin >= 1440 || endMin < 0 || endMin >= 1440 || startMin == endMin {
		return false
	}
	curMin := int32(now.Hour()*60 + now.Minute())
	if startMin < endMin {
		return curMin >= startMin && curMin < endMin
	}
	// Overnight window (e.g. 23:00 -> 08:00)
	return curMin >= startMin || curMin < endMin
}

func resolveSimShieldRule(policy *bridgev1.CallShieldPolicy, slotIndex int32, subID int32) *bridgev1.SimShieldRule {
	if subID > 0 {
		for _, r := range policy.SimRules {
			if r != nil && r.SubId > 0 && r.SubId == subID {
				return r
			}
		}
	}
	for _, r := range policy.SimRules {
		if r != nil && r.SlotIndex == slotIndex {
			return r
		}
	}
	if len(policy.SimRules) > 0 && policy.SimRules[0] != nil {
		return policy.SimRules[0]
	}
	return DefaultSimShieldRule(slotIndex, subID)
}

// EvaluateCallShield runs the OS-independent dual-SIM interception rule engine.
func EvaluateCallShield(
	policy *bridgev1.CallShieldPolicy,
	slotIndex int32,
	subID int32,
	rawCaller string,
	repeatedWithinWindow bool,
	localNow time.Time,
) ShieldDecision {
	if policy == nil || !policy.Enabled {
		return ShieldDecision{Blocked: false}
	}
	simRule := resolveSimShieldRule(policy, slotIndex, subID)
	if simRule == nil || !simRule.Enabled {
		return ShieldDecision{Blocked: false}
	}

	// 1. Whitelist always wins (even over BlockAllIncoming & QuietHours).
	if !isAnonymousOrHiddenCaller(rawCaller) && matchesNumberList(rawCaller, policy.WhitelistNumbers) {
		return ShieldDecision{Blocked: false}
	}

	// 2. Explicit Blacklist always blocks.
	if !isAnonymousOrHiddenCaller(rawCaller) && matchesNumberList(rawCaller, policy.BlacklistNumbers) {
		return ShieldDecision{
			Blocked: true,
			Rule:    "BLACKLIST",
			Detail:  "黑名单号码拦截",
		}
	}

	// 3. Per-SIM Block-All Roaming / OTP-Only Card Protection (never bypassed by repeated-call).
	if simRule.BlockAllIncoming {
		return ShieldDecision{
			Blocked: true,
			Rule:    "BLOCK_ALL",
			Detail:  "本卡开启全量来电拦截 (漫游防扣费/保号模式)",
		}
	}

	// 4. Anonymous / Hidden Caller ID.
	if isAnonymousOrHiddenCaller(rawCaller) {
		if simRule.BlockAnonymous {
			return ShieldDecision{
				Blocked: true,
				Rule:    "ANONYMOUS",
				Detail:  "隐藏或未知主叫号码拦截",
			}
		}
		return ShieldDecision{Blocked: false}
	}

	// Repeated-call breakthrough (2nd attempt within 3 minutes bypasses heuristic rules below).
	if simRule.AllowRepeatedCalls && repeatedWithinWindow {
		return ShieldDecision{Blocked: false}
	}

	// 5. International / Cross-Border Prefix.
	if simRule.BlockInternational && isInternationalNonCNCaller(rawCaller) {
		return ShieldDecision{
			Blocked: true,
			Rule:    "INTERNATIONAL",
			Detail:  "境外/国际长途来电拦截",
		}
	}

	// 6. Custom Blocked Prefix.
	if matchedPref := matchBlockedPrefix(rawCaller, policy.BlockedPrefixes); matchedPref != "" {
		return ShieldDecision{
			Blocked: true,
			Rule:    "PREFIX:" + matchedPref,
			Detail:  "自定义号段前缀拦截 (" + matchedPref + "*)",
		}
	}

	// 7. Known Contacts bypass heuristic marketing / virtual-carrier / stranger rules!
	knownContact := isKnownContactHash(rawCaller, policy.ContactHashes)

	if !knownContact {
		if simRule.BlockMarketing && isMarketingHotline(rawCaller) {
			return ShieldDecision{
				Blocked: true,
				Rule:    "MARKETING_95_400",
				Detail:  "营销/客服推销号段拦截 (95/400/1010)",
			}
		}
		if simRule.BlockVirtualOperators && isVirtualOperatorNumber(rawCaller) {
			return ShieldDecision{
				Blocked: true,
				Rule:    "VIRTUAL_CARRIER",
				Detail:  "虚拟运营商高频骚扰号段拦截",
			}
		}
		if simRule.BlockStrangers {
			return ShieldDecision{
				Blocked: true,
				Rule:    "STRANGER",
				Detail:  "陌生号码拦截 (仅放行白名单与通讯录)",
			}
		}
	}

	// 8. Scheduled Quiet Hours (Whitelist & Repeated Calls already exempted above).
	if simRule.QuietHoursEnabled && isWithinQuietHours(localNow, simRule.QuietStartMinute, simRule.QuietEndMinute) {
		return ShieldDecision{
			Blocked: true,
			Rule:    "QUIET_HOURS",
			Detail:  "夜间免打扰时段自动拦截",
		}
	}

	return ShieldDecision{Blocked: false}
}
