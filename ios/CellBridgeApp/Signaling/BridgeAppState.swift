import Foundation
import Observation

public enum BridgeTab: Hashable, Sendable {
    case dialer
    case sms
    case shield
    case gateway
}

struct SMSDestination: Hashable {
    let peer: String
    var subID: Int32?
    var messageID: String?
    // A new explicit composition must also update an already-open conversation.
    struct Composition: Hashable {
        let id = UUID()
        let recipient: String
    }
    var composition: Composition?
}

struct SMSDraft: Equatable {
    var text = ""
    var subID: Int32?
    var recipient: String?
}

@MainActor
@Observable
public final class BridgeAppState: CallUIManagerDelegate, WebRTCClientDelegate {
    public static let shared = BridgeAppState()

    // Connection & Gateway telemetry
    public var serverConnected: Bool = false
    public var signalingRttMs: Int?
    public var activeServerNodeLabel: String = ""
    public var androidOnline: Bool = false
    public var sims: [SimCardStatusWire] = []
    public var battery: BatteryTelemetryWire?
    public var audioTelemetry: AudioEngineTelemetryWire?
    public var gatewayModel: String = "Android 网关"
    public var gatewayOS: String = "—"
    public var gatewayUptimeSec: Int64 = 0
    public var basebandHealCount: Int32 = 0
    public var rtcConnectionState: String = "idle"
    public var lastDiagnosticSummary: String = ""
    public private(set) var lastGatewayCommand: DeviceCommandTypeWire?
    private var pendingGatewayCommand: DeviceCommandWire?
    public private(set) var gatewayCommandMessage: String?
    public var gatewayCommandPending: Bool { pendingGatewayCommand != nil }
    public var canControlGateway: Bool { serverConnected && androidOnline && !isDemoMode }
    public var pairingBannerMessage: String?
    public var isDemoMode: Bool = false {
        didSet {
            if oldValue != isDemoMode {
                resetSMSNavigation()
                simPreferences = isDemoMode ? SIMPreferences() : .load()
                clearGatewayStatus()
            }
            if oldValue && !isDemoMode { callShieldPolicy = LocalBridgeStore.shared.loadCallShieldPolicy() }
        }
    }
    public var latestAlerts: [SystemAlertWire] = []
    private var contactsVersion: Int = 0 {
        didSet { cachedThreadIndex = nil }
    }

    // Calls, SMS, Shield & Navigation
    public var selectedTab: BridgeTab = .dialer {
        didSet {
            if selectedTab == .shield {
                unreadInterceptCount = 0
            }
        }
    }
    public var callShieldPolicy: CallShieldPolicyWire = .defaultPolicy()
    public var unreadInterceptCount: Int = 0
    var pendingSMS: SMSDestination?
    var smsDrafts: [String: SMSDraft] = [:]

    private(set) var smsSession = UUID()

    private func resetSMSNavigation() {
        pendingSMS = nil
        smsDrafts.removeAll()
        smsSearchQuery = ""
        smsSession = UUID()
    }

    func openSMS(to number: String, subID: Int32?, compose: Bool = false) {
        let peer = PhoneNumberNormalizer.normalize(number)
        guard !peer.isEmpty else { return }
        if compose {
            smsDrafts[peer]?.subID = subID
            smsDrafts[peer]?.recipient = number
        }
        pendingSMS = SMSDestination(peer: peer, subID: subID, composition: compose ? .init(recipient: number) : nil)
        selectedTab = .sms
    }

    func performContactAction(_ action: ContactGatewayAction) {
        guard canControlGateway else {
            pairingBannerMessage = "网关未连接，请稍后重试"
            return
        }
        guard action.isAvailable(in: sims) else {
            pairingBannerMessage = "所选 SIM 卡不可用，请重新选卡"
            return
        }
        let line = action.line
        switch action.purpose {
        case .call:
            guard !callUIManager.hasActiveCall else {
                pairingBannerMessage = "已有通话正在进行"
                return
            }
            placeCall(to: action.number, subID: line.id)
        case .sms:
            rememberLine(.sms, subID: line.id, slot: line.slot)
            openSMS(to: action.number, subID: line.id, compose: true)
        }
    }

    private(set) var simPreferences = SIMPreferences.load()
    public private(set) var selectedDialSubID: Int32?
    private var pendingHistorySubID: Int32?
    @ObservationIgnored private let simHintLock = NSLock()
    @ObservationIgnored nonisolated(unsafe) private var cachedOutgoingSimHint: (subID: Int32, slotIndex: Int32?, simLabel: String)?
    public var activeCall: ActiveCallSession?
    public var recentCalls: [CallLogEntryWire] = []
    private let qualityQueue = DispatchQueue(label: "com.cellbridge.quality", qos: .utility)

    // Receipt time on a single clock keeps the two phones' charts aligned even
    // when device wall clocks differ. Never replay diagnostics across calls.
    private func recordQuality(_ sample: CallQuality) {
        guard let session = callUIManager.session(for: sample.call_id), !session.isOnHold else { return }
        var stamped = sample
        // Remote metrics carry the capture phase. A delayed packet may arrive
        // after a transition; do not relabel it using the iPhone's current state.
        if sample.source == "ios" || sample.source == "ios_audio" {
            stamped.phase = CallQualityPhase.local(session.state)?.rawValue
        }
        stamped.stampReceipt()
        qualityQueue.async { [stamped] in
            LocalBridgeStore.shared.saveCallQuality(stamped)
        }
    }

    func qualityHistory(for callID: String, since: Int64) async -> [CallQuality] {
        await withCheckedContinuation { continuation in
            qualityQueue.async {
                continuation.resume(returning: LocalBridgeStore.shared.callQualityHistory(callID: callID, since: since))
            }
        }
    }
    public var allMessages: [StoredSMSItem] = [] {
        didSet { cachedThreadIndex = nil }
    }
    @ObservationIgnored private var cachedThreadIndex: SMSThreadIndex?
    public var smsSearchQuery: String = ""

    // Push tokens
    private var voipTokenHex: String = ""
    private var alertTokenHex: String = ""

    public let callUIManager: CallUIManager
    public let voipPushManager: VoIPPushManager
    public let webRTCClient: WebRTCClient
    public let wsClient: BridgeWebSocketClient

