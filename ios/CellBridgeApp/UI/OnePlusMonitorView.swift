import SwiftUI

public struct OnePlusMonitorView: View {
    @Bindable var state: BridgeAppState
    @State private var confirmAirplaneReset = false

    public var body: some View {
        NavigationStack {
            List {
                Section("中继与安卓网关状态") {
                    let wsStatus = if state.serverConnected {
                        if let rtt = state.signalingRttMs {
                            "TLS 1.3 已连接 (\(rtt) ms)"
                        } else {
                            "TLS 1.3 已连接"
                        }
                    } else {
                        "重连中..."
                    }
                    LabeledContent("信令服务器", value: wsStatus)
                    LabeledContent("蜂窝网关设备", value: state.androidOnline ? "\(state.gatewayModel) 在线" : "离线")
                    LabeledContent("系统与芯片平台", value: state.gatewayOS)
                    LabeledContent("运行时长", value: formatUptime(state.gatewayUptimeSec))
                    LabeledContent("基带自愈次数", value: "\(state.basebandHealCount) 次")
                }

                Section("双卡 / eSIM 射频与 VoLTE 注册") {
                    if state.sims.isEmpty {
                        Text("尚未收到双卡状态上报")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.sims) { sim in
                            let slotNum = Int((sim.slot_index ?? 0) + 1)
                            let carrier = (sim.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                                $0.isEmpty ? nil : $0
                            } ?? "卡\(slotNum)"
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text("\(slotNum)")
                                        .font(.system(size: 11, weight: .bold, design: .rounded))
                                        .frame(width: 17, height: 15)
                                        .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                                    Text(carrier)
                                        .font(.headline)
                                        .lineLimit(1)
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
                                    } else if let iccid = sim.iccid_suffix, !iccid.isEmpty {
                                        Text("ICCID ···\(iccid)")
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section("多品牌智能电池旁路守护") {
                    let level = state.battery?.level_percent ?? 50
                    let temp = state.battery?.temperature_c ?? 31.0
                    let bypass = state.battery?.charge_bypass_active ?? false
                    let limitEnabled = state.battery?.charge_limit_enabled ?? true
                    let chgNode = state.battery?.chg_node_path ?? ""
                    let nodeSupported = !chgNode.isEmpty && chgNode != "UNSUPPORTED"

                    LabeledContent("当前电量", value: "\(level)%")
                    LabeledContent("电池温度") {
                        Text(String(format: "%.1f °C", temp))
                            .foregroundStyle(temp >= 42.0 ? .red : .primary)
                    }
                    LabeledContent(
                        "旁路断电状态",
                        value: !nodeSupported
                            ? "内核无断充节点 (42°C 高温告警开启)"
                            : (bypass ? "已暂停充电 (保持 ~50%)" : "允许补电中")
                    )
                    if nodeSupported {
                        Text(chgNode)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Toggle(isOn: Binding(
                        get: { limitEnabled },
                        set: { enabled in
                            state.triggerRemoteCommand(.setChargeLimit, boolArg: enabled)
                        }
                    )) {
                        Text("锁定 45%–55% 长期插电电池保护")
                    }
                    .disabled(!nodeSupported && !chgNode.isEmpty)
                }

                Section("跨平台纯数字通话音频引擎") {
                    LabeledContent("当前策略", value: state.audioTelemetry?.active_strategy ?? "MODE_CALL_REDIRECT")
                    LabeledContent("采样率 / 帧长", value: "\(state.audioTelemetry?.sample_rate_hz ?? 48000)Hz / 20ms")
                    LabeledContent("AEC / NS 旁路", value: (state.audioTelemetry?.aec_disabled ?? true) ? "已关闭 (无损双讲)" : "开启")

                    Menu {
                        Button("AUTO (自动优选 A -> B -> C + 实时热切换)") {
                            state.triggerRemoteCommand(.switchAudioStrategy, strArg: "AUTO")
                        }
                        Button("强制策略 A: MODE_CALL_REDIRECT (AOSP 13+)") {
                            state.triggerRemoteCommand(.switchAudioStrategy, strArg: "MODE_CALL_REDIRECT")
                        }
                        Button("强制策略 B: TYPE_TELEPHONY (直绑通话声卡)") {
                            state.triggerRemoteCommand(.switchAudioStrategy, strArg: "TYPE_TELEPHONY")
                        }
                        Button("强制策略 C: INCALL_REDIRECT_COMPAT (定制 ROM 兼容)") {
                            state.triggerRemoteCommand(.switchAudioStrategy, strArg: "INCALL_REDIRECT_COMPAT")
                        }
                    } label: {
                        Label("切换数字通话音频路由策略", systemImage: "slider.horizontal.3")
                    }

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

                if !state.latestAlerts.isEmpty {
                    Section("系统与硬件告警日志") {
                        ForEach(state.latestAlerts.prefix(8)) { alert in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Image(systemName: alert.severity == "critical" ? "exclamationmark.triangle.fill" : "info.circle.fill")
                                        .foregroundStyle(alert.severity == "critical" ? .red : .orange)
                                    Text(alert.title ?? "系统通知")
                                        .font(.subheadline.weight(.semibold))
                                }
                                if let body = alert.body, !body.isEmpty {
                                    Text(body)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("远程无人值守运维") {
                    Button {
                        state.triggerRemoteCommand(.forceSyncStatus)
                    } label: {
                        Label("立即刷新网关实时遥测", systemImage: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        confirmAirplaneReset = true
                    } label: {
                        Label("一键切换飞行模式重驻网 (修复基带假死)", systemImage: "airplane.circle.fill")
                    }
                }
            }
            .navigationTitle("网关监控")
            .confirmationDialog(
                "确认在 \(state.gatewayModel) 上执行 5 秒飞行模式切换并重新注册 5G/VoLTE 基带？",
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
