import CryptoKit
import Foundation

/// Decodes Protobuf `int64` / `uint64` fields seamlessly whether encoded as JSON string (protojson standard) or JSON number.
public struct ProtoInt64: Codable, Hashable, Sendable, ExpressibleByIntegerLiteral {
    public var value: Int64

    public init(_ value: Int64 = 0) {
        self.value = value
    }

    public init(integerLiteral value: Int64) {
        self.value = value
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let num = try? container.decode(Int64.self) {
            self.value = num
        } else if let str = try? container.decode(String.self), let parsed = Int64(str) {
            self.value = parsed
        } else {
            self.value = 0
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(value))
    }
}

public struct ProtoUInt64: Codable, Hashable, Sendable, ExpressibleByIntegerLiteral {
    public var value: UInt64

    public init(_ value: UInt64 = 0) {
        self.value = value
    }

    public init(integerLiteral value: UInt64) {
        self.value = value
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let num = try? container.decode(UInt64.self) {
            self.value = num
        } else if let str = try? container.decode(String.self), let parsed = UInt64(str) {
            self.value = parsed
        } else {
            self.value = 0
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(value))
    }
}

/// Normalizes phone numbers across `+86` / `0086` / formatting characters so SMS threads & deduplication align across endpoints.
public enum PhoneNumberNormalizer {
    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = ""
        for (idx, ch) in trimmed.enumerated() {
            if ch.isNumber {
                out.append(ch)
            } else if ch == "+" && idx == 0 {
                out.append(ch)
            }
        }
        if out.hasPrefix("+86"), out.count > 6 {
            return String(out.dropFirst(3))
        }
        if out.hasPrefix("0086"), out.count > 7 {
            return String(out.dropFirst(4))
        }
        return out.isEmpty ? trimmed : out
    }

    public static func matchKeys(for rawNumber: String) -> [String] {
        let norm = normalize(rawNumber)
        guard !norm.isEmpty else { return [] }
        var keys = [norm]
        let digitsOnly = norm.filter(\.isNumber)
        if digitsOnly.count >= 11 {
            let tail11 = String(digitsOnly.suffix(11))
            if tail11 != norm {
                keys.append(tail11)
            }
        }
        return keys
    }

    /// Computes privacy-preserving 16-hex-char SHA-256 tokens matching Go & Android `cb-contact-v1:` hashing.
    public static func contactHashes(for rawNumber: String) -> [String] {
        matchKeys(for: rawNumber).map { key in
            let digest = SHA256.hash(data: Data("cb-contact-v1:\(key)".utf8))
            return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        }
    }
}

// MARK: - Protobuf Enums (proto/cellbridge/v1/bridge.proto)

public enum DeviceRoleWire: String, Codable, Sendable {
    case unspecified = "DEVICE_ROLE_UNSPECIFIED"
    case android = "DEVICE_ROLE_ANDROID"
    case ios = "DEVICE_ROLE_IOS"
    case server = "DEVICE_ROLE_SERVER"

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = (try? c.decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unspecified
    }
}

public enum CallStateWire: String, Codable, Sendable {
    case unspecified = "CALL_STATE_UNSPECIFIED"
    case idle = "CALL_STATE_IDLE"
    case parkingForIOS = "CALL_STATE_PARKING_FOR_IOS"
    case iosRinging = "CALL_STATE_IOS_RINGING"
    case dialing = "CALL_STATE_DIALING"
    case alerting = "CALL_STATE_ALERTING"
    case answering = "CALL_STATE_ANSWERING"
    case active = "CALL_STATE_ACTIVE"
    case holding = "CALL_STATE_HOLDING"
    case ended = "CALL_STATE_ENDED"

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = (try? c.decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unspecified
    }
}

public enum HangupReasonWire: String, Codable, Sendable {
    case unspecified = "HANGUP_REASON_UNSPECIFIED"
    case normalClearing = "HANGUP_REASON_NORMAL_CLEARING"
    case userBusy = "HANGUP_REASON_USER_BUSY"
    case remoteCancel = "HANGUP_REASON_REMOTE_CANCEL"
    case remoteHangup = "HANGUP_REASON_REMOTE_HANGUP"
    case iosRejected = "HANGUP_REASON_IOS_REJECTED"
    case iosHangup = "HANGUP_REASON_IOS_HANGUP"
    case parkingTimeout = "HANGUP_REASON_PARKING_TIMEOUT"
    case mediaFailure = "HANGUP_REASON_MEDIA_FAILURE"
    case noCarrier = "HANGUP_REASON_NO_CARRIER"
    case spamIntercepted = "HANGUP_REASON_SPAM_INTERCEPTED"

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = (try? c.decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unspecified
    }

    public var localizedLabel: String {
        switch self {
        case .normalClearing: "正常挂断"
        case .userBusy: "对方忙线"
        case .remoteCancel: "对方未接通取消"
        case .remoteHangup: "对方挂断"
        case .iosRejected: "已拒接"
        case .iosHangup: "本机挂断"
        case .parkingTimeout: "超时未接"
        case .mediaFailure: "媒体异常"
        case .noCarrier: "基带无信号"
        case .spamIntercepted: "骚扰已拦截"
        case .unspecified: "通话结束"
        }
    }
}