    private init() {
        let callMgr = CallUIManager()
        let voipMgr = VoIPPushManager(callUIManager: callMgr)
        let rtc = WebRTCClient()
        let ws = BridgeWebSocketClient()

        self.callUIManager = callMgr
        self.voipPushManager = voipMgr
        self.webRTCClient = rtc
        self.wsClient = ws

        callMgr.delegate = self
        rtc.delegate = self
        rtc.onQuality = { [weak self] sample in self?.recordQuality(sample) }

        callMgr.onSessionUpdated = { [weak self] session in
            Task { @MainActor in
                self?.activeCall = session
            }
        }

        callMgr.onCallEndedLog = { [weak self] entry in
            Task { @MainActor in
                LocalBridgeStore.shared.upsertCallLogs([entry], localEnd: true)
                self?.reloadCallsFromSQLite()
                if entry.direction == "outbound", entry.hangup_reason == .mediaFailure,
                   entry.answered_at_ms?.value == 0 {
                    self?.pairingBannerMessage = "通话音频初始化失败，请重试"
                }
            }
        }

        callMgr.defaultOutgoingSimProvider = { [weak self] in
            guard let self else { return nil }
            self.simHintLock.lock()
            defer { self.simHintLock.unlock() }
            return self.cachedOutgoingSimHint
        }

        voipMgr.onVoIPTokenUpdated = { [weak self] hex in
            Task { @MainActor in
                self?.voipTokenHex = hex
                self?.sendPushTokenRegistration()
            }
        }

        voipMgr.onWakeupFromVoIPPush = { [weak self] _, _ in
            Task { @MainActor in
                self?.wsClient.ensureConnectedNow()
            }
        }

        APNsPushManager.shared.onAlertTokenUpdated = { [weak self] hex in
            self?.alertTokenHex = hex
            self?.sendPushTokenRegistration()
        }

        APNsPushManager.shared.onForegroundNotificationArrived = { [weak self] in
            self?.reloadMessagesFromSQLite()
        }

        APNsPushManager.shared.onNotificationTappedForThread = { [weak self] sender, subID in
            guard let self else { return }
            self.reloadMessagesFromSQLite()
            self.openSMS(to: sender, subID: subID)
        }

        APNsPushManager.shared.onQuickReplySubmitted = { [weak self] recipient, subID, body in
            guard let self else { return }
            await self.sendSMSAndAwaitFlush(to: recipient, body: body, subID: subID)
        }

        ws.onConnectionStateChanged = { [weak self] connected in
            Task { @MainActor in
                guard self?.isDemoMode != true else { return }
                self?.serverConnected = connected
                if !connected {
                    self?.signalingRttMs = nil
                } else {
                    self?.sendPushTokenRegistration()
                    self?.flushDurableQueuedOutboundSMS()
                }
            }
        }

        ws.onPingRTTUpdated = { [weak self] rtt in
            Task { @MainActor in
                self?.signalingRttMs = rtt
            }
        }

        ws.isCallActiveProvider = { [weak callMgr] in
            callMgr?.hasActiveCall ?? false
        }
        ws.isCallSignalCurrent = { [weak callMgr, weak rtc] frame, id in
            guard let call = callMgr?.session(for: id) else { return false }
            if frame.call_dial != nil { return call.isOutgoing && call.connectedAt == nil }
            if let hold = frame.call_hold { return call.isOnHold == (hold.on_hold ?? false) }
            if let offer = frame.rtc_sdp, offer.sdp_type == .offer {
                return rtc?.isPendingOffer(offer) == true
            }
            return true
        }

        ws.onActiveNodeUpdated = { [weak self] label in
            Task { @MainActor in
                self?.activeServerNodeLabel = label
            }
        }

        ws.onEnvelope = { [weak self] env in
            Task { @MainActor in
                self?.handleIncomingEnvelope(env)
            }
        }

        ContactResolver.shared.onContactsUpdated = { [weak self] in
            Task { @MainActor in
                self?.notifyContactsReloaded()
                self?.refreshSyncedContactHashesIfNeeded()
            }
        }

        self.callShieldPolicy = LocalBridgeStore.shared.loadCallShieldPolicy()
        refreshDialSelection()
        reloadMessagesFromSQLite()
        reloadCallsFromSQLite()
    }

    public func bootstrap() {
        ingestStagedProvisionFileIfPresent()
        APNsPushManager.shared.configureCategoriesAndRequestPermission()
        ContactResolver.shared.requestAccessAndReload { [weak self] in
            Task { @MainActor in
                self?.contactsVersion &+= 1
            }
        }
        reloadMessagesFromSQLite()
        reloadCallsFromSQLite()
        wsClient.start()
    }

    private func ingestStagedProvisionFileIfPresent() {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let provURL = docs.appendingPathComponent("ios-provision.json")
        guard FileManager.default.fileExists(atPath: provURL.path),
              let raw = try? String(contentsOf: provURL, encoding: .utf8) else {
            return
        }
        let parsed = SharedKeychain.parseProvisioningPayload(raw)
        if parsed.hasAnyField {
            SharedKeychain.applyProvisioningBundle(parsed)
            isDemoMode = false
        }
        try? FileManager.default.removeItem(at: provURL)
    }

    public func reloadMessagesFromSQLite() {
        guard !isDemoMode else { return }
        self.allMessages = LocalBridgeStore.shared.loadAllMessages()
        APNsPushManager.shared.refreshSMSBadge()
    }

    public func reloadCallsFromSQLite() {
        self.recentCalls = LocalBridgeStore.shared.loadRecentCalls()
    }

    public var interceptedCalls: [CallLogEntryWire] {
        recentCalls.filter(\.isIntercepted)
    }

    public var todayInterceptedCount: Int {
        let cal = Calendar.current
        let now = Date()
        return interceptedCalls.filter { item in
            guard let ms = item.started_at_ms?.value, ms > 0 else { return false }
            return cal.isDate(Date(timeIntervalSince1970: Double(ms) / 1000.0), inSameDayAs: now)
        }.count
    }

    // MARK: - Cross-ROM Call Shield Controls

    public func updateCallShieldPolicy(_ mutate: (inout CallShieldPolicyWire) -> Void) {
        var next = callShieldPolicy
        mutate(&next)
        if !isDemoMode, next.enabled == true {
            next.contact_hashes = ContactResolver.shared.allIndexedContactHashes()
        }
        next.updated_at_ms = ProtoInt64(Int64(Date().timeIntervalSince1970 * 1000))
        callShieldPolicy = next
        if !isDemoMode {
            LocalBridgeStore.shared.saveCallShieldPolicy(next)
            var env = BridgeEnvelope(type: "shield.policy_update")
            env.call_shield_policy = next
            wsClient.send(env, queueIfOffline: true)
        }
    }

    /// Pausing the shield must not change individual SIM or cloud preferences.
    public func setOneTapSmartShield(enabled: Bool) {
        updateCallShieldPolicy { $0.enabled = enabled }
    }

