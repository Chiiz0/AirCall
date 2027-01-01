import SwiftUI

public struct RootTabView: View {
    @Bindable var state: BridgeAppState
    @State private var isCallMinimized: Bool = false

    public init(state: BridgeAppState) {
        self.state = state
    }

    public var body: some View {
        ZStack {
            TabView(selection: $state.selectedTab) {
                DualSimDialerView(state: state)
                    .tabItem {
                        Label("双卡拨号", systemImage: "phone.fill")
                    }
                    .tag(BridgeTab.dialer)

                SmsConversationsView(state: state)
                    .tabItem {
                        Label("短信会话", systemImage: "message.fill")
                    }
                    .badge(totalUnreadCount)
                    .tag(BridgeTab.sms)

                CallShieldView(state: state)
                    .tabItem {
                        Label("骚扰拦截", systemImage: "shield.lefthalf.filled")
                    }
                    .badge(state.unreadInterceptCount)
                    .tag(BridgeTab.shield)

                OnePlusMonitorView(state: state)
                    .tabItem {
                        Label("网关监控", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .tag(BridgeTab.monitor)

                GatewaySettingsView(state: state)
                    .tabItem {
                        Label("网关配置", systemImage: "gearshape.fill")
                    }
                    .tag(BridgeTab.settings)
            }

            if let call = state.activeCall, !isCallMinimized {
                ActiveCallOverlayView(state: state, call: call) {
                    withAnimation(.spring(duration: 0.28)) {
                        isCallMinimized = true
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(10)
            }
        }
        .safeAreaInset(edge: .top) {
            if let call = state.activeCall, isCallMinimized {
                Button {
                    withAnimation(.spring(duration: 0.28)) {
                        isCallMinimized = false
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "phone.fill")
                            .foregroundStyle(.white)
                        Text("\(call.simLabel) · \(call.remoteDisplayName ?? state.displayName(for: call.remoteNumber) ?? call.remoteNumber)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        if let connectedAt = call.connectedAt {
                            TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                                let sec = max(0, Int(ctx.date.timeIntervalSince(connectedAt)))
                                Text(String(format: "%02d:%02d", sec / 60, sec % 60))
                                    .font(.caption.monospacedDigit().weight(.bold))
                                    .foregroundStyle(.white)
                            }
                        } else {
                            Text("呼叫中")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        Text("返回通话")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.22), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.green.gradient, in: Capsule())
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .shadow(radius: 4)
                }
                .buttonStyle(.plain)
            }
        }
        .onChange(of: state.activeCall?.callID) { _, newCallID in
            isCallMinimized = false
            UIApplication.shared.isIdleTimerDisabled = (newCallID != nil)
        }
        .overlay(alignment: .top) {
            if let banner = state.pairingBannerMessage {
                Text(banner)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 8)
                    .zIndex(20)
                    .task(id: banner) {
                        try? await Task.sleep(for: .seconds(2.5))
                        state.pairingBannerMessage = nil
                    }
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
    let onMinimize: () -> Void

    @State private var showKeypad = false
    @State private var dtmfHistory = ""

    private var recentFreshOtp: String? {
        let cutoffMs = Int64(Date().timeIntervalSince1970 * 1000) - 10 * 60 * 1000
        return state.allMessages.reversed().first {
            $0.direction == "inbound" && $0.timestampMs >= cutoffMs && ($0.extractedOtp?.isEmpty == false)
        }?.extractedOtp
    }

    private let dtmfRows: [[String]] = [
        ["1", "2", "3"],
        ["4", "5", "6"],
        ["7", "8", "9"],
        ["*", "0", "#"]
    ]

    var body: some View {
        VStack(spacing: 24) {
            HStack {
                Button {
                    onMinimize()
                } label: {
                    Label("查看短信", systemImage: "chevron.down.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }

                Text(call.simLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.blue.opacity(0.35), in: Capsule())

                Spacer()

                Text("RTC: \(state.rtcConnectionState.uppercased())")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)

            Spacer()

            VStack(spacing: 10) {
                let resolvedName = call.remoteDisplayName ?? state.displayName(for: call.remoteNumber)
                Text(resolvedName ?? call.remoteNumber)
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                if resolvedName != nil {
                    Text(call.remoteNumber)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                }

                if call.isOnHold {
                    Text("通话保持中 (HOLD)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                } else if let connectedAt = call.connectedAt {
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        let elapsed = max(0, Int(context.date.timeIntervalSince(connectedAt)))
                        Text(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                            .font(.title3.monospacedDigit())
                            .foregroundStyle(.green)
                    }
                } else if call.isOutgoing && call.state == .alerting {
                    Text("对方振铃中...")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.green.opacity(0.9))
                } else {
                    Text(call.isOutgoing ? "正在通过 \(state.gatewayModel) 基带呼出..." : "来电振铃中...")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                }

                if !dtmfHistory.isEmpty {
                    Text(dtmfHistory)
                        .font(.headline.monospaced())
                        .foregroundStyle(.yellow)
                }

                if call.connectedAt != nil, let otp = recentFreshOtp {
                    Button {
                        for ch in otp {
                            dtmfHistory.append(ch)
                            state.sendDTMF(String(ch))
                        }
                    } label: {
                        Label("一键按键输入最新短信验证码 \(otp)", systemImage: "number.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.blue.opacity(0.45), in: Capsule())
                    }
                }
            }

            if showKeypad {
                VStack(spacing: 14) {
                    ForEach(dtmfRows, id: \.self) { row in
                        HStack(spacing: 24) {
                            ForEach(row, id: \.self) { key in
                                Button {
                                    DialerFeedbackEngine.shared.playKeypadPress(key, playTone: true)
                                    dtmfHistory.append(key)
                                    state.sendDTMF(key)
                                } label: {
                                    Text(key)
                                        .font(.system(size: 32, weight: .regular))
                                        .frame(width: 74, height: 74)
                                        .background(Color.white.opacity(0.16), in: Circle())
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
            }

            Spacer()

            if !call.isOutgoing && call.connectedAt == nil {
                // Incoming call ringing in-app: present Decline + Answer side-by-side!
                HStack(spacing: 72) {
                    VStack(spacing: 10) {
                        Button {
                            DialerFeedbackEngine.shared.playCallAction()
                            state.callUIManager.hangupActiveCallLocally()
                        } label: {
                            Image(systemName: "phone.down.fill")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 78, height: 78)
                                .background(Color.red, in: Circle())
                        }
                        Text("拒接")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                    }

                    VStack(spacing: 10) {
                        Button {
                            DialerFeedbackEngine.shared.playCallAction()
                            state.callUIManager.answerActiveCallLocally()
                        } label: {
                            Image(systemName: "phone.fill")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 78, height: 78)
                                .background(Color.green, in: Circle())
                        }
                        Text("接听")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(.bottom, 44)
            } else {
                HStack(spacing: 26) {
                    callControlCircle(
                        icon: call.isMuted ? "mic.slash.fill" : "mic.fill",
                        title: "静音",
                        active: call.isMuted
                    ) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        state.callUIManager.setMutedLocally(!call.isMuted)
                    }

                    if call.connectedAt != nil {
                        callControlCircle(
                            icon: "pause.fill",
                            title: "保持",
                            active: call.isOnHold
                        ) {
                            DialerFeedbackEngine.shared.playSelectionTick()
                            state.callUIManager.setOnHoldLocally(!call.isOnHold)
                        }
                    }

                    callControlCircle(
                        icon: "circle.grid.3x3.fill",
                        title: "拨号键盘",
                        active: showKeypad
                    ) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        showKeypad.toggle()
                    }

                    callControlCircle(
                        icon: call.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.wave.1.fill",
                        title: "免提",
                        active: call.isSpeakerOn
                    ) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        state.callUIManager.setSpeakerLocally(!call.isSpeakerOn)
                    }
                }

                Button {
                    DialerFeedbackEngine.shared.playCallAction()
                    state.callUIManager.hangupActiveCallLocally()
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 31, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 78, height: 78)
                        .background(Color.red, in: Circle())
                }
                .padding(.bottom, 38)
            }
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