public enum SdpTypeWire: String, Codable, Sendable {
    case unspecified = "SDP_TYPE_UNSPECIFIED"
    case offer = "SDP_TYPE_OFFER"
    case pranswer = "SDP_TYPE_PRANSWER"
    case answer = "SDP_TYPE_ANSWER"
    case rollback = "SDP_TYPE_ROLLBACK"

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = (try? c.decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unspecified
    }
}

public enum SmsDeliveryStatusWire: String, Codable, Sendable {
    case unspecified = "SMS_DELIVERY_STATUS_UNSPECIFIED"
    case queued = "SMS_DELIVERY_STATUS_QUEUED"
    case sentToCarrier = "SMS_DELIVERY_STATUS_SENT_TO_CARRIER"
    case delivered = "SMS_DELIVERY_STATUS_DELIVERED"
    case failed = "SMS_DELIVERY_STATUS_FAILED"

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = (try? c.decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unspecified
    }
}

public enum DeviceCommandTypeWire: String, Codable, Sendable {
    case unspecified = "DEVICE_COMMAND_TYPE_UNSPECIFIED"
    case toggleAirplaneRecover = "DEVICE_COMMAND_TYPE_TOGGLE_AIRPLANE_RECOVER"
    case setChargeLimit = "DEVICE_COMMAND_TYPE_SET_CHARGE_LIMIT"
    case runAudioLoopbackTest = "DEVICE_COMMAND_TYPE_RUN_AUDIO_LOOPBACK_TEST"
    case forceSyncStatus = "DEVICE_COMMAND_TYPE_FORCE_SYNC_STATUS"
    case switchAudioStrategy = "DEVICE_COMMAND_TYPE_SWITCH_AUDIO_STRATEGY"

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = (try? c.decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unspecified
    }
}

// MARK: - Wire Messages

public struct SimCardStatusWire: Codable, Hashable, Identifiable, Sendable {
    public var id: Int32 { sub_id }
    public var slot_index: Int32?
    public var sub_id: Int32
    public var carrier_name: String?
    public var phone_number: String?
    public var network_type: String?
    public var volte_registered: Bool?
    public var signal_dbm: Int32?
    public var signal_level: Int32?
    public var in_service: Bool?
    public var iccid_suffix: String?

    enum CodingKeys: String, CodingKey {
        case slot_index, sub_id, carrier_name, phone_number, network_type
        case volte_registered, signal_dbm, signal_level, in_service, iccid_suffix
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.slot_index = try c.decodeIfPresent(Int32.self, forKey: .slot_index)
        self.sub_id = (try c.decodeIfPresent(Int32.self, forKey: .sub_id)) ?? (self.slot_index ?? 0)
        self.carrier_name = try c.decodeIfPresent(String.self, forKey: .carrier_name)
        self.phone_number = try c.decodeIfPresent(String.self, forKey: .phone_number)
        self.network_type = try c.decodeIfPresent(String.self, forKey: .network_type)
        self.volte_registered = try c.decodeIfPresent(Bool.self, forKey: .volte_registered)
        self.signal_dbm = try c.decodeIfPresent(Int32.self, forKey: .signal_dbm)
        self.signal_level = try c.decodeIfPresent(Int32.self, forKey: .signal_level)
        self.in_service = try c.decodeIfPresent(Bool.self, forKey: .in_service)
        self.iccid_suffix = try c.decodeIfPresent(String.self, forKey: .iccid_suffix)
    }

    public var displayLabel: String {
        let slot = (slot_index ?? 0) + 1
        let carrier = (carrier_name?.isEmpty == false) ? carrier_name! : "运营商"
        return "SIM\(slot) \(carrier)"
    }