    public func addRemoteShieldFeedURL(_ rawURL: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://") else {
            pairingBannerMessage = "请输入以 https:// 或 http:// 开头的规则订阅地址"
            return
        }
        updateCallShieldPolicy { pol in
            pol.enabled = true
            pol.cloud_lookup_enabled = true
            var urls = pol.remote_feed_urls ?? []
            if !urls.contains(trimmed) {
                urls.append(trimmed)
            }
            pol.remote_feed_urls = urls
        }
        pairingBannerMessage = "已添加订阅源"
    }

    public func removeRemoteShieldFeedURL(_ url: String) {
        updateCallShieldPolicy { pol in
            pol.remote_feed_urls = (pol.remote_feed_urls ?? []).filter { $0 != url }
        }
    }

    public func triggerRemoteShieldFeedRefresh() {
        var next = callShieldPolicy
        next.updated_at_ms = ProtoInt64(Int64(Date().timeIntervalSince1970 * 1000))
        callShieldPolicy = next
        if !isDemoMode {
            LocalBridgeStore.shared.saveCallShieldPolicy(next)
            var env = BridgeEnvelope(type: "shield.feed_refresh")
            env.call_shield_policy = next
            wsClient.send(env, queueIfOffline: false)
        }
        pairingBannerMessage = "已请求更新订阅源"
    }

    public func addToWhitelist(_ rawNumber: String) {
        let cleaned = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let normKeys = Set(PhoneNumberNormalizer.matchKeys(for: cleaned))
        updateCallShieldPolicy { pol in
            var wl = pol.whitelist_numbers ?? []
            if !wl.contains(where: { !normKeys.isDisjoint(with: PhoneNumberNormalizer.matchKeys(for: $0)) }) {
                wl.insert(cleaned, at: 0)
            }
            pol.whitelist_numbers = wl
            pol.blacklist_numbers = (pol.blacklist_numbers ?? []).filter {
                normKeys.isDisjoint(with: PhoneNumberNormalizer.matchKeys(for: $0))
            }
        }
        pairingBannerMessage = "已将 \(cleaned) 加入白名单"
    }

    public func removeFromWhitelist(_ number: String) {
        updateCallShieldPolicy { pol in
            pol.whitelist_numbers = (pol.whitelist_numbers ?? []).filter { $0 != number }
        }
    }

    public func addToBlacklist(_ rawNumber: String) {
        let cleaned = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let normKeys = Set(PhoneNumberNormalizer.matchKeys(for: cleaned))
        updateCallShieldPolicy { pol in
            pol.enabled = true
            var bl = pol.blacklist_numbers ?? []
            if !bl.contains(where: { !normKeys.isDisjoint(with: PhoneNumberNormalizer.matchKeys(for: $0)) }) {
                bl.insert(cleaned, at: 0)
            }
            pol.blacklist_numbers = bl
            pol.whitelist_numbers = (pol.whitelist_numbers ?? []).filter {
                normKeys.isDisjoint(with: PhoneNumberNormalizer.matchKeys(for: $0))
            }
        }
        pairingBannerMessage = "已将 \(cleaned) 加入黑名单"
    }

    public func removeFromBlacklist(_ number: String) {
        updateCallShieldPolicy { pol in
            pol.blacklist_numbers = (pol.blacklist_numbers ?? []).filter { $0 != number }
        }
    }

    public func addBlockedPrefix(_ rawPrefix: String) {
        let cleaned = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "*", with: "")
            .filter { $0.isNumber || $0 == "+" }
        guard !cleaned.isEmpty else { return }
        updateCallShieldPolicy { pol in
            pol.enabled = true
            var prefs = pol.blocked_prefixes ?? []
            if !prefs.contains(cleaned) {
                prefs.insert(cleaned, at: 0)
            }
            pol.blocked_prefixes = prefs
        }
        pairingBannerMessage = "已添加自定义拦截号段 \(cleaned)*"
    }

    public func removeBlockedPrefix(_ prefix: String) {
        updateCallShieldPolicy { pol in
            pol.blocked_prefixes = (pol.blocked_prefixes ?? []).filter { $0 != prefix }
        }
    }

    private func refreshSyncedContactHashesIfNeeded() {
        guard !isDemoMode, callShieldPolicy.enabled == true else { return }
        let freshHashes = ContactResolver.shared.allIndexedContactHashes()
        guard !freshHashes.isEmpty, freshHashes != (callShieldPolicy.contact_hashes ?? []) else { return }
        updateCallShieldPolicy { _ in }
    }

    public func displayName(for rawNumber: String) -> String? {
        _ = contactsVersion
        return ContactResolver.shared.displayName(for: rawNumber)
    }

    public func notifyContactsReloaded() {
        contactsVersion &+= 1
    }

    private var threadIndex: SMSThreadIndex {
        // Register both SwiftUI observation dependencies even on cache hits.
        _ = allMessages
        _ = contactsVersion
        if let cachedThreadIndex { return cachedThreadIndex }
        let index = SMSThreadIndex(messages: allMessages, displayName: ContactResolver.shared.displayName(for:))
        cachedThreadIndex = index
        return index
    }

    public var threads: [SMSThreadSummary] { threadIndex.threads }

    public var filteredThreads: [SMSThreadSummary] { threadIndex.search(smsSearchQuery) }
    var verificationThreads: [SMSThreadSummary] { threadIndex.search(smsSearchQuery, codesOnly: true) }

    public func messages(for peerNumber: String) -> [StoredSMSItem] {
        threadIndex.messages(for: peerNumber)
    }

    public func markThreadRead(_ peerNumber: String) {
        if isDemoMode {
            for index in allMessages.indices where allMessages[index].peerNumber == peerNumber {
                allMessages[index].isRead = true
            }
            return
        }
        let read = LocalBridgeStore.shared.markConversationRead(peerNumber: peerNumber)
        APNsPushManager.shared.removeDeliveredSMS(read)
        reloadMessagesFromSQLite()
    }

    func markThreadUnread(_ peerNumber: String) {
        if isDemoMode {
            if let index = allMessages.lastIndex(where: { $0.peerNumber == peerNumber && $0.direction == "inbound" }) {
                allMessages[index].isRead = false
            }
            return
        }
        LocalBridgeStore.shared.markConversationUnread(peerNumber: peerNumber)
        reloadMessagesFromSQLite()
    }

    public func markAllThreadsRead() {
        if isDemoMode {
            for index in allMessages.indices { allMessages[index].isRead = true }
            return
        }
        let read = LocalBridgeStore.shared.markAllInboundRead()
        APNsPushManager.shared.removeDeliveredSMS(read)
        reloadMessagesFromSQLite()
    }

    public func deleteThread(_ peerNumber: String) {
        smsDrafts[peerNumber] = nil
        if isDemoMode {
            allMessages.removeAll { $0.peerNumber == peerNumber }
            return
        }
        let removed = LocalBridgeStore.shared.deleteConversation(peerNumber: peerNumber)
        APNsPushManager.shared.removeDeliveredSMS(removed)
        reloadMessagesFromSQLite()
    }

    public func deleteSingleMessage(msgId: String) {
        if isDemoMode {
            allMessages.removeAll { $0.msgId == msgId }
            return
        }
        let removed = LocalBridgeStore.shared.deleteMessage(msgId: msgId)
        APNsPushManager.shared.removeDeliveredSMS(removed)
        reloadMessagesFromSQLite()
    }

    @discardableResult
    public func retryFailedOutboundSMS(_ item: StoredSMSItem) -> Bool {
        guard item.direction == "outbound", item.deliveryStatus == .failed,
              allMessages.contains(where: { $0.msgId == item.msgId && $0.deliveryStatus == .failed }),
              sendSMS(to: item.recipient, body: item.body, subID: item.subId) else { return false }
        deleteSingleMessage(msgId: item.msgId)
        return true
    }

    public func handlePairingDeepLink(_ url: URL) {
        guard !callUIManager.hasActiveCall else {
            pairingBannerMessage = "请在通话结束后重新打开配对链接"
            return
        }
        let raw = url.absoluteString
        if raw.lowercased().hasPrefix("cellbridge://enroll"),
           let desc = SharedKeychain.parseEnrollmentDescriptor(serverOrLink: raw) {
            Task { @MainActor in
                do {
                    _ = try await SharedKeychain.enrollWithServer(desc)
                    self.isDemoMode = false
                    self.wsClient.reconnectWithUpdatedCredentials()
                    self.pairingBannerMessage = "已完成一键配对并签发专属 JWT 与 Root CA，正在连接..."
                } catch {
                    self.pairingBannerMessage = "配对失败：\(error.localizedDescription)"
                }
            }
            return
        }

        let parsed = SharedKeychain.parseProvisioningPayload(raw)
        guard parsed.hasAnyField else { return }
        isDemoMode = false
        SharedKeychain.applyProvisioningBundle(parsed)
        wsClient.reconnectWithUpdatedCredentials()
        pairingBannerMessage = "已完成一键配对并导入网关密钥/Root CA，正在重连..."
    }

    public func enrollWithPairingCode(serverOrLink: String, code: String) async throws {
        guard let desc = SharedKeychain.parseEnrollmentDescriptor(serverOrLink: serverOrLink, code: code) else {
            throw NSError(
                domain: "CellBridgeEnroll",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "请输入有效的服务器地址与配对码 (如 CB-XXXX-XXXX-XXXX-XXXX)"]
            )
        }
        _ = try await SharedKeychain.enrollWithServer(desc)
        isDemoMode = false
        wsClient.reconnectWithUpdatedCredentials()
        pairingBannerMessage = "配对成功！已自动锚定 Root CA 并连接自建中继"
    }

    /// Populates realistic offline preview data so new users and App Store Review can explore Dual-SIM & OTP features without live hardware.
    public func setDemoPreviewMode(_ enabled: Bool) {
        isDemoMode = enabled
        if !enabled {
            serverConnected = false
            clearGatewayStatus()
            reloadMessagesFromSQLite()
            reloadCallsFromSQLite()
            wsClient.start()
            return
        }

        clearGatewayStatus()
        wsClient.stop()
        let demoSnapJSON = """
        {
          "android_online": true,
          "latest_status": {
            "device_model": "Pixel 8 Pro (Demo)",
            "os_version": "Android 15 · Pixel UI · Tensor G3",
            "uptime_seconds": "345600",
            "baseband_heal_count": 0,
            "sims": [
              {
                "slot_index": 0,
                "sub_id": 1,
                "carrier_name": "中国移动",
                "phone_number": "138****8000",
                "network_type": "5G NR",
                "volte_registered": true,
                "signal_dbm": -82,
                "signal_level": 4,
                "in_service": true
              },
              {
                "slot_index": 1,
                "sub_id": 2,
                "carrier_name": "中国联通",
                "phone_number": "186****6600",
                "network_type": "5G NR",
                "volte_registered": true,
                "signal_dbm": -88,
                "signal_level": 4,
                "in_service": true
              }
            ],
            "battery": {
              "level_percent": 50,
              "temperature_c": 31.5,
              "is_charging": false,
              "charge_bypass_active": true,
              "charge_limit_enabled": true,
              "chg_node_path": "Google Pixel Charger: /sys/devices/platform/soc/soc:google,charger/charge_disable"
            },
            "audio": {
              "active_strategy": "MODE_CALL_REDIRECT",
              "sample_rate_hz": 48000,
              "frame_ms": 20,
              "aec_disabled": true,
              "call_audio_active": false
            }
          }
        }
        """
        if let snap = try? JSONDecoder().decode(SyncSnapshotWire.self, from: Data(demoSnapJSON.utf8)),
           let st = snap.latest_status {
            serverConnected = true
            signalingRttMs = 16
            androidOnline = true
            applySimStatus(st)
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        allMessages = [
            StoredSMSItem(
                msgId: "demo-sms-1",
                direction: "inbound",
                subId: 1,
                slotIndex: 0,
                simLabel: "SIM1 中国移动",
                peerNumber: "95555",
                body: "【招商银行】您的登录验证码是 839204，5分钟内有效，请勿泄露。",
                deliveryStatus: .delivered,
                extractedOtp: "839204",
                timestampMs: nowMs - 120_000,
                isRead: false
            ),
            StoredSMSItem(
                msgId: "demo-sms-2",
                direction: "inbound",
                subId: 2,
                slotIndex: 1,
                simLabel: "SIM2 中国联通",
                peerNumber: "10010",
                body: "尊敬的客户，您本月5G套餐剩余流量 48.5GB。",
                deliveryStatus: .delivered,
                extractedOtp: nil,
                timestampMs: nowMs - 60_000,
                isRead: true
            )
        ]
        recentCalls = [
            CallLogEntryWire(
                call_id: "demo-call-1",
                direction: "inbound",
                sub_id: 1,
                slot_index: 0,
                sim_label: "SIM1 中国移动",
                remote_number: "10086",
                final_state: .ended,
                hangup_reason: .normalClearing,
                started_at_ms: ProtoInt64(nowMs - 600_000),
                answered_at_ms: ProtoInt64(nowMs - 596_000),
                ended_at_ms: ProtoInt64(nowMs - 540_000)
            ),
            CallLogEntryWire(
                call_id: "demo-intercept-1",
                direction: "inbound",
                sub_id: 2,
                slot_index: 1,
                sim_label: "SIM2 中国联通",
                remote_number: "95213488",
                final_state: .ended,
                hangup_reason: .spamIntercepted,
                started_at_ms: ProtoInt64(nowMs - 180_000),
                answered_at_ms: ProtoInt64(0),
                ended_at_ms: ProtoInt64(nowMs - 180_000),
                intercept_rule: "MARKETING_95_400",
                intercept_detail: "营销/客服推销号段拦截 (95/400/1010)"
            ),
            CallLogEntryWire(
                call_id: "demo-intercept-2",
                direction: "inbound",
                sub_id: 1,
                slot_index: 0,
                sim_label: "SIM1 中国移动",
                remote_number: "17090123456",
                final_state: .ended,
                hangup_reason: .spamIntercepted,
                started_at_ms: ProtoInt64(nowMs - 45_000),
                answered_at_ms: ProtoInt64(0),
                ended_at_ms: ProtoInt64(nowMs - 45_000),
                intercept_rule: "VIRTUAL_CARRIER",
                intercept_detail: "虚拟运营商高频骚扰号段拦截"
            )
        ]
        callShieldPolicy = CallShieldPolicyWire(
            enabled: true,
            sim_rules: [
                .defaultRule(slotIndex: 0, subID: 1),
                .defaultRule(slotIndex: 1, subID: 2)
            ],
            whitelist_numbers: ["95555"],
            blacklist_numbers: ["4008009999"],
            blocked_prefixes: ["952"]
        )
    }

    private func clearGatewayStatus() {
        androidOnline = false
        gatewayModel = "Android 网关"
        gatewayOS = "—"
        gatewayUptimeSec = 0
        basebandHealCount = 0
        pendingGatewayCommand = nil
        lastGatewayCommand = nil
        gatewayCommandMessage = nil
        lastDiagnosticSummary = ""
        signalingRttMs = nil
        activeServerNodeLabel = ""
        sims = []
        pendingHistorySubID = nil
        refreshDialSelection()
        battery = nil
        audioTelemetry = nil
        latestAlerts = []
    }

    public func resetAllCredentialsAndLocalHistory() {
        isDemoMode = false
        simPreferences = SIMPreferences()
        simPreferences.save()
        clearGatewayStatus()
        wsClient.stop()
        resetSMSNavigation()
        SharedKeychain.clearAllCredentials()
        let removed = qualityQueue.sync { LocalBridgeStore.shared.clearAllLocalData() }
        APNsPushManager.shared.removeDeliveredSMS(removed)
        callShieldPolicy = .defaultPolicy()
        unreadInterceptCount = 0
        serverConnected = false
        reloadMessagesFromSQLite()
        reloadCallsFromSQLite()
        pairingBannerMessage = "已清除本机全部网关凭据、短信缓存与通话记录"
    }

    // MARK: - User Actions

    func selectDialLine(_ subID: Int32) {
        guard let line = SMSRouting.lines(sims).first(where: { $0.id == subID }) else {
            // Recents may request an unavailable line. Keep that intent visible
            // without replacing a valid saved default or dialing a different SIM.
            pendingHistorySubID = subID
            refreshDialSelection()
            return
        }
        rememberLine(.call, subID: subID, slot: line.slot)
    }

    func rememberLine(_ purpose: SIMPreferences.Purpose, subID: Int32, slot: Int?) {
        if purpose == .call { pendingHistorySubID = nil }
        simPreferences.select(purpose, subID: subID, slot: slot)
        if !isDemoMode { simPreferences.save() }
        refreshDialSelection()
    }

    public func placeCall(to number: String, subID: Int32? = nil) {
        let cleaned = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isDemoMode, !cleaned.isEmpty, !callUIManager.hasActiveCall else { return }
        guard let line = SMSRouting.lines(sims).first(where: { $0.id == (subID ?? selectedDialSubID) }) else {
            pairingBannerMessage = sims.isEmpty ? "等待网关同步 SIM 卡" : "所选 SIM 卡不可用，请重新选卡"
            return
        }
        _ = callUIManager.startOutgoingCall(calleeNumber: cleaned, subID: line.id, simLabel: line.displayLabel,
                                            slotIndex: line.slotIndex)
    }

    public func sendDTMF(_ digit: String) {
        guard let call = activeCall else { return }
        sendDTMF(digit, for: call)
    }

    private func sendDTMF(_ digit: String, for call: ActiveCallSession) {
        var env = BridgeEnvelope(type: "call.dtmf")
        env.call_dtmf = CallDtmfWire(call_id: call.callID, digit: digit, duration_ms: 160)
        wsClient.send(env)
    }

    @discardableResult
    public func sendSMS(to recipient: String, body: String, subID: Int32? = nil) -> Bool {
        guard let env = prepareOutboundSMS(to: recipient, body: body, subID: subID) else { return false }
        if !isDemoMode { wsClient.send(env, queueIfOffline: true) }
        return true
    }

    public func sendSMSAndAwaitFlush(to recipient: String, body: String, subID: Int32? = nil) async {
        // A notification can wake a cold app before the first gateway snapshot.
        guard !isDemoMode,
              let env = prepareOutboundSMS(to: recipient, body: body, subID: subID, fromNotification: true) else { return }
        _ = await wsClient.sendAndWait(env, timeoutSeconds: 12.0)
    }

    private func prepareOutboundSMS(to recipient: String, body: String, subID: Int32?,
                                    fromNotification: Bool = false) -> BridgeEnvelope? {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let peer = SMSRouting.recipient(recipient), !text.isEmpty else { return nil }
        guard let chosenSub = simPreferences.smsID(requested: subID) ?? selectedDialSubID,
              chosenSub >= 0 else { return nil }
        let line = SMSRouting.lines(sims).first { $0.id == chosenSub }
        // Never silently reroute an unavailable subscription to the first SIM.
        guard line != nil || (fromNotification && sims.isEmpty && subID != nil) else { return nil }
        let previous = line == nil ? messages(for: peer).last { $0.subId == chosenSub } : nil
        let slot = line?.slotIndex ?? previous?.slotIndex ?? -1
        let label = line?.displayLabel ?? previous?.simLabel ?? "SIM"
        let msgID = UUID().uuidString.lowercased()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        if isDemoMode {
            allMessages.append(StoredSMSItem(
                msgId: msgID, direction: "outbound", subId: chosenSub, slotIndex: slot,
                simLabel: label, peerNumber: PhoneNumberNormalizer.normalize(peer), body: text,
                deliveryStatus: .delivered, extractedOtp: nil, timestampMs: nowMs, isRead: true
            ))
        } else {
            guard LocalBridgeStore.shared.insertOutboundSMS(
                msgId: msgID, subId: chosenSub, slotIndex: slot, simLabel: label,
                recipient: peer, body: text, timestampMs: nowMs
            ) else { return nil }
            reloadMessagesFromSQLite()
        }
        rememberLine(.sms, subID: chosenSub, slot: slot >= 0 ? Int(slot) + 1 : nil)
        var env = BridgeEnvelope(type: "sms.outbound")
        env.sms_outbound = SmsOutboundWire(msg_id: msgID, sub_id: chosenSub, recipient: peer, body: text)
        return env
    }

    private func flushDurableQueuedOutboundSMS() {
        let pending = LocalBridgeStore.shared.loadQueuedOutboundSMS(limit: 50)
        for item in pending {
            var env = BridgeEnvelope(type: "sms.outbound")
            env.sms_outbound = SmsOutboundWire(
                msg_id: item.msgId,
                sub_id: item.subId,
                recipient: item.recipient,
                body: item.body
            )
            wsClient.send(env)
        }
    }

    public func triggerRemoteCommand(_ type: DeviceCommandTypeWire, boolArg: Bool? = nil, strArg: String? = nil) {
        guard canControlGateway, !gatewayCommandPending else { return }
        if type != .forceSyncStatus && type != .setChargeLimit && callUIManager.hasActiveCall { return }
        let command = DeviceCommandWire(command_type: type, bool_arg: boolArg, str_arg: strArg)
        pendingGatewayCommand = command
        lastGatewayCommand = type
        gatewayCommandMessage = nil
        var env = BridgeEnvelope(type: "device.command")
        env.device_command = command
        // Never replay a maintenance command (especially airplane mode) on a later connection.
        wsClient.send(env)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, self.pendingGatewayCommand?.command_id == command.command_id else { return }
            self.pendingGatewayCommand = nil
            self.gatewayCommandMessage = "未收到网关响应，请刷新状态确认"
        }
    }

    public func setNodeSelection(_ selection: SharedKeychain.NodeSelection) {
        guard !callUIManager.hasActiveCall, selection != SharedKeychain.nodeSelection else { return }
        SharedKeychain.nodeSelection = selection
        activeServerNodeLabel = ""
        wsClient.reconnectWithUpdatedCredentials()
    }

    public func saveSettingsAndReconnect(
        wssURL: String,
        secondaryWSSURL: String = SharedKeychain.secondaryServerWSSURL,
        jwt: String,
        aesKeyB64: String,
        rootCAPEM: String = SharedKeychain.serverRootCAPEM,
        uiMode: CallUIModePreference,
        nodeSelection: SharedKeychain.NodeSelection = SharedKeychain.nodeSelection
    ) {
        guard !callUIManager.hasActiveCall else { return }
        SharedKeychain.serverWSSURL = wssURL
        SharedKeychain.secondaryServerWSSURL = secondaryWSSURL
        SharedKeychain.nodeSelection = nodeSelection
        activeServerNodeLabel = ""
        SharedKeychain.iosSignedJWT = jwt
        SharedKeychain.smsAESKeyBase64 = aesKeyB64
        SharedKeychain.serverRootCAPEM = rootCAPEM
        callUIManager.updateModePreference(uiMode)
        wsClient.reconnectWithUpdatedCredentials()
    }

    // MARK: - CallUIManagerDelegate

    nonisolated public func callUIManagerDidAcceptIncomingCall(_ session: ActiveCallSession) {
        Task { @MainActor [weak self] in
            guard let self, self.callUIManager.session(for: session.callID) != nil else { return }
            if let offer = session.pendingSDPOffer, !offer.isEmpty {
                self.webRTCClient.acceptRemoteOfferAndCreateAnswer(callID: session.callID, offerSDP: offer) { [weak self] answerSDP in
                    guard let self else { return }
                    var env = BridgeEnvelope(type: "call.answer")
                    env.call_answer = CallAnswerWire(call_id: session.callID, sdp_answer: answerSDP)
                    Task { @MainActor in
                        guard self.webRTCClient.isCurrentCall(session.callID) else { return }
                        self.wsClient.send(env, queueIfOffline: true)
                    }
                }
            } else {
                var env = BridgeEnvelope(type: "call.answer")
                env.call_answer = CallAnswerWire(call_id: session.callID, sdp_answer: nil)
                self.wsClient.send(env, queueIfOffline: true)
            }
        }
    }

    nonisolated public func callUIManagerDidRejectOrHangupCall(_ session: ActiveCallSession, wasAnswered: Bool) {
        Task { @MainActor in
            webRTCClient.close(callID: session.callID)
            if wasAnswered || session.isOutgoing {
                var env = BridgeEnvelope(type: "call.hangup")
                env.call_hangup = CallHangupWire(call_id: session.callID, reason: .iosHangup)
                wsClient.send(env, queueIfOffline: true)
            } else {
                var env = BridgeEnvelope(type: "call.reject")
                env.call_reject = CallRejectWire(call_id: session.callID, reason: .iosRejected)
                wsClient.send(env, queueIfOffline: true)
            }
        }
    }

    nonisolated public func callUIManagerDidStartOutgoingCall(_ session: ActiveCallSession) {
        Task { @MainActor [weak self] in
            // The UI's activeCall snapshot is updated asynchronously. Query the manager directly.
            guard let self, self.callUIManager.hasOutgoingCall(session.callID) else { return }
            let line = SMSRouting.lines(self.sims).first { $0.id == session.subID }
            self.rememberLine(.call, subID: session.subID, slot: line?.slot)
            self.wsClient.ensureConnectedNow()
            self.webRTCClient.createOffer(callID: session.callID) { [weak self] offerSDP in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.callUIManager.hasOutgoingCall(session.callID) else {
                        self.webRTCClient.close(callID: session.callID)
                        return
                    }
                    guard let offerSDP, !offerSDP.isEmpty, self.webRTCClient.isCurrentCall(session.callID) else {
                        NSLog("AirCallAudio outgoingOffer=failed")
                        self.webRTCClient.close(callID: session.callID)
                        self.callUIManager.handleRemoteHangup(callID: session.callID, reason: .mediaFailure)
                        return
                    }
                    // Mute may have been requested while CallKit was still starting.
                    if let current = self.callUIManager.session(for: session.callID) {
                        self.webRTCClient.setMuted(current.isMuted, onHold: current.isOnHold, callID: current.callID)
                    }
                    var env = BridgeEnvelope(type: "call.dial")
                    env.call_dial = CallDialWire(
                        call_id: session.callID,
                        sub_id: session.subID,
                        callee_number: session.remoteNumber,
                        sdp_offer: offerSDP
                    )
                    self.wsClient.send(env, queueIfOffline: true)
                }
            }
        }
    }

    nonisolated public func callUIManagerDidToggleMute(_ muted: Bool, for session: ActiveCallSession) {
        Task { @MainActor in
            webRTCClient.setMuted(muted, onHold: session.isOnHold, callID: session.callID)
        }
    }

    nonisolated public func callUIManagerDidToggleHold(_ onHold: Bool, for session: ActiveCallSession) {
        Task { @MainActor in
            webRTCClient.setMuted(session.isMuted, onHold: onHold, callID: session.callID)
            var env = BridgeEnvelope(type: "call.hold")
            env.call_hold = CallHoldWire(call_id: session.callID, on_hold: onHold)
            wsClient.send(env, queueIfOffline: true)
        }
    }

    nonisolated public func callUIManagerDidSendDTMF(_ digits: String, for session: ActiveCallSession) {
        Task { @MainActor in
            for ch in digits {
                sendDTMF(String(ch), for: session)
            }
        }
    }

    // MARK: - WebRTCClientDelegate

    nonisolated public func webRTCClient(_ client: WebRTCClient, didGenerateLocalCandidate candidate: RtcIceWire) {
        Task { @MainActor in
            guard client.isCurrentCall(candidate.call_id) else { return }
            var env = BridgeEnvelope(type: "rtc.ice")
            env.rtc_ice = candidate
            wsClient.send(env)
        }
    }

    nonisolated public func webRTCClient(_ client: WebRTCClient, didGenerateLocalSDP sdp: RtcSdpWire) {
        Task { @MainActor in
            guard client.isCurrentCall(sdp.call_id) else { return }
            var env = BridgeEnvelope(type: "rtc.sdp")
            env.rtc_sdp = sdp
            // Queue ICE-Restart offers if WebSocket is concurrently transitioning Wi-Fi <-> 5G!
            wsClient.send(env, queueIfOffline: sdp.ice_restart == true)
        }
    }

    nonisolated public func webRTCClient(_ client: WebRTCClient, didChangeConnectionState state: String) {
        Task { @MainActor in
            self.rtcConnectionState = state
        }
    }

    // MARK: - Envelope Processing

    private static func detectAPNsSandboxEnvironment() -> Bool {
        // Inspect embedded.mobileprovision at runtime so Release builds signed with an Apple Development
        // certificate (`aps-environment = development`) accurately register `sandbox = true`!
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let raw = try? Data(contentsOf: url),
           let latin1 = String(data: raw, encoding: .isoLatin1) {
            if latin1.contains("<key>aps-environment</key>") {
                if let range = latin1.range(of: "<key>aps-environment</key>") {
                    let tail = String(latin1[range.upperBound...].prefix(120))
                    if tail.contains("<string>development</string>") {
                        return true
                    }
                    if tail.contains("<string>production</string>") {
                        return false
                    }
                }
            }
        }
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    private func sendPushTokenRegistration() {
        guard !voipTokenHex.isEmpty || !alertTokenHex.isEmpty else { return }
        var env = BridgeEnvelope(type: "push.register")
        let isSandbox = Self.detectAPNsSandboxEnvironment()
        env.push_token_register = PushTokenRegisterWire(
            voip_push_token: voipTokenHex,
            alert_push_token: alertTokenHex,
            bundle_id: Bundle.main.bundleIdentifier ?? "com.cellbridge.ios",
            call_ui_mode: callUIManager.wireModeIdentifier,
            sandbox: isSandbox
        )
        wsClient.send(env)
    }

    private func handleIncomingEnvelope(_ env: BridgeEnvelope) {
        if let quality = env.call_quality {
            if env.sender_role == .server, env.type == "call.quality",
               ["android", "relay_ios", "relay_android"].contains(quality.source) {
                recordQuality(quality)
            }
            return
        }
        if let snap = env.sync_snapshot {
            androidOnline = snap.android_online ?? false
            if let turn = snap.turn_credentials {
                webRTCClient.updateTurnCredentials(turn)
            }
            if let st = snap.latest_status {
                applySimStatus(st)
            }
            if let calls = snap.recent_calls {
                let prevIDs = Set(recentCalls.map(\.call_id))
                LocalBridgeStore.shared.upsertCallLogs(calls)
                reloadCallsFromSQLite()
                let fiveMinAgoMs = Int64(Date().timeIntervalSince1970 * 1000) - 5 * 60 * 1000
                if let freshMissed = calls.first(where: {
                    !prevIDs.contains($0.call_id)
                        && $0.direction == "inbound"
                        && !$0.isIntercepted
                        && ($0.hangup_reason == .remoteCancel || $0.hangup_reason == .parkingTimeout)
                        && (($0.ended_at_ms?.value ?? 0) >= fiveMinAgoMs)
                }) {
                    let caller = freshMissed.remote_number ?? "未知号码"
                    let name = displayName(for: caller) ?? caller
                    let sim = freshMissed.sim_label ?? "SIM"
                    let region = PhoneRegion.label(for: caller).map { " · \($0)" } ?? ""
                    pairingBannerMessage = "未接来电：[\(sim)] \(name)\(region)"
                }
            }
            if let shieldPol = snap.call_shield_policy {
                callShieldPolicy = shieldPol
                LocalBridgeStore.shared.saveCallShieldPolicy(shieldPol)
            }
            if let unreadList = snap.unread_sms, !unreadList.isEmpty {
                for sms in unreadList { ingestInboundSMS(sms) }
                reloadMessagesFromSQLite()
            }
            if let serverCall = snap.active_call {
                if serverCall.state == .parkingForIOS || serverCall.state == .iosRinging {
                    if let localCall = activeCall, localCall.callID != serverCall.call_id {
                        webRTCClient.close(callID: localCall.callID)
                        callUIManager.handleRemoteHangup(
                            callID: localCall.callID,
                            reason: localCall.connectedAt != nil ? .remoteHangup : .remoteCancel
                        )
                    }
                    callUIManager.reportIncomingCallSynchronously(
                        callID: serverCall.call_id,
                        callerNumber: serverCall.remote_number ?? "未知号码",
                        callerName: nil,
                        simLabel: serverCall.sim_label,
                        subID: serverCall.sub_id,
                        slotIndex: serverCall.slot_index,
                        sdpOffer: serverCall.pending_sdp_offer,
                        completion: {}
                    )
                } else if let localCall = activeCall {
                    if localCall.callID == serverCall.call_id, let st = serverCall.state {
                        callUIManager.handleRemoteCallStateChanged(
                            callID: serverCall.call_id, state: st, subID: serverCall.sub_id,
                            slotIndex: serverCall.slot_index, simLabel: serverCall.sim_label
                        )
                        if st == .holding || st == .active {
                            webRTCClient.setMuted(localCall.isMuted, onHold: st == .holding, callID: localCall.callID)
                        }
                    } else if localCall.callID != serverCall.call_id {
                        webRTCClient.close(callID: localCall.callID)
                        callUIManager.handleRemoteHangup(
                            callID: localCall.callID,
                            reason: localCall.connectedAt != nil ? .remoteHangup : .remoteCancel
                        )
                    }
                }
            } else if let localCall = activeCall {
                // Authoritative snapshot says there is NO active call on the server!
                // Preserve brand-new outgoing calls (<10s old) whose queued `call.dial` is flushing right now;
                // otherwise reconcile both ghost ringing calls and orphaned disconnect-dropped active calls.
                let isBrandNewQueuedDial = localCall.isOutgoing
                    && localCall.connectedAt == nil
                    && Date().timeIntervalSince(localCall.startedAt) < 10.0
                if !isBrandNewQueuedDial {
                    webRTCClient.close(callID: localCall.callID)
                    callUIManager.handleRemoteHangup(
                        callID: localCall.callID,
                        reason: localCall.connectedAt != nil ? .remoteHangup : .remoteCancel
                    )
                }
            }
        }

        if let turn = env.turn_credentials {
            webRTCClient.updateTurnCredentials(turn)
        }

        if let st = env.sim_status_sync {
            androidOnline = true
            applySimStatus(st)
        }

        if let ringing = env.call_inbound_ringing {
            callUIManager.reportIncomingCallSynchronously(
                callID: ringing.call_id,
                callerNumber: ringing.caller_number,
                callerName: ringing.caller_name,
                simLabel: ringing.sim_label,
                subID: ringing.sub_id,
                slotIndex: ringing.slot_index,
                sdpOffer: ringing.sdp_offer,
                completion: {}
            )
        }

        if let changed = env.call_state_changed, let st = changed.state {
            callUIManager.handleRemoteCallStateChanged(
                callID: changed.call_id, state: st, subID: changed.sub_id,
                slotIndex: changed.slot_index, simLabel: changed.sim_label
            )
            if st == .holding || st == .active {
                if let current = callUIManager.session(for: changed.call_id) {
                    webRTCClient.setMuted(current.isMuted, onHold: st == .holding, callID: changed.call_id)
                }
            }
        }

        if let hold = env.call_hold {
            let held = hold.on_hold ?? false
            callUIManager.handleRemoteCallHold(callID: hold.call_id, onHold: held)
            if let current = callUIManager.session(for: hold.call_id) {
                webRTCClient.setMuted(current.isMuted, onHold: held, callID: hold.call_id)
            }
        }

        if let hangup = env.call_hangup {
            callUIManager.handleRemoteHangup(
                callID: hangup.call_id,
                reason: hangup.reason ?? .remoteHangup
            )
            webRTCClient.close(callID: hangup.call_id)
        }

        if let sdp = env.rtc_sdp {
            switch sdp.sdp_type {
            case .offer:
                guard callUIManager.session(for: sdp.call_id) != nil else { return }
                webRTCClient.acceptRemoteOfferAndCreateAnswer(callID: sdp.call_id, offerSDP: sdp.sdp) { [weak self] ans in
                    guard let self, let ans else { return }
                    var reply = BridgeEnvelope(type: "rtc.sdp")
                    reply.rtc_sdp = RtcSdpWire(call_id: sdp.call_id, sdp_type: .answer, sdp: ans)
                    Task { @MainActor in
                        guard self.webRTCClient.isCurrentCall(sdp.call_id) else { return }
                        self.wsClient.send(reply)
                    }
                }
            case .answer:
                webRTCClient.acceptRemoteAnswer(callID: sdp.call_id, answerSDP: sdp.sdp)
            default:
                break
            }
        }

        if let ice = env.rtc_ice {
            webRTCClient.addRemoteCandidate(ice)
        }

        if let inboundSMS = env.sms_inbound {
            ingestInboundSMS(inboundSMS)
            reloadMessagesFromSQLite()
        }

        if let mirroredOut = env.sms_outbound, !mirroredOut.msg_id.isEmpty, !allMessages.contains(where: { $0.msgId == mirroredOut.msg_id }) {
            let chosenSub = mirroredOut.sub_id
            let line = SMSRouting.lines(sims).first { $0.id == chosenSub }
            LocalBridgeStore.shared.insertOutboundSMS(
                msgId: mirroredOut.msg_id,
                subId: chosenSub,
                slotIndex: line?.slotIndex ?? -1,
                simLabel: line?.displayLabel ?? "SIM",
                recipient: mirroredOut.recipient,
                body: mirroredOut.body,
                timestampMs: env.timestamp_ms?.value ?? Int64(Date().timeIntervalSince1970 * 1000)
            )
            reloadMessagesFromSQLite()
        }

        if let sendRes = env.sms_send_result, let status = sendRes.status {
            LocalBridgeStore.shared.updateDeliveryStatus(msgId: sendRes.msg_id, status: status)
            reloadMessagesFromSQLite()
        }

        if let result = env.device_command_result, let pending = pendingGatewayCommand,
           result.command_id == pending.command_id {
            pendingGatewayCommand = nil
            gatewayCommandMessage = result.message ?? (result.success == true ? "操作已完成" : "网关操作失败")
            if pending.command_type == .setChargeLimit && result.success == true {
                battery?.charge_limit_enabled = pending.bool_arg
            }
            if pending.command_type == .runAudioLoopbackTest {
                let metrics = (result.metrics ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" }
                lastDiagnosticSummary = ([result.message].compactMap { $0 } + metrics).joined(separator: "\n")
            }
        }

        if let alert = env.system_alert {
            latestAlerts.insert(alert, at: 0)
            if latestAlerts.count > 20 {
                latestAlerts.removeLast()
            }
        }

        if let shieldPol = env.call_shield_policy {
            callShieldPolicy = shieldPol
            LocalBridgeStore.shared.saveCallShieldPolicy(shieldPol)
        }

        if let intercepted = env.call_intercepted {
            LocalBridgeStore.shared.upsertCallLogs([intercepted])
            reloadCallsFromSQLite()
            if selectedTab != .shield {
                unreadInterceptCount += 1
            }
        }
    }

    private func applySimStatus(_ st: SimStatusSyncWire) {
        sims = st.sims ?? []
        refreshDialSelection()
        battery = st.battery
        audioTelemetry = st.audio
        gatewayModel = st.device_model ?? "Android 网关"
        gatewayOS = st.os_version ?? "—"
        gatewayUptimeSec = st.uptime_seconds?.value ?? 0
        basebandHealCount = st.baseband_heal_count ?? 0
    }

    private func refreshDialSelection() {
        let lines = SMSRouting.lines(sims)
        let blocked = Set(
            (callShieldPolicy.sim_rules ?? [])
                .filter { $0.enabled == true && $0.block_all_incoming == true }
                .compactMap(\.sub_id)
        )
        selectedDialSubID = pendingHistorySubID ?? simPreferences.dialID(lines: lines, blocked: blocked)
        let line = lines.first { $0.id == selectedDialSubID }
        let saved = simPreferences.dialChoice
        simHintLock.lock()
        if !isDemoMode, let line {
            cachedOutgoingSimHint = (line.id, line.slotIndex, line.displayLabel)
        } else if !isDemoMode, sims.isEmpty, let saved, saved.subID == selectedDialSubID {
            // System redial may start before the first snapshot. Android checks
            // this exact subscription ID and rejects it if no longer present.
            let slot = saved.slot.flatMap { $0 > 0 ? Int32(exactly: $0 - 1) : nil }
            cachedOutgoingSimHint = (saved.subID, slot, saved.slot.map { "SIM\($0)" } ?? "SIM")
        } else {
            cachedOutgoingSimHint = nil
        }
        simHintLock.unlock()
    }

    private func ingestInboundSMS(_ sms: SmsInboundWire) {
        let ts = sms.timestamp_ms?.value ?? Int64(Date().timeIntervalSince1970 * 1000)
        let line = SMSRouting.lines(sims).first { $0.id == sms.sub_id }
        let slot = sms.slot_index ?? line?.slotIndex ?? 0
        guard LocalBridgeStore.shared.upsertInboundSMS(
            msgId: sms.msg_id,
            subId: sms.sub_id ?? -1,
            slotIndex: slot,
            simLabel: sms.sim_label ?? (line?.slotIndex == slot ? line?.displayLabel : nil) ?? "SIM\(Int(slot) + 1)",
            sender: sms.sender,
            body: sms.body,
            timestampMs: ts
        ) else { return }

        // Send SMS ACK back to Server so SQLite marks message delivered to iOS
        var ack = BridgeEnvelope(type: "sms.ack")
        ack.sms_ack = SmsAckWire(msg_id: sms.msg_id)
        wsClient.send(ack)
    }
}
