import SwiftUI

/// The summary and its details share the latest gateway snapshot. A disconnected
/// gateway can retain a snapshot, but never receives a queued maintenance action.
struct GatewayStatusView: View {
    let state: BridgeAppState
    @Environment(\.dynamicTypeSize) private var typeSize

    private var online: Bool { state.serverConnected && state.androidOnline }
    private var tint: Color { state.isDemoMode ? .purple : online ? .green : .orange }
    private var status: String {
        if state.isDemoMode { return "演示" }
        if !state.serverConnected { return "中继重连中" }
        return online ? "在线" : "网关离线"
    }

    private var batterySymbol: String {
        guard let level = state.battery?.level_percent else { return "battery.0percent" }
        let rounded = min(4, max(0, (level + 12) / 25)) * 25
        return "battery.\(rounded)percent"
    }

    var body: some View {
        Section {
            NavigationLink {
                GatewayDeviceDetails(state: state)
            } label: {
                VStack(alignment: .leading, spacing: 15) {
                    HStack(spacing: 12) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.title2.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 13))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(state.gatewayModel).font(.headline)
                            HStack(spacing: 5) {
                                Circle().fill(tint).frame(width: 7, height: 7)
                                Text(status)
                                if !online && !state.sims.isEmpty {
                                    Text("· 上次上报")
                                } else if state.gatewayUptimeSec > 0 {
                                    Text("· 已运行 \(uptime(state.gatewayUptimeSec))")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                        : AnyLayout(HStackLayout(alignment: .top, spacing: 4))
                    layout {
                        metric("电量", state.battery?.level_percent.map { "\($0)%" } ?? "—",
                               icon: batterySymbol, color: (state.battery?.level_percent ?? 50) < 20 ? .red : .green)
                        metric("温度", state.battery?.temperature_c.map { String(format: "%.1f °C", $0) } ?? "—",
                               icon: "thermometer.medium", color: (state.battery?.temperature_c ?? 0) >= 42 ? .red : .orange)
                        metric("中继延迟", state.serverConnected ? state.signalingRttMs.map { "\($0) ms" } ?? "—" : "—",
                               icon: "waveform.path", color: .blue)
                    }
                }
                .padding(.vertical, 6)
            }
            .accessibilityHint("查看设备详情、电池保护和网络恢复")
        }
        Section {
            if state.sims.isEmpty {
                Text(online ? "等待 SIM 卡状态上报" : "暂无 SIM 卡状态").foregroundStyle(.secondary)
            } else {
                ForEach(state.sims.sorted { ($0.slot_index ?? 0) < ($1.slot_index ?? 0) }) { sim in
                    simRow(sim)
                }
            }
        } header: {
            Text(online ? "蜂窝网络" : "蜂窝网络 · 上次上报")
        }
    }

