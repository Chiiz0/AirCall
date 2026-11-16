import Foundation
import Observation

public struct SMSThreadSummary: Identifiable, Hashable, Sendable {
    public var id: String { peerNumber }
    public let peerNumber: String
    public let latestBody: String
    public let latestSimLabel: String
    public let latestSubId: Int32
    public let latestTimestampMs: Int64
    public let unreadCount: Int
    public let latestOtp: String?
}

@MainActor
@Observable
public final class BridgeAppState: CallUIManagerDelegate, WebRTCClientDelegate {
    public static let shared = BridgeAppState()

    // Connection & Gateway telemetry
    public var serverConnected: Bool = false
    public var androidOnline: Bool = false
    public var sims: [SimCardStatusWire] = []
    public var battery: BatteryTelemetryWire?
    public var audioTelemetry: AudioEngineTelemetryWire?
    public var gatewayModel: String = "PHB110"
    public var gatewayOS: String = "ColorOS / Android 13+"
    public var gatewayUptimeSec: Int64 = 0
    public var basebandHealCount: Int32 = 0
    public var rtcConnectionState: String = "idle"
    public var lastDiagnosticSummary: String = ""
    public var latestAlerts: [SystemAlertWire] = []

    // Calls & SMS
    public var selectedDialSubID: Int32 = 1
    public var activeCall: ActiveCallSession?
    public var recentCalls: [CallLogEntryWire] = []
    public var allMessages: [StoredSMSItem] = []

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

        callMgr.onSessionUpdated = { [weak self] session in
            Task { @MainActor in
                self?.activeCall = session
            }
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

        APNsPushManager.shared.onQuickReplySubmitted = { [weak self] recipient, subID, body in
            self?.sendSMS(to: recipient, body: body, subID: subID)
        }

        ws.onConnectionStateChanged = { [weak self] connected in
            Task { @MainActor in
                self?.serverConnected = connected
                if connected {
                    self?.sendPushTokenRegistration()
                }
            }
        }

        ws.onEnvelope = { [weak self] env in
            Task { @MainActor in
                self?.handleIncomingEnvelope(env)
            }
        }

        reloadMessagesFromSQLite()
    }

    public func bootstrap() {
        APNsPushManager.shared.configureCategoriesAndRequestPermission()
        reloadMessagesFromSQLite()
        wsClient.start()
    }

    public func reloadMessagesFromSQLite() {
        self.allMessages = LocalBridgeStore.shared.loadAllMessages()
    }

    public var threads: [SMSThreadSummary] {
        let grouped = Dictionary(grouping: allMessages, by: \.peerNumber)
        return grouped.compactMap { peer, items -> SMSThreadSummary? in
            guard let last = items.last else { return nil }
            let unread = items.filter { !$0.isRead && $0.direction == "inbound" }.count
            let recentOtp = items.reversed().compactMap(\.extractedOtp).first
            return SMSThreadSummary(
                peerNumber: peer,
                latestBody: last.body,
                latestSimLabel: last.simLabel,
                latestSubId: last.subId,
                latestTimestampMs: last.timestampMs,
                unreadCount: unread,
                latestOtp: recentOtp
            )
        }
        .sorted { $0.latestTimestampMs > $1.latestTimestampMs }
    }

    public func messages(for peerNumber: String) -> [StoredSMSItem] {
        allMessages.filter { $0.peerNumber == peerNumber }
    }

    public func markThreadRead(_ peerNumber: String) {
        LocalBridgeStore.shared.markConversationRead(peerNumber: peerNumber)
        reloadMessagesFromSQLite()
    }

    // MARK: - User Actions

    public func placeCall(to number: String, subID: Int32? = nil) {
        let cleaned = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let chosenSub = subID ?? selectedDialSubID
        let simMeta = sims.first(where: { $0.sub_id == chosenSub }) ?? sims.first
        let resolvedSub = simMeta?.sub_id ?? chosenSub
        let label = simMeta?.displayLabel ?? "SIM1"
        _ = callUIManager.startOutgoingCall(calleeNumber: cleaned, subID: resolvedSub, simLabel: label)
    }

    public func sendDTMF(_ digit: String) {
        guard let call = activeCall else { return }
        var env = BridgeEnvelope(type: "call.dtmf")
        env.call_dtmf = CallDtmfWire(call_id: call.callID, digit: digit, duration_ms: 160)
        wsClient.send(env)
    }