    /// The gateway appends the visited network as "card (network)". Keep the
    /// full label for history and diagnostics, but use just the card in pickers.
    static func compactCarrierName(_ carrier: String) -> String {
        guard let suffix = carrier.firstMatch(of: #/ \([^()]+\)$/#) else { return carrier }
        let name = carrier[..<suffix.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? carrier : name
    }

    enum Signal: Equatable, Sendable {
        case noService, unknown, bars(Int)
    }

    var measuredDBm: Int32? {
        guard in_service == true, let signal_dbm, (-160 ... -1).contains(signal_dbm) else { return nil }
        return signal_dbm
    }

    var signal: Signal {
        // ProtoJSON omits false and zero. A registered radio with a measured
        // signal can legitimately report zero bars. No sample is different.
        guard in_service == true else { return .noService }
        guard let signal_level else { return measuredDBm == nil ? .unknown : .bars(0) }
        guard (0...4).contains(signal_level) else { return .unknown }
        return .bars(Int(signal_level))
    }
}

public struct BatteryTelemetryWire: Codable, Hashable, Sendable {
    public var level_percent: Int32?
    public var temperature_c: Float?
    public var is_charging: Bool?
    public var charge_bypass_active: Bool?
    public var charge_limit_enabled: Bool?
    public var chg_node_path: String?
}

public struct AudioEngineTelemetryWire: Codable, Hashable, Sendable {
    public var active_strategy: String?
    public var sample_rate_hz: Int32?
    public var frame_ms: Int32?
    public var aec_disabled: Bool?
    public var call_audio_active: Bool?
}

public struct SimStatusSyncWire: Codable, Hashable, Sendable {
    public var sims: [SimCardStatusWire]?
    public var battery: BatteryTelemetryWire?
    public var audio: AudioEngineTelemetryWire?
    public var device_model: String?
    public var os_version: String?
    public var uptime_seconds: ProtoInt64?
    public var baseband_heal_count: Int32?
}

public struct CallInboundRingingWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var sub_id: Int32?
    public var slot_index: Int32?
    public var caller_number: String
    public var caller_name: String?
    public var sim_label: String?
    public var sdp_offer: String?

    enum CodingKeys: String, CodingKey {
        case call_id, sub_id, slot_index, caller_number, caller_name, sim_label, sdp_offer
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.call_id = (try c.decodeIfPresent(String.self, forKey: .call_id)) ?? ""
        self.sub_id = try c.decodeIfPresent(Int32.self, forKey: .sub_id)
        self.slot_index = try c.decodeIfPresent(Int32.self, forKey: .slot_index)
        let rawCaller = (try c.decodeIfPresent(String.self, forKey: .caller_number)) ?? ""
        self.caller_number = rawCaller.isEmpty ? "未知号码" : rawCaller
        self.caller_name = try c.decodeIfPresent(String.self, forKey: .caller_name)
        self.sim_label = try c.decodeIfPresent(String.self, forKey: .sim_label)
        self.sdp_offer = try c.decodeIfPresent(String.self, forKey: .sdp_offer)
    }
}

public struct CallAnswerWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var sdp_answer: String?

    public init(call_id: String, sdp_answer: String? = nil) {
        self.call_id = call_id
        self.sdp_answer = sdp_answer
    }
}

public struct CallRejectWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var reason: HangupReasonWire?

    public init(call_id: String, reason: HangupReasonWire = .iosRejected) {
        self.call_id = call_id
        self.reason = reason
    }
}

public struct CallDialWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var sub_id: Int32
    public var callee_number: String
    public var sdp_offer: String?

    public init(call_id: String, sub_id: Int32, callee_number: String, sdp_offer: String? = nil) {
        self.call_id = call_id
        self.sub_id = sub_id
        self.callee_number = callee_number
        self.sdp_offer = sdp_offer
    }
}

public struct CallDtmfWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var digit: String
    public var duration_ms: Int32?

    public init(call_id: String, digit: String, duration_ms: Int32 = 160) {
        self.call_id = call_id
        self.digit = digit
        self.duration_ms = duration_ms
    }
}

public struct CallHangupWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var reason: HangupReasonWire?
    public var detail: String?

    public init(call_id: String, reason: HangupReasonWire = .iosHangup, detail: String? = nil) {
        self.call_id = call_id
        self.reason = reason
        self.detail = detail
    }
}

public struct CallHoldWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var on_hold: Bool?

    enum CodingKeys: String, CodingKey {
        case call_id, on_hold
    }

    public init(call_id: String, on_hold: Bool) {
        self.call_id = call_id
        self.on_hold = on_hold
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.call_id = (try c.decodeIfPresent(String.self, forKey: .call_id)) ?? ""
        self.on_hold = try c.decodeIfPresent(Bool.self, forKey: .on_hold)
    }
}

public struct CallStateChangedWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var state: CallStateWire?
    public var sub_id: Int32?
    public var slot_index: Int32?
    public var remote_number: String?
    public var sim_label: String?
    public var hangup_reason: HangupReasonWire?

    enum CodingKeys: String, CodingKey {
        case call_id, state, sub_id, slot_index, remote_number, sim_label, hangup_reason
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.call_id = (try c.decodeIfPresent(String.self, forKey: .call_id)) ?? ""
        self.state = try c.decodeIfPresent(CallStateWire.self, forKey: .state)
        self.sub_id = try c.decodeIfPresent(Int32.self, forKey: .sub_id)
        self.slot_index = try c.decodeIfPresent(Int32.self, forKey: .slot_index)
        self.remote_number = try c.decodeIfPresent(String.self, forKey: .remote_number)
        self.sim_label = try c.decodeIfPresent(String.self, forKey: .sim_label)
        self.hangup_reason = try c.decodeIfPresent(HangupReasonWire.self, forKey: .hangup_reason)
    }
}

public struct RtcSdpWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var sdp_type: SdpTypeWire
    public var sdp: String
    public var ice_restart: Bool?

    enum CodingKeys: String, CodingKey {
        case call_id, sdp_type, sdp, ice_restart
    }

    public init(call_id: String, sdp_type: SdpTypeWire, sdp: String, ice_restart: Bool? = nil) {
        self.call_id = call_id
        self.sdp_type = sdp_type
        self.sdp = sdp
        self.ice_restart = ice_restart
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.call_id = (try c.decodeIfPresent(String.self, forKey: .call_id)) ?? ""
        self.sdp_type = (try c.decodeIfPresent(SdpTypeWire.self, forKey: .sdp_type)) ?? .unspecified
        self.sdp = (try c.decodeIfPresent(String.self, forKey: .sdp)) ?? ""
        self.ice_restart = try c.decodeIfPresent(Bool.self, forKey: .ice_restart)
    }
}