    private func metric(_ title: String, _ value: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: icon).foregroundStyle(color)
                Text(title).foregroundStyle(.secondary)
            }
            .font(.caption)
            Text(value)
                .font(.system(.headline, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func simRow(_ sim: SimCardStatusWire) -> some View {
        let slot = (sim.slot_index ?? 0) + 1
        let carrier = sim.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let number = sim.phone_number?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let network = sim.in_service == false ? "无服务" : sim.network_type ?? "—"
        let details = [
            number.isEmpty ? sim.iccid_suffix.map { "ICCID ···\($0)" } : number,
            sim.volte_registered.map { $0 ? "VoLTE" : "VoLTE 未注册" }
        ].compactMap { $0 }.joined(separator: "  ·  ")
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: 10) {
                Text("\(slot)")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .frame(minWidth: 25, minHeight: 29)
                    .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(.tint)
                    .accessibilityLabel("SIM 卡 \(slot)")
                VStack(alignment: .leading, spacing: 4) {
                    Text(carrier.isEmpty ? "SIM \(slot)" : carrier).font(.body.weight(.medium))
                    if !details.isEmpty { Text(details).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 4) {
                HStack(spacing: 4) {
                    if sim.in_service == true, let level = sim.signal_level, (0...4).contains(level) {
                        Image(systemName: "cellularbars", variableValue: Double(level) / 4)
                            .accessibilityLabel("信号 \(level) 格")
                    }
                    Text(network)
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(!online ? Color.secondary : sim.in_service == false ? .orange : .primary)
                if let dbm = sim.signal_dbm, (-160 ... -1).contains(dbm), sim.in_service != false {
                    Text("\(dbm) dBm").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func uptime(_ seconds: Int64) -> String {
        if seconds >= 86_400 {
            let hours = (seconds % 86_400) / 3600
            return "\(seconds / 86_400) 天" + (hours > 0 ? " \(hours) 小时" : "")
        }
        if seconds >= 3600 { return "\(seconds / 3600) 小时 \((seconds % 3600) / 60) 分钟" }
        return seconds >= 60 ? "\(seconds / 60) 分钟" : "不足 1 分钟"
    }
}

private struct GatewayDeviceDetails: View {
    let state: BridgeAppState
    @State private var confirmReset = false

    private var canOperate: Bool { state.canControlGateway && !state.callUIManager.hasActiveCall && state.activeCall == nil }

    var body: some View {
        List {
            Section("设备信息") {
                LabeledContent("设备", value: state.gatewayModel)
                LabeledContent("系统与芯片", value: state.gatewayOS)
                LabeledContent("基带自动恢复", value: "\(state.basebandHealCount) 次")
            }
            Section {
                if let battery = state.battery {
                    let path = battery.chg_node_path ?? ""
                    let supported = !path.isEmpty && path != "UNSUPPORTED"
                    LabeledContent("电量", value: battery.level_percent.map { "\($0)%" } ?? "—")
                    LabeledContent("电池温度", value: battery.temperature_c.map { String(format: "%.1f °C", $0) } ?? "—")
                    LabeledContent("充电状态", value: battery.charge_bypass_active == true ? "保护暂停" :
                        battery.is_charging.map { $0 ? "充电中" : "未充电" } ?? "—")
                    if supported {
                        Toggle("电池保护", isOn: Binding(
                            get: { state.battery?.charge_limit_enabled == true },
                            set: { state.triggerRemoteCommand(.setChargeLimit, boolArg: $0) }
                        ))
                        .disabled(!state.canControlGateway || state.gatewayCommandPending)
                        DisclosureGroup("充电控制路径") {
                            Text(path).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    } else if path == "UNSUPPORTED" {
                        Text("设备不支持自动断充，仍可接收高温告警。").foregroundStyle(.secondary)
                    }
                } else {
                    Text("尚未收到电池数据").foregroundStyle(.secondary)
                }
            } header: {
                Text("电池与充电")
            } footer: {
                if let path = state.battery?.chg_node_path, !path.isEmpty && path != "UNSUPPORTED" {
                    Text("开启后，电量升至 55% 暂停充电，降至 45% 且温度合适时恢复。")
                }
            }
            Section {
                Button("重新注册蜂窝网络", role: .destructive) { confirmReset = true }
                    .disabled(!canOperate || state.gatewayCommandPending)
            } footer: {
                Text("仅在蜂窝网络异常时使用。网关将短暂开启飞行模式，通话期间不可操作。")
            }
            if state.lastGatewayCommand == .setChargeLimit || state.lastGatewayCommand == .toggleAirplaneRecover {
                GatewayCommandFeedback(state: state)
            }
        }
        .navigationTitle("设备与电池")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("将开启飞行模式 5 秒，期间无法接打电话。", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("重新注册网络", role: .destructive) {
                if canOperate { state.triggerRemoteCommand(.toggleAirplaneRecover) }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

struct GatewayAudioSettings: View {
    let state: BridgeAppState
    private var inCall: Bool { state.activeCall != nil || state.callUIManager.hasActiveCall }

    var body: some View {
        List {
            Section("音频状态") {
                let audio = state.audioTelemetry
                LabeledContent("当前策略", value: audio?.active_strategy ?? "—")
                LabeledContent("采样率", value: audio?.sample_rate_hz.map { "\($0) Hz" } ?? "—")
                LabeledContent("帧长", value: audio?.frame_ms.map { "\($0) ms" } ?? "—")
                LabeledContent("回声消除", value: audio?.aec_disabled.map { $0 ? "已关闭" : "已开启" } ?? "—")
            }
            Section {
                Menu {
                    Button("自动选择") { change("AUTO") }
                    Button("A · 通话重定向") { change("MODE_CALL_REDIRECT") }
                    Button("B · 蜂窝设备直连") { change("TYPE_TELEPHONY") }
                    Button("C · 系统兼容模式") { change("INCALL_REDIRECT_COMPAT") }
                } label: {
                    Label("更改音频策略", systemImage: "slider.horizontal.3")
                }
                Button {
                    state.triggerRemoteCommand(.runAudioLoopbackTest)
                } label: {
                    Label("运行音频自检", systemImage: "waveform.path.ecg")
                }
            } footer: {
                Text(inCall ? "请在通话结束后操作。" : "建议使用自动选择，网关会根据设备和通话状态调整音频路由。")
            }
            .disabled(inCall || !state.canControlGateway || state.gatewayCommandPending)
            if state.lastGatewayCommand == .runAudioLoopbackTest || state.lastGatewayCommand == .switchAudioStrategy {
                GatewayCommandFeedback(state: state)
            }
            if !state.lastDiagnosticSummary.isEmpty {
                Section("最近一次音频自检") {
                    Text(state.lastDiagnosticSummary).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("通话音频")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func change(_ route: String) {
        state.triggerRemoteCommand(.switchAudioStrategy, strArg: route)
    }
}

struct GatewayCommandFeedback: View {
    let state: BridgeAppState
    var body: some View {
        if state.gatewayCommandPending {
            HStack {
                ProgressView()
                Text("等待网关响应…")
            }
        } else if let message = state.gatewayCommandMessage {
            Text(message).font(.footnote).foregroundStyle(.secondary)
        }
    }
}