    public func sendSMS(to recipient: String, body: String, subID: Int32? = nil) {
        let peer = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !peer.isEmpty, !text.isEmpty else { return }

        let chosenSub = subID ?? selectedDialSubID
        let simMeta = sims.first(where: { $0.sub_id == chosenSub }) ?? sims.first
        let resolvedSub = simMeta?.sub_id ?? chosenSub
        let slotIdx = simMeta?.slot_index ?? 0
        let simLabel = simMeta?.displayLabel ?? "SIM1"
        let msgID = UUID().uuidString.lowercased()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        LocalBridgeStore.shared.insertOutboundSMS(
            msgId: msgID,
            subId: resolvedSub,
            slotIndex: slotIdx,
            simLabel: simLabel,
            recipient: peer,
            body: text,
            timestampMs: nowMs
        )
        reloadMessagesFromSQLite()

        var env = BridgeEnvelope(type: "sms.outbound")
        env.sms_outbound = SmsOutboundWire(msg_id: msgID, sub_id: resolvedSub, recipient: peer, body: text)
        wsClient.send(env, queueIfOffline: true)
    }

    public func triggerRemoteCommand(_ type: DeviceCommandTypeWire, boolArg: Bool? = nil, strArg: String? = nil) {
        var env = BridgeEnvelope(type: "device.command")
        env.device_command = DeviceCommandWire(command_type: type, bool_arg: boolArg, str_arg: strArg)
        wsClient.send(env, queueIfOffline: true)
    }

    public func saveSettingsAndReconnect(wssURL: String, jwt: String, aesKeyB64: String, uiMode: CallUIModePreference) {
        SharedKeychain.serverWSSURL = wssURL
        SharedKeychain.iosSignedJWT = jwt
        SharedKeychain.smsAESKeyBase64 = aesKeyB64
        callUIManager.updateModePreference(uiMode)
        wsClient.reconnectWithUpdatedCredentials()
    }

    // MARK: - CallUIManagerDelegate

    nonisolated public func callUIManagerDidAcceptIncomingCall(_ session: ActiveCallSession) {
        Task { @MainActor in
            if let offer = session.pendingSDPOffer, !offer.isEmpty {
                webRTCClient.acceptRemoteOfferAndCreateAnswer(callID: session.callID, offerSDP: offer) { [weak self] answerSDP in
                    guard let self else { return }
                    var env = BridgeEnvelope(type: "call.answer")
                    env.call_answer = CallAnswerWire(call_id: session.callID, sdp_answer: answerSDP)
                    Task { @MainActor in
                        self.wsClient.send(env, queueIfOffline: true)
                    }
                }
            } else {
                var env = BridgeEnvelope(type: "call.answer")
                env.call_answer = CallAnswerWire(call_id: session.callID, sdp_answer: nil)
                wsClient.send(env, queueIfOffline: true)
            }
        }
    }