public struct RtcIceWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var candidate: String
    public var sdp_mid: String?
    public var sdp_mline_index: Int32?

    enum CodingKeys: String, CodingKey {
        case call_id, candidate, sdp_mid, sdp_mline_index
    }

    public init(call_id: String, candidate: String, sdp_mid: String? = "0", sdp_mline_index: Int32? = 0) {
        self.call_id = call_id
        self.candidate = candidate
        self.sdp_mid = sdp_mid
        self.sdp_mline_index = sdp_mline_index
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.call_id = (try c.decodeIfPresent(String.self, forKey: .call_id)) ?? ""
        self.candidate = (try c.decodeIfPresent(String.self, forKey: .candidate)) ?? ""
        self.sdp_mid = try c.decodeIfPresent(String.self, forKey: .sdp_mid)
        self.sdp_mline_index = try c.decodeIfPresent(Int32.self, forKey: .sdp_mline_index)
    }
}

public struct TurnCredentialsWire: Codable, Hashable, Sendable {
    public var urls: [String]?
    public var username: String?
    public var credential: String?
    public var ttl_seconds: ProtoInt64?
}

public struct SmsInboundWire: Codable, Hashable, Identifiable, Sendable {
    public var id: String { msg_id }
    public var msg_id: String
    public var sub_id: Int32?
    public var slot_index: Int32?
    public var sim_label: String?
    public var sender: String
    public var body: String
    public var timestamp_ms: ProtoInt64?
    public var is_flash_sms: Bool?

    enum CodingKeys: String, CodingKey {
        case msg_id, sub_id, slot_index, sim_label, sender, body, timestamp_ms, is_flash_sms
    }

    public init(
        msg_id: String,
        sub_id: Int32? = 1,
        slot_index: Int32? = 0,
        sim_label: String? = "SIM1",
        sender: String,
        body: String,
        timestamp_ms: ProtoInt64? = nil,
        is_flash_sms: Bool? = false
    ) {
        self.msg_id = msg_id
        self.sub_id = sub_id
        self.slot_index = slot_index
        self.sim_label = sim_label
        self.sender = sender
        self.body = body
        self.timestamp_ms = timestamp_ms
        self.is_flash_sms = is_flash_sms
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.msg_id = (try c.decodeIfPresent(String.self, forKey: .msg_id)) ?? UUID().uuidString.lowercased()
        self.sub_id = try c.decodeIfPresent(Int32.self, forKey: .sub_id)
        self.slot_index = try c.decodeIfPresent(Int32.self, forKey: .slot_index)
        self.sim_label = try c.decodeIfPresent(String.self, forKey: .sim_label)
        let rawSender = (try c.decodeIfPresent(String.self, forKey: .sender)) ?? ""
        self.sender = rawSender.isEmpty ? "Unknown" : rawSender
        self.body = (try c.decodeIfPresent(String.self, forKey: .body)) ?? ""
        self.timestamp_ms = try c.decodeIfPresent(ProtoInt64.self, forKey: .timestamp_ms)
        self.is_flash_sms = try c.decodeIfPresent(Bool.self, forKey: .is_flash_sms)
    }
}

public struct SmsAckWire: Codable, Hashable, Sendable {
    public var msg_id: String
    public init(msg_id: String) { self.msg_id = msg_id }
}

public struct SmsOutboundWire: Codable, Hashable, Sendable {
    public var msg_id: String
    public var sub_id: Int32
    public var recipient: String
    public var body: String

    public init(msg_id: String, sub_id: Int32, recipient: String, body: String) {
        self.msg_id = msg_id
        self.sub_id = sub_id
        self.recipient = recipient
        self.body = body
    }
}

public struct SmsSendResultWire: Codable, Hashable, Sendable {
    public var msg_id: String
    public var status: SmsDeliveryStatusWire?
    public var error_code: Int32?
    public var error_detail: String?
    public var timestamp_ms: ProtoInt64?

    enum CodingKeys: String, CodingKey {
        case msg_id, status, error_code, error_detail, timestamp_ms
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.msg_id = (try c.decodeIfPresent(String.self, forKey: .msg_id)) ?? ""
        self.status = try c.decodeIfPresent(SmsDeliveryStatusWire.self, forKey: .status)
        self.error_code = try c.decodeIfPresent(Int32.self, forKey: .error_code)
        self.error_detail = try c.decodeIfPresent(String.self, forKey: .error_detail)
        self.timestamp_ms = try c.decodeIfPresent(ProtoInt64.self, forKey: .timestamp_ms)
    }
}

public struct DeviceCommandWire: Codable, Hashable, Sendable {
    public var command_id: String
    public var command_type: DeviceCommandTypeWire
    public var bool_arg: Bool?
    public var str_arg: String?

