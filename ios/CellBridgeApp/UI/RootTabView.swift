import SwiftUI

public struct RootTabView: View {
    @Bindable var state: BridgeAppState

    public init(state: BridgeAppState) {
        self.state = state
    }

    public var body: some View {
        ZStack {
            TabView {
                DualSimDialerView(state: state)
                    .tabItem {
                        Label("双卡拨号", systemImage: "phone.fill")
                    }

                SmsConversationsView(state: state)
                    .tabItem {
                        Label("短信会话", systemImage: "message.fill")
                    }
                    .badge(totalUnreadCount)

                OnePlusMonitorView(state: state)
                    .tabItem {
                        Label("一加11监控", systemImage: "antenna.radiowaves.left.and.right")
                    }

                GatewaySettingsView(state: state)
                    .tabItem {
                        Label("网关配置", systemImage: "gearshape.fill")
                    }
            }

            if let call = state.activeCall {
                ActiveCallOverlayView(state: state, call: call)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(10)
            }
        }
        .animation(.spring(duration: 0.3), value: state.activeCall != nil)
    }

    private var totalUnreadCount: Int {
        state.threads.reduce(0) { $0 + $1.unreadCount }
    }
}

private struct ActiveCallOverlayView: View {
    @Bindable var state: BridgeAppState
    let call: ActiveCallSession

    @State private var showKeypad = false
    @State private var dtmfHistory = ""

    private let dtmfRows: [[String]] = [
        ["1", "2", "3"],
        ["4", "5", "6"],
        ["7", "8", "9"],
        ["*", "0", "#"]
    ]

    var body: some View {
        VStack(spacing: 24) {
            HStack {
                Text(call.simLabel)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.blue.opacity(0.25), in: Capsule())

                Spacer()

                Text("RTC: \(state.rtcConnectionState.uppercased())")
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)

            Spacer()

            VStack(spacing: 10) {
                Text(call.remoteNumber)
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)

                if let connectedAt = call.connectedAt {
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        let elapsed = max(0, Int(context.date.timeIntervalSince(connectedAt)))
                        Text(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                            .font(.title3.monospacedDigit())
                            .foregroundStyle(.green)
                    }
                } else {
                    Text(call.isOutgoing ? "正在通过一加 11 基带呼出..." : "来电振铃中...")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                }

                if !dtmfHistory.isEmpty {
                    Text(dtmfHistory)
                        .font(.headline.monospaced())
                        .foregroundStyle(.yellow)
                }
            }

            if showKeypad {
                VStack(spacing: 12) {
                    ForEach(dtmfRows, id: \.self) { row in
                        HStack(spacing: 22) {
                            ForEach(row, id: \.self) { key in
                                Button {
                                    dtmfHistory.append(key)
                                    state.sendDTMF(key)
                                } label: {
                                    Text(key)
                                        .font(.title2.weight(.medium))
                                        .frame(width: 64, height: 64)
                                        .background(Color.white.opacity(0.15), in: Circle())
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
            }

            Spacer()

            HStack(spacing: 36) {
                callControlCircle(
                    icon: call.isMuted ? "mic.slash.fill" : "mic.fill",
                    title: "静音",
                    active: call.isMuted
                ) {
                    state.callUIManager.setMutedLocally(!call.isMuted)
                }

                callControlCircle(
                    icon: "circle.grid.3x3.fill",
                    title: "拨号键盘",
                    active: showKeypad
                ) {
                    showKeypad.toggle()
                }

                callControlCircle(
                    icon: call.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.wave.1.fill",
                    title: "免提",
                    active: call.isSpeakerOn
                ) {
                    state.callUIManager.setSpeakerLocally(!call.isSpeakerOn)
                }
            }

            Button {
                state.callUIManager.hangupActiveCallLocally()
            } label: {
                Image(systemName: "phone.down.fill")
                    .font(.title)
                    .foregroundStyle(.white)
                    .frame(width: 74, height: 74)
                    .background(Color.red, in: Circle())
            }
            .padding(.bottom, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.11, blue: 0.18), Color.black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        )
        .foregroundStyle(.white)
    }

    private func callControlCircle(icon: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.title3)
                    .frame(width: 58, height: 58)
                    .background(active ? Color.white : Color.white.opacity(0.16), in: Circle())
                    .foregroundStyle(active ? Color.black : Color.white)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
    }
}
