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

// MARK: - Protobuf Enums (proto/cellbridge/v1/bridge.proto)

public enum DeviceRoleWire: String, Codable, Sendable {
    case unspecified = "DEVICE_ROLE_UNSPECIFIED"
    case android = "DEVICE_ROLE_ANDROID"
    case ios = "DEVICE_ROLE_IOS"
    case server = "DEVICE_ROLE_SERVER"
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
}

public enum SdpTypeWire: String, Codable, Sendable {
    case unspecified = "SDP_TYPE_UNSPECIFIED"
    case offer = "SDP_TYPE_OFFER"
    case pranswer = "SDP_TYPE_PRANSWER"
    case answer = "SDP_TYPE_ANSWER"
    case rollback = "SDP_TYPE_ROLLBACK"
}

public enum SmsDeliveryStatusWire: String, Codable, Sendable {
    case unspecified = "SMS_DELIVERY_STATUS_UNSPECIFIED"
    case queued = "SMS_DELIVERY_STATUS_QUEUED"
    case sentToCarrier = "SMS_DELIVERY_STATUS_SENT_TO_CARRIER"
    case delivered = "SMS_DELIVERY_STATUS_DELIVERED"
    case failed = "SMS_DELIVERY_STATUS_FAILED"
}

public enum DeviceCommandTypeWire: String, Codable, Sendable {
    case unspecified = "DEVICE_COMMAND_TYPE_UNSPECIFIED"
    case toggleAirplaneRecover = "DEVICE_COMMAND_TYPE_TOGGLE_AIRPLANE_RECOVER"
    case setChargeLimit = "DEVICE_COMMAND_TYPE_SET_CHARGE_LIMIT"
    case runAudioLoopbackTest = "DEVICE_COMMAND_TYPE_RUN_AUDIO_LOOPBACK_TEST"
    case forceSyncStatus = "DEVICE_COMMAND_TYPE_FORCE_SYNC_STATUS"
    case switchAudioStrategy = "DEVICE_COMMAND_TYPE_SWITCH_AUDIO_STRATEGY"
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

    public var displayLabel: String {
        let slot = (slot_index ?? 0) + 1
        let carrier = (carrier_name?.isEmpty == false) ? carrier_name! : "运营商"
        return "SIM\(slot) \(carrier)"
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

public struct CallStateChangedWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var state: CallStateWire?
    public var sub_id: Int32?
    public var slot_index: Int32?
    public var remote_number: String?
    public var sim_label: String?
    public var hangup_reason: HangupReasonWire?
}

public struct RtcSdpWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var sdp_type: SdpTypeWire
    public var sdp: String
    public var ice_restart: Bool?

    public init(call_id: String, sdp_type: SdpTypeWire, sdp: String, ice_restart: Bool? = nil) {
        self.call_id = call_id
        self.sdp_type = sdp_type
        self.sdp = sdp
        self.ice_restart = ice_restart
    }
}

public struct RtcIceWire: Codable, Hashable, Sendable {
    public var call_id: String
    public var candidate: String
    public var sdp_mid: String?
    public var sdp_mline_index: Int32?

    public init(call_id: String, candidate: String, sdp_mid: String? = "0", sdp_mline_index: Int32? = 0) {
        self.call_id = call_id
        self.candidate = candidate
        self.sdp_mid = sdp_mid
        self.sdp_mline_index = sdp_mline_index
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

    public init(type: String) {
        self.msg_id = UUID().uuidString
        self.type = type
        self.timestamp_ms = ProtoInt64(Int64(Date().timeIntervalSince1970 * 1000))
        self.sender_role = .ios
    }
}