    public init(
        command_id: String = UUID().uuidString,
        command_type: DeviceCommandTypeWire,
        bool_arg: Bool? = nil,
        str_arg: String? = nil
    ) {
        self.command_id = command_id
        self.command_type = command_type
        self.bool_arg = bool_arg
        self.str_arg = str_arg
    }
}

public struct DeviceCommandResultWire: Codable, Hashable, Sendable {
    public var command_id: String
    public var command_type: DeviceCommandTypeWire?
    public var success: Bool?
    public var message: String?
    public var metrics: [String: String]?

    enum CodingKeys: String, CodingKey {
        case command_id, command_type, success, message, metrics
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.command_id = (try c.decodeIfPresent(String.self, forKey: .command_id)) ?? ""
        self.command_type = try c.decodeIfPresent(DeviceCommandTypeWire.self, forKey: .command_type)
        self.success = try c.decodeIfPresent(Bool.self, forKey: .success)
        self.message = try c.decodeIfPresent(String.self, forKey: .message)
        self.metrics = try c.decodeIfPresent( [String: String].self, forKey: .metrics)
    }
}

/// The subscription selects a line for dialing. The slot identifies where that
/// line was at call time and must survive a later SIM swap.
struct CallLineIdentity: Equatable, Sendable {
    let subID: Int32?
    let slotIndex: Int32?
    let label: String?

    init(subID: Int32?, slotIndex: Int32?, label: String?) {
        self.subID = subID.flatMap { $0 >= 0 ? $0 : nil }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.label = trimmed.isEmpty || trimmed == "SIM" ? nil : trimmed
        // ProtoJSON omits zero. Only use an exact gateway tag, never a carrier
        // name containing a digit or the value of the subscription ID.
        self.slotIndex = slotIndex.flatMap { $0 >= 0 ? $0 : nil } ?? Self.taggedSlot(trimmed)
    }

    static func taggedSlot(_ label: String?) -> Int32? {
        switch label?.split(maxSplits: 1, whereSeparator: \.isWhitespace).first {
        case "SIM1", "SIM1(eSIM)": return 0
        case "SIM2", "SIM2(eSIM)": return 1
        default: return nil
        }
    }

    /// Keep a richer delivery when PushKit and signaling arrive in either order.
    func fillingMissing(from fallback: Self) -> Self {
        if let subID, let other = fallback.subID, subID != other { return self }
        let changedSlot = slotIndex != nil && fallback.slotIndex != nil && slotIndex != fallback.slotIndex
        return Self(subID: subID ?? fallback.subID, slotIndex: slotIndex ?? fallback.slotIndex,
                    label: label ?? (changedSlot ? nil : fallback.label))
    }
}

public struct CallLogEntryWire: Codable, Hashable, Identifiable, Sendable {
    public var id: String { call_id }
    public var call_id: String
    public var direction: String?
    public var sub_id: Int32?
    public var slot_index: Int32?
    public var sim_label: String?
    public var remote_number: String?
    public var final_state: CallStateWire?
    public var hangup_reason: HangupReasonWire?
    public var started_at_ms: ProtoInt64?
    public var answered_at_ms: ProtoInt64?
    public var ended_at_ms: ProtoInt64?
    public var intercept_rule: String?
    public var intercept_detail: String?

    enum CodingKeys: String, CodingKey {
        case call_id, direction, sub_id, slot_index, sim_label, remote_number
        case final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms
        case intercept_rule, intercept_detail
    }

    public init(
        call_id: String,
        direction: String? = nil,
        sub_id: Int32? = nil,
        slot_index: Int32? = nil,
        sim_label: String? = nil,
        remote_number: String? = nil,
        final_state: CallStateWire? = nil,
        hangup_reason: HangupReasonWire? = nil,
        started_at_ms: ProtoInt64? = nil,
        answered_at_ms: ProtoInt64? = nil,
        ended_at_ms: ProtoInt64? = nil,
        intercept_rule: String? = nil,
        intercept_detail: String? = nil
    ) {
        self.call_id = call_id
        self.direction = direction
        self.sub_id = sub_id
        self.slot_index = slot_index
        self.sim_label = sim_label
        self.remote_number = remote_number
        self.final_state = final_state
        self.hangup_reason = hangup_reason
        self.started_at_ms = started_at_ms
        self.answered_at_ms = answered_at_ms
        self.ended_at_ms = ended_at_ms
        self.intercept_rule = intercept_rule
        self.intercept_detail = intercept_detail
    }

