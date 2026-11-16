import SwiftUI

public struct OnePlusMonitorView: View {
    @Bindable var state: BridgeAppState
    @State private var confirmAirplaneReset = false

    public var body: some View {
        NavigationStack {
            List {
                Section("中继与硬件状态") {
                    LabeledContent("信令服务器", value: state.serverConnected ? "TLS 1.3 已连接" : "重连中...")
                    LabeledContent("一加 11 网关", value: state.androidOnline ? "\(state.gatewayModel) 在线" : "离线")
                    LabeledContent("系统固件", value: state.gatewayOS)
                    LabeledContent("运行时长", value: formatUptime(state.gatewayUptimeSec))
                    LabeledContent("基带自愈次数", value: "\(state.basebandHealCount) 次")
                }

                Section("双卡射频与 VoLTE 注册") {
                    if state.sims.isEmpty {
                        Text("尚未收到双卡状态上报")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.sims) { sim in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(sim.displayLabel)
                                        .font(.headline)
                                    Spacer()
                                    Text(sim.in_service == true ? (sim.network_type ?? "5G NR") : "无服务")
                                        .font(.caption.weight(.bold))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background((sim.in_service == true ? Color.green : Color.red).opacity(0.16), in: Capsule())
                                }
                                HStack(spacing: 16) {
                                    Label("\(sim.signal_dbm ?? -110) dBm", systemImage: "cellularbars")
                                    Label(sim.volte_registered == true ? "VoLTE 已注册" : "VoLTE 未就绪", systemImage: "waveform.badge.checkmark")
                                    if let num = sim.phone_number, !num.isEmpty {
                                        Text(num)
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section("Oplus 智能电池旁路守护") {
                    let level = state.battery?.level_percent ?? 50
                    let temp = state.battery?.temperature_c ?? 31.0
                    let bypass = state.battery?.charge_bypass_active ?? false
                    let limitEnabled = state.battery?.charge_limit_enabled ?? true

                    LabeledContent("当前电量", value: "\(level)%")
                    LabeledContent("电池温度") {
                        Text(String(format: "%.1f °C", temp))
                            .foregroundStyle(temp >= 42.0 ? .red : .primary)
                    }
                    LabeledContent("旁路断电状态", value: bypass ? "已暂停充电 (保持 ~50%)" : "允许补电中")

                    Toggle(isOn: Binding(
                        get: { limitEnabled },
                        set: { enabled in
                            state.triggerRemoteCommand(.setChargeLimit, boolArg: enabled)
                        }
                    )) {
                        Text("锁定 45%–55% 电池寿命保护")
                    }
                }

                Section("SM8550 纯数字通话音频引擎") {
                    LabeledContent("当前策略", value: state.audioTelemetry?.active_strategy ?? "MODE_CALL_REDIRECT")
                    LabeledContent("采样率 / 帧长", value: "\(state.audioTelemetry?.sample_rate_hz ?? 48000)Hz / 20ms")
                    LabeledContent("AEC / NS 旁路", value: (state.audioTelemetry?.aec_disabled ?? true) ? "已关闭 (无损双讲)" : "开启")

                    Button {
                        state.triggerRemoteCommand(.runAudioLoopbackTest)
                    } label: {
                        Label("触发远程音频引擎健康自检", systemImage: "waveform.path.ecg")
                    }

                    if !state.lastDiagnosticSummary.isEmpty {
                        Text(state.lastDiagnosticSummary)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section("远程无人值守运维") {
                    Button {
                        state.triggerRemoteCommand(.forceSyncStatus)
                    } label: {
                        Label("立即刷新一加 11 实时遥测", systemImage: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        confirmAirplaneReset = true
                    } label: {
                        Label("一键切换飞行模式重驻网 (修复基带假死)", systemImage: "airplane.circle.fill")
                    }
                }
            }
            .navigationTitle("一加 11 监控")
            .confirmationDialog(
                "确认在一加 11 上执行 5 秒飞行模式切换并重新注册 5G/VoLTE 基带？",
                isPresented: $confirmAirplaneReset,
                titleVisibility: .visible
            ) {
                Button("立即重驻网", role: .destructive) {
                    state.triggerRemoteCommand(.toggleAirplaneRecover)
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private func formatUptime(_ seconds: Int64) -> String {
        guard seconds > 0 else { return "--" }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3600
        let mins = (seconds % 3600) / 60
        if days > 0 {
            return "\(days)天 \(hours)小时 \(mins)分"
        }
        return "\(hours)小时 \(mins)分"
    }
}