    nonisolated public func callUIManagerDidRejectOrHangupCall(_ session: ActiveCallSession, wasAnswered: Bool) {
        Task { @MainActor in
            webRTCClient.close()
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
        Task { @MainActor in
            webRTCClient.createOffer(callID: session.callID, iceRestart: false) { [weak self] offerSDP in
                guard let self else { return }
                var env = BridgeEnvelope(type: "call.dial")
                env.call_dial = CallDialWire(
                    call_id: session.callID,
                    sub_id: session.subID,
                    callee_number: session.remoteNumber,
                    sdp_offer: offerSDP
                )
                Task { @MainActor in
                    self.wsClient.send(env, queueIfOffline: true)
                }
            }
        }
    }

    nonisolated public func callUIManagerDidToggleMute(_ muted: Bool, for session: ActiveCallSession) {
        Task { @MainActor in
            webRTCClient.setMuted(muted)
        }
    }

    nonisolated public func callUIManagerDidSendDTMF(_ digits: String, for session: ActiveCallSession) {
        Task { @MainActor in
            for ch in digits {
                sendDTMF(String(ch))
            }
        }
    }

    // MARK: - WebRTCClientDelegate

    nonisolated public func webRTCClient(_ client: WebRTCClient, didGenerateLocalCandidate candidate: RtcIceWire) {
        Task { @MainActor in
            var env = BridgeEnvelope(type: "rtc.ice")
            env.rtc_ice = candidate
            wsClient.send(env)
        }
    }

    nonisolated public func webRTCClient(_ client: WebRTCClient, didGenerateLocalSDP sdp: RtcSdpWire) {
        Task { @MainActor in
            var env = BridgeEnvelope(type: "rtc.sdp")
            env.rtc_sdp = sdp
            wsClient.send(env)
        }
    }

    nonisolated public func webRTCClient(_ client: WebRTCClient, didChangeConnectionState state: String) {
        Task { @MainActor in
            self.rtcConnectionState = state
        }
    }

    // MARK: - Envelope Processing

    private func sendPushTokenRegistration() {
        guard !voipTokenHex.isEmpty || !alertTokenHex.isEmpty else { return }
        var env = BridgeEnvelope(type: "push.register")
        #if DEBUG
        let isSandbox = true
        #else
        let isSandbox = false
        #endif
        env.push_token_register = PushTokenRegisterWire(
            voip_push_token: voipTokenHex,
            alert_push_token: alertTokenHex,
            bundle_id: Bundle.main.bundleIdentifier ?? "com.cellbridge.ios",
            call_ui_mode: callUIManager.activeBackendName.lowercased(),
            sandbox: isSandbox
        )
        wsClient.send(env)
    }

    private func handleIncomingEnvelope(_ env: BridgeEnvelope) {
        if let snap = env.sync_snapshot {
            androidOnline = snap.android_online ?? false
            if let turn = snap.turn_credentials {
                webRTCClient.updateTurnCredentials(turn)
            }
            if let st = snap.latest_status {
                applySimStatus(st)
            }
            if let calls = snap.recent_calls {
                recentCalls = calls
            }
            if let unreadList = snap.unread_sms {
                for sms in unreadList {
                    ingestInboundSMS(sms)
                }
            }
            if let parked = snap.active_call,
               parked.state == .parkingForIOS || parked.state == .iosRinging {
                callUIManager.reportIncomingCallSynchronously(
                    callID: parked.call_id,
                    callerNumber: parked.remote_number ?? "未知号码",
                    callerName: nil,
                    simLabel: parked.sim_label ?? "SIM1",
                    subID: parked.sub_id ?? 1,
                    sdpOffer: parked.pending_sdp_offer,
                    completion: {}
                )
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
                simLabel: ringing.sim_label ?? "SIM1",
                subID: ringing.sub_id ?? 1,
                sdpOffer: ringing.sdp_offer,
                completion: {}
            )
        }

        if let changed = env.call_state_changed, let st = changed.state {
            callUIManager.handleRemoteCallStateChanged(callID: changed.call_id, state: st)
        }

        if let hangup = env.call_hangup {
            webRTCClient.close()
            callUIManager.handleRemoteHangup(
                callID: hangup.call_id,
                reason: hangup.reason ?? .remoteHangup
            )
        }

        if let sdp = env.rtc_sdp {
            switch sdp.sdp_type {
            case .offer:
                webRTCClient.acceptRemoteOfferAndCreateAnswer(callID: sdp.call_id, offerSDP: sdp.sdp) { [weak self] ans in
                    guard let self, let ans else { return }
                    var reply = BridgeEnvelope(type: "rtc.sdp")
                    reply.rtc_sdp = RtcSdpWire(call_id: sdp.call_id, sdp_type: .answer, sdp: ans)
                    Task { @MainActor in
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
        }

        if let sendRes = env.sms_send_result, let status = sendRes.status {
            LocalBridgeStore.shared.updateDeliveryStatus(msgId: sendRes.msg_id, status: status)
            reloadMessagesFromSQLite()
        }

        if let cmdRes = env.device_command_result {
            let metricSummary = (cmdRes.metrics ?? [:])
                .sorted(by: { $0.key < $1.key })
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " | ")
            lastDiagnosticSummary = "\(cmdRes.message ?? "") \(metricSummary)".trimmingCharacters(in: .whitespaces)
        }

        if let alert = env.system_alert {
            latestAlerts.insert(alert, at: 0)
            if latestAlerts.count > 20 {
                latestAlerts.removeLast()
            }
        }
    }

    private func applySimStatus(_ st: SimStatusSyncWire) {
        sims = st.sims ?? []
        if let firstSub = sims.first?.sub_id, !sims.contains(where: { $0.sub_id == selectedDialSubID }) {
            selectedDialSubID = firstSub
        }
        battery = st.battery
        audioTelemetry = st.audio
        gatewayModel = st.device_model ?? "PHB110"
        gatewayOS = st.os_version ?? "ColorOS"
        gatewayUptimeSec = st.uptime_seconds?.value ?? 0
        basebandHealCount = st.baseband_heal_count ?? 0
    }

    private func ingestInboundSMS(_ sms: SmsInboundWire) {
        let ts = sms.timestamp_ms?.value ?? Int64(Date().timeIntervalSince1970 * 1000)
        LocalBridgeStore.shared.upsertInboundSMS(
            msgId: sms.msg_id,
            subId: sms.sub_id ?? 1,
            slotIndex: sms.slot_index ?? 0,
            simLabel: sms.sim_label ?? "SIM1",
            sender: sms.sender,
            body: sms.body,
            timestampMs: ts
        )
        reloadMessagesFromSQLite()

        // Send SMS ACK back to Server so SQLite marks message delivered to iOS
        var ack = BridgeEnvelope(type: "sms.ack")
        ack.sms_ack = SmsAckWire(msg_id: sms.msg_id)
        wsClient.send(ack)
    }
}