    /// Build the local record from the same line used by the live session.
    init(endedCallID: String, isOutgoing: Bool, line: CallLineIdentity, remoteNumber: String,
         reason: HangupReasonWire, startedAt: Date, connectedAt: Date?, endedAt: Date) {
        self.init(
            call_id: endedCallID, direction: isOutgoing ? "outbound" : "inbound",
            sub_id: line.subID, slot_index: line.slotIndex, sim_label: line.label,
            remote_number: remoteNumber, final_state: .ended, hangup_reason: reason,
            started_at_ms: ProtoInt64(Int64(startedAt.timeIntervalSince1970 * 1000)),
            answered_at_ms: ProtoInt64(connectedAt.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0),
            ended_at_ms: ProtoInt64(Int64(endedAt.timeIntervalSince1970 * 1000))
        )
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.call_id = (try c.decodeIfPresent(String.self, forKey: .call_id)) ?? UUID().uuidString.lowercased()
        self.direction = try c.decodeIfPresent(String.self, forKey: .direction)
        self.sub_id = try c.decodeIfPresent(Int32.self, forKey: .sub_id)
        self.slot_index = try c.decodeIfPresent(Int32.self, forKey: .slot_index)
        self.sim_label = try c.decodeIfPresent(String.self, forKey: .sim_label)
        self.remote_number = try c.decodeIfPresent(String.self, forKey: .remote_number)
        self.final_state = try c.decodeIfPresent(CallStateWire.self, forKey: .final_state)
        self.hangup_reason = try c.decodeIfPresent(HangupReasonWire.self, forKey: .hangup_reason)
        self.started_at_ms = try c.decodeIfPresent(ProtoInt64.self, forKey: .started_at_ms)
        self.answered_at_ms = try c.decodeIfPresent(ProtoInt64.self, forKey: .answered_at_ms)
        self.ended_at_ms = try c.decodeIfPresent(ProtoInt64.self, forKey: .ended_at_ms)
        self.intercept_rule = try c.decodeIfPresent(String.self, forKey: .intercept_rule)
        self.intercept_detail = try c.decodeIfPresent(String.self, forKey: .intercept_detail)
    }

    public var isIntercepted: Bool {
        hangup_reason == .spamIntercepted || (intercept_rule?.isEmpty == false)
    }

    public var interceptBadgeLabel: String {
        guard let rule = intercept_rule, !rule.isEmpty else { return "智能拦截" }
        if rule.hasPrefix("PREFIX:") {
            return "号段 \(rule.dropFirst(7))*"
        }
        return switch rule {
        case "BLOCK_ALL": "保号全拦"
        case "BLACKLIST": "黑名单"
        case "MARKETING_95_400": "营销专线"
        case "VIRTUAL_CARRIER": "虚拟号段"
        case "INTERNATIONAL": "境外长途"
        case "STRANGER": "陌生号码"
        case "ANONYMOUS": "隐藏主叫"
        case "QUIET_HOURS": "夜间免打扰"
        case "OEM_CLOUD_MARK": "云端标记"
        case "OEM_SYSTEM_BLOCKER": "系统拦截"
        case "CLOUD_INTEL_FEDERATED": "联邦云库"
        case "CLOUD_INTEL_FEED": "云端订阅"
        case "CLOUD_INTEL_WEBHOOK": "实时云查"
        default: "智能拦截"
        }
    }
}

public struct SimShieldRuleWire: Codable, Hashable, Identifiable, Sendable {
    public var id: Int32 { slot_index ?? 0 }
    public var slot_index: Int32?
    public var sub_id: Int32?
    public var enabled: Bool?
    public var block_all_incoming: Bool?
    public var block_anonymous: Bool?
    public var block_strangers: Bool?
    public var block_marketing: Bool?
    public var block_virtual_operators: Bool?
    public var block_international: Bool?
    public var allow_repeated_calls: Bool?
    public var quiet_hours_enabled: Bool?
    public var quiet_start_minute: Int32?
    public var quiet_end_minute: Int32?

    public init(
        slot_index: Int32 = 0,
        sub_id: Int32 = 0,
        enabled: Bool = true,
        block_all_incoming: Bool = false,
        block_anonymous: Bool = true,
        block_strangers: Bool = false,
        block_marketing: Bool = true,
        block_virtual_operators: Bool = true,
        block_international: Bool = false,
        allow_repeated_calls: Bool = true,
        quiet_hours_enabled: Bool = false,
        quiet_start_minute: Int32 = 23 * 60,
        quiet_end_minute: Int32 = 8 * 60
    ) {
        self.slot_index = slot_index
        self.sub_id = sub_id
        self.enabled = enabled
        self.block_all_incoming = block_all_incoming
        self.block_anonymous = block_anonymous
        self.block_strangers = block_strangers
        self.block_marketing = block_marketing
        self.block_virtual_operators = block_virtual_operators
        self.block_international = block_international
        self.allow_repeated_calls = allow_repeated_calls
        self.quiet_hours_enabled = quiet_hours_enabled
        self.quiet_start_minute = quiet_start_minute
        self.quiet_end_minute = quiet_end_minute
    }

    public static func defaultRule(slotIndex: Int32, subID: Int32 = 0) -> SimShieldRuleWire {
        SimShieldRuleWire(slot_index: slotIndex, sub_id: subID)
    }
}

public struct CallShieldPolicyWire: Codable, Hashable, Sendable {
    public var enabled: Bool?
    public var sim_rules: [SimShieldRuleWire]?
    public var whitelist_numbers: [String]?
    public var blacklist_numbers: [String]?
    public var blocked_prefixes: [String]?
    public var contact_hashes: [String]?
    public var updated_at_ms: ProtoInt64?
    public var cloud_lookup_enabled: Bool?
    public var federated_learning_enabled: Bool?
    public var remote_feed_urls: [String]?
    public var feed_refresh_interval_hours: Int32?
    public var custom_lookup_webhook_url: String?
    public var cloud_intel_total_count: Int32?
    public var cloud_intel_federated_count: Int32?
    public var last_feed_sync_at_ms: ProtoInt64?
    public var last_feed_sync_status: String?

    public init(
        enabled: Bool = false,
        sim_rules: [SimShieldRuleWire] = [
            .defaultRule(slotIndex: 0),
            .defaultRule(slotIndex: 1)
        ],
        whitelist_numbers: [String] = [],
        blacklist_numbers: [String] = [],
        blocked_prefixes: [String] = [],
        contact_hashes: [String] = [],
        updated_at_ms: ProtoInt64? = nil,
        cloud_lookup_enabled: Bool = true,
        federated_learning_enabled: Bool = true,
        remote_feed_urls: [String] = [],
        feed_refresh_interval_hours: Int32 = 12,
        custom_lookup_webhook_url: String? = nil,
        cloud_intel_total_count: Int32? = nil,
        cloud_intel_federated_count: Int32? = nil,
        last_feed_sync_at_ms: ProtoInt64? = nil,
        last_feed_sync_status: String? = nil
    ) {
        self.enabled = enabled
        self.sim_rules = sim_rules
        self.whitelist_numbers = whitelist_numbers
        self.blacklist_numbers = blacklist_numbers
        self.blocked_prefixes = blocked_prefixes
        self.contact_hashes = contact_hashes
        self.updated_at_ms = updated_at_ms
        self.cloud_lookup_enabled = cloud_lookup_enabled
        self.federated_learning_enabled = federated_learning_enabled
        self.remote_feed_urls = remote_feed_urls
        self.feed_refresh_interval_hours = feed_refresh_interval_hours
        self.custom_lookup_webhook_url = custom_lookup_webhook_url
        self.cloud_intel_total_count = cloud_intel_total_count
        self.cloud_intel_federated_count = cloud_intel_federated_count
        self.last_feed_sync_at_ms = last_feed_sync_at_ms
        self.last_feed_sync_status = last_feed_sync_status
    }

    public static func defaultPolicy() -> CallShieldPolicyWire {
        CallShieldPolicyWire()
    }

    public func rule(forSlot slotIndex: Int32) -> SimShieldRuleWire {
        sim_rules?.first(where: { ($0.slot_index ?? 0) == slotIndex })
            ?? .defaultRule(slotIndex: slotIndex)
    }

    public mutating func updateRule(forSlot slotIndex: Int32, _ mutate: (inout SimShieldRuleWire) -> Void) {
        var rules = sim_rules ?? [.defaultRule(slotIndex: 0), .defaultRule(slotIndex: 1)]
        if let idx = rules.firstIndex(where: { ($0.slot_index ?? 0) == slotIndex }) {
            mutate(&rules[idx])
        } else {
            var created = SimShieldRuleWire.defaultRule(slotIndex: slotIndex)
            mutate(&created)
            rules.append(created)
        }
        sim_rules = rules.sorted { ($0.slot_index ?? 0) < ($1.slot_index ?? 0) }
    }
}

public struct ActiveCallSnapshotWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var state: CallStateWire?
    public var sub_id: Int32?
    public var slot_index: Int32?
    public var sim_label: String?
    public var remote_number: String?
    public var direction: String?
    public var pending_sdp_offer: String?
    public var cancel_reason: HangupReasonWire?

    enum CodingKeys: String, CodingKey {
        case call_id, state, sub_id, slot_index, sim_label, remote_number, direction, pending_sdp_offer, cancel_reason
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.call_id = (try c.decodeIfPresent(String.self, forKey: .call_id)) ?? ""
        self.state = try c.decodeIfPresent(CallStateWire.self, forKey: .state)
        self.sub_id = try c.decodeIfPresent(Int32.self, forKey: .sub_id)
        self.slot_index = try c.decodeIfPresent(Int32.self, forKey: .slot_index)
        self.sim_label = try c.decodeIfPresent(String.self, forKey: .sim_label)
        self.remote_number = try c.decodeIfPresent(String.self, forKey: .remote_number)
        self.direction = try c.decodeIfPresent(String.self, forKey: .direction)
        self.pending_sdp_offer = try c.decodeIfPresent(String.self, forKey: .pending_sdp_offer)
        self.cancel_reason = try c.decodeIfPresent(HangupReasonWire.self, forKey: .cancel_reason)
    }
}

public struct SyncPullWire: Codable, Hashable, Sendable {
    public var since_timestamp_ms: ProtoInt64?
    public var last_seq: ProtoUInt64?

    public init(since_timestamp_ms: Int64 = 0, last_seq: UInt64 = 0) {
        self.since_timestamp_ms = ProtoInt64(since_timestamp_ms)
        self.last_seq = ProtoUInt64(last_seq)
    }
}

public struct SyncSnapshotWire: Codable, Hashable, Sendable {
    public var latest_status: SimStatusSyncWire?
    public var unread_sms: [SmsInboundWire]?
    public var recent_calls: [CallLogEntryWire]?
    public var active_call: ActiveCallSnapshotWire?
    public var turn_credentials: TurnCredentialsWire?
    public var android_online: Bool?
    public var call_shield_policy: CallShieldPolicyWire?
}

public struct PushTokenRegisterWire: Codable, Hashable, Sendable {
    public var voip_push_token: String?
    public var alert_push_token: String?
    public var bundle_id: String?
    public var call_ui_mode: String?
    public var sandbox: Bool?

    public init(
        voip_push_token: String? = nil,
        alert_push_token: String? = nil,
        bundle_id: String? = Bundle.main.bundleIdentifier,
        call_ui_mode: String? = nil,
        sandbox: Bool? = false
    ) {
        self.voip_push_token = voip_push_token
        self.alert_push_token = alert_push_token
        self.bundle_id = bundle_id
        self.call_ui_mode = call_ui_mode
        self.sandbox = sandbox
    }
}

public struct SystemAlertWire: Codable, Hashable, Identifiable, Sendable {
    public var id: String { alert_id }
    public var alert_id: String
    public var severity: String?
    public var title: String?
    public var body: String?
    public var timestamp_ms: ProtoInt64?

    enum CodingKeys: String, CodingKey {
        case alert_id, severity, title, body, timestamp_ms
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.alert_id = (try c.decodeIfPresent(String.self, forKey: .alert_id)) ?? UUID().uuidString.lowercased()
        self.severity = try c.decodeIfPresent(String.self, forKey: .severity)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.body = try c.decodeIfPresent(String.self, forKey: .body)
        self.timestamp_ms = try c.decodeIfPresent(ProtoInt64.self, forKey: .timestamp_ms)
    }
}

public struct HeartbeatWire: Codable, Hashable, Sendable {
    public var client_time_ms: ProtoInt64?
    public var server_time_ms: ProtoInt64?

    public init(client_time_ms: Int64) {
        self.client_time_ms = ProtoInt64(client_time_ms)
    }
}

/// Canonical JSON Envelope matching Go `protojson` serialization of `cellbridge.v1.Envelope`.
public struct BridgeEnvelope: Codable, Sendable {
    public var seq: ProtoUInt64?
    public var ack: ProtoUInt64?
    public var msg_id: String?
    public var type: String?
    public var timestamp_ms: ProtoInt64?
    public var sender_role: DeviceRoleWire?
    public var device_id: String?

    public var sim_status_sync: SimStatusSyncWire?
    public var call_inbound_ringing: CallInboundRingingWire?
    public var call_answer: CallAnswerWire?
    public var call_reject: CallRejectWire?
    public var call_dial: CallDialWire?
    public var call_dtmf: CallDtmfWire?
    public var call_hangup: CallHangupWire?
    public var call_hold: CallHoldWire?
    public var call_quality: CallQuality?
    public var call_state_changed: CallStateChangedWire?
    public var rtc_sdp: RtcSdpWire?
    public var rtc_ice: RtcIceWire?
    public var turn_credentials: TurnCredentialsWire?
    public var sms_inbound: SmsInboundWire?
    public var sms_ack: SmsAckWire?
    public var sms_outbound: SmsOutboundWire?
    public var sms_send_result: SmsSendResultWire?
    public var device_command: DeviceCommandWire?
    public var device_command_result: DeviceCommandResultWire?
    public var sync_pull: SyncPullWire?
    public var sync_snapshot: SyncSnapshotWire?
    public var push_token_register: PushTokenRegisterWire?
    public var system_alert: SystemAlertWire?
    public var heartbeat: HeartbeatWire?
    public var call_shield_policy: CallShieldPolicyWire?
    public var call_intercepted: CallLogEntryWire?

    public init(type: String) {
        self.msg_id = UUID().uuidString
        self.type = type
        self.timestamp_ms = ProtoInt64(Int64(Date().timeIntervalSince1970 * 1000))
        self.sender_role = .ios
    }
}

/// Human-friendly relative timestamp & call duration formatter shared across SMS and Call Log views.
public enum BridgeTimestampFormatter {
    public static func formatListTimestamp(ms: Int64, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard ms > 0 else { return "" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let nowComps = calendar.dateComponents([.year], from: now)
        let hhmm = String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)

        if calendar.isDate(date, inSameDayAs: now) {
            return hhmm
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天 \(hhmm)"
        }
        if comps.year == nowComps.year {
            return String(format: "%02d-%02d %@", comps.month ?? 1, comps.day ?? 1, hhmm)
        }
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    public static func formatCallDuration(answeredAtMs: Int64, endedAtMs: Int64) -> String? {
        guard answeredAtMs > 0, endedAtMs > answeredAtMs else { return nil }
        let totalSec = max(1, Int((endedAtMs - answeredAtMs) / 1000))
        let hours = totalSec / 3600
        let mins = (totalSec % 3600) / 60
        let secs = totalSec % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }
}
