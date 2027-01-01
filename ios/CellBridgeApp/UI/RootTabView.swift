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

                GatewaySettingsView(state: state)
                    .tabItem {
                        Label("网关", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .tag(BridgeTab.gateway)
            }

            if let call = state.activeCall, !isCallMinimized {
                ActiveCallOverlayView(
                    state: state,
                    call: call,
                    onMinimize: {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                            isCallMinimized = true
                        }
                    },
                    onOpenCallerSms: {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        state.selectedTab = .sms
                        let norm = PhoneNumberNormalizer.normalize(call.remoteNumber)
                        if !norm.isEmpty {
                            state.pendingNavigationSmsPeer = norm
                        }
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                            isCallMinimized = true
                        }
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(10)
            }
        }
        .safeAreaInset(edge: .top) {
            if let call = state.activeCall, isCallMinimized {
                minimizedCallStatusBar(call: call)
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
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: state.activeCall != nil)
    }

    private func minimizedCallStatusBar(call: ActiveCallSession) -> some View {
        let simInfo = resolveSimDisplay(for: call)
        let title = call.remoteDisplayName
            ?? state.displayName(for: call.remoteNumber)
            ?? DualSimDialerView.formatDialedDisplay(call.remoteNumber)

        return Button {
            DialerFeedbackEngine.shared.playSelectionTick()
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                isCallMinimized = false
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: call.isOnHold ? "pause.fill" : "phone.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)

                Text("\(simInfo.slotNumber)")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .frame(width: 15, height: 14)
                    .background(Color.white.opacity(0.26), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .foregroundStyle(.white)

                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if call.isOnHold {
                    Text("保留")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                } else if let connectedAt = call.connectedAt {
                    TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                        let sec = max(0, Int(ctx.date.timeIntervalSince(connectedAt)))
                        Text(Self.formatElapsedDuration(sec))
                            .font(.footnote.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                    }
                } else {
                    Text(call.state == .alerting ? "振铃中…" : "正在呼叫…")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }

                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                Color(red: 0.17, green: 0.74, blue: 0.34).gradient,
                in: Capsule()
            )
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
    }

    private func resolveSimDisplay(for call: ActiveCallSession) -> (slotNumber: Int, carrierName: String, isVoLTE: Bool) {
        if let matched = state.sims.first(where: { $0.sub_id == call.subID }) {
            let slotNum = Int((matched.slot_index ?? 0) + 1)
            let carrier = (matched.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? "卡\(slotNum)"
            return (slotNum, carrier, matched.volte_registered ?? true)
        }
        let fallbackSlot = call.simLabel.contains("2") ? 2 : 1
        let stripped = call.simLabel
            .replacingOccurrences(of: "SIM1", with: "")
            .replacingOccurrences(of: "SIM2", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (fallbackSlot, stripped.isEmpty ? "卡\(fallbackSlot)" : stripped, true)
    }

    fileprivate static func formatElapsedDuration(_ seconds: Int) -> String {
        let hrs = seconds / 3600
        let mins = (seconds % 3600) / 60
        let secs = seconds % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    private var totalUnreadCount: Int {
        state.threads.reduce(0) { $0 + $1.unreadCount }
    }
}

// MARK: - Native iOS In-Call Fullscreen Experience

private struct ActiveCallOverlayView: View {
    @Bindable var state: BridgeAppState
    let call: ActiveCallSession
    let onMinimize: () -> Void
    let onOpenCallerSms: () -> Void

    @State private var showKeypad = false
    @State private var showQuality = false
    @State private var dtmfHistory = ""
    @State private var isSendingOtpDtmf = false

    private let dtmfKeypadRows: [[(digit: String, sub: String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")]
    ]

    private var recentFreshOtp: String? {
        let cutoffMs = Int64(Date().timeIntervalSince1970 * 1000) - 10 * 60 * 1000
        return state.allMessages.reversed().first {
            $0.direction == "inbound" && $0.timestampMs >= cutoffMs && ($0.extractedOtp?.isEmpty == false)
        }?.extractedOtp
    }

    private var simDisplay: (slotNumber: Int, carrierName: String, isVoLTE: Bool) {
        if let matched = state.sims.first(where: { $0.sub_id == call.subID }) {
            let slotNum = Int((matched.slot_index ?? 0) + 1)
            let carrier = (matched.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? "卡\(slotNum)"
            return (slotNum, carrier, matched.volte_registered ?? true)
        }
        let fallbackSlot = call.simLabel.contains("2") ? 2 : 1
        let stripped = call.simLabel
            .replacingOccurrences(of: "SIM1", with: "")
            .replacingOccurrences(of: "SIM2", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (fallbackSlot, stripped.isEmpty ? "卡\(fallbackSlot)" : stripped, true)
    }

    var body: some View {
        GeometryReader { geo in
            let buttonSize = min(80.0, max(70.0, floor((geo.size.width - 108.0) / 3.0)))
            let columnSpacing = min(28.0, max(20.0, floor((geo.size.width - buttonSize * 3.0) / 4.2)))

            ZStack {
                nativeInCallBackdrop
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    topBar
                        .padding(.horizontal, 22)
                        .padding(.top, 10)

                    Spacer(minLength: showKeypad ? 12 : 26)

                    callerIdentityHeader

                    Spacer(minLength: showKeypad ? 16 : 36)

                    if !call.isOutgoing && call.connectedAt == nil {
                        incomingRingingSection(buttonSize: buttonSize)
                    } else if showKeypad {
                        inCallDtmfKeypadSection(buttonSize: buttonSize, columnSpacing: columnSpacing)
                            .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    } else {
                        inCallControlsSection(buttonSize: buttonSize, columnSpacing: columnSpacing)
                            .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }
                }
                .padding(.bottom, max(26, geo.safeAreaInsets.bottom > 0 ? 18 : 30))
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showQuality) {
            CallQualityView(state: state, callID: call.callID, live: true)
        }
    }

    // MARK: - Ambient Backdrop

    private var nativeInCallBackdrop: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.13, green: 0.16, blue: 0.22),
                    Color(red: 0.07, green: 0.09, blue: 0.13),
                    Color(red: 0.03, green: 0.04, blue: 0.06)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [
                    Color(red: 0.24, green: 0.33, blue: 0.48).opacity(0.32),
                    Color.clear
                ],
                center: .top,
                startRadius: 20,
                endRadius: 420
            )
        }
    }

    // MARK: - Top Minimize & SIM Line Pill

    private var topBar: some View {
        HStack {
            Button(action: onMinimize) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起通话页面")

            Spacer()

            HStack(spacing: 6) {
                Text("\(simDisplay.slotNumber)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .frame(width: 16, height: 15)
                    .background(Color.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .foregroundStyle(.white)

                Text(simDisplay.carrierName)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)

                if simDisplay.isVoLTE {
                    Text("HD")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.5)
                        .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.11), in: Capsule())

            Spacer()

            Button { showQuality = true } label: {
                Image(systemName: "chart.xyaxis.line")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("实时通话质量")
        }
    }

    // MARK: - Native Caller Name & Live Timer Header

    private var callerIdentityHeader: some View {
        let resolvedName = call.remoteDisplayName ?? state.displayName(for: call.remoteNumber)
        let formattedNumber = DualSimDialerView.formatDialedDisplay(call.remoteNumber)

        return VStack(spacing: 8) {
            if showKeypad && !dtmfHistory.isEmpty {
                let visibleDtmf = dtmfHistory.count > 15 ? String(dtmfHistory.suffix(15)) : dtmfHistory
                Text(visibleDtmf)
                    .font(.system(size: 34, weight: .regular))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .padding(.horizontal, 28)
            } else {
                callStatusSubtitle

                Text(resolvedName ?? formattedNumber)
                    .font(.system(size: showKeypad ? 28 : 34, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.72)
                    .padding(.horizontal, 24)

                if resolvedName != nil && !showKeypad {
                    Text(formattedNumber)
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(.white.opacity(0.64))
                }
            }
        }
    }

    @ViewBuilder
    private var callStatusSubtitle: some View {
        if call.isOnHold {
            Text("保留")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
        } else if let connectedAt = call.connectedAt {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(connectedAt)))
                Text(RootTabView.formatElapsedDuration(elapsed))
                    .font(.system(size: 20, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.76))
            }
        } else if !call.isOutgoing {
            Text("AirCall 语音来电")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.white.opacity(0.72))
        } else if call.state == .alerting {
            Text("对方振铃中…")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(.white.opacity(0.76))
        } else {
            Text("正在呼叫…")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(.white.opacity(0.72))
        }
    }

    // MARK: - 2x3 Native iOS In-Call Control Grid + Red End Button

    private func inCallControlsSection(buttonSize: CGFloat, columnSpacing: CGFloat) -> some View {
        let isConnected = (call.connectedAt != nil)
        let freshOtp = recentFreshOtp
        let canAutoTypeOtp = isConnected && freshOtp != nil && !isSendingOtpDtmf

        return VStack(spacing: 36) {
            VStack(spacing: 22) {
                // Row 1: 静音 | 拨号键盘 | 免提 (Classic native iOS Phone primary row)
                HStack(spacing: columnSpacing) {
                    InCallGridButton(
                        icon: call.isMuted ? "mic.slash.fill" : "mic.slash.fill",
                        title: "静音",
                        size: buttonSize,
                        isActive: call.isMuted,
                        isEnabled: true
                    ) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        state.callUIManager.setMutedLocally(!call.isMuted)
                    }

                    InCallGridButton(
                        icon: "circle.grid.3x3.fill",
                        title: "拨号键盘",
                        size: buttonSize,
                        isActive: showKeypad,
                        isEnabled: true
                    ) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showKeypad = true
                        }
                    }

                    InCallGridButton(
                        icon: "speaker.wave.3.fill",
                        title: "免提",
                        size: buttonSize,
                        isActive: call.isSpeakerOn,
                        isEnabled: true
                    ) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        state.callUIManager.setSpeakerLocally(!call.isSpeakerOn)
                    }
                }

                // Row 2: 保留 | 信息 | 验证码
                HStack(spacing: columnSpacing) {
                    InCallGridButton(
                        icon: "pause.fill",
                        title: "保留",
                        size: buttonSize,
                        isActive: call.isOnHold,
                        isEnabled: isConnected
                    ) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        state.callUIManager.setOnHoldLocally(!call.isOnHold)
                    }

                    InCallGridButton(
                        icon: "message.fill",
                        title: "信息",
                        size: buttonSize,
                        isActive: false,
                        isEnabled: true,
                        action: onOpenCallerSms
                    )

                    InCallGridButton(
                        icon: "key.fill",
                        title: freshOtp.map { "验证码 \($0)" } ?? "验证码",
                        size: buttonSize,
                        isActive: isSendingOtpDtmf,
                        isEnabled: canAutoTypeOtp,
                        hasNotificationDot: isConnected && freshOtp != nil
                    ) {
                        guard let otp = freshOtp else { return }
                        transmitOtpDigitsSequentially(otp)
                    }
                }
            }

            hangupCircleButton(size: buttonSize)
        }
    }

    // MARK: - Native In-Call 4x3 DTMF Keypad + "隐藏" Footer

    private func inCallDtmfKeypadSection(buttonSize: CGFloat, columnSpacing: CGFloat) -> some View {
        VStack(spacing: 20) {
            VStack(spacing: 14) {
                ForEach(0..<dtmfKeypadRows.count, id: \.self) { rowIdx in
                    HStack(spacing: columnSpacing) {
                        ForEach(dtmfKeypadRows[rowIdx], id: \.digit) { item in
                            Button {
                                DialerFeedbackEngine.shared.playKeypadPress(item.digit, playTone: true)
                                dtmfHistory.append(item.digit)
                                state.sendDTMF(item.digit)
                            } label: {
                                VStack(spacing: item.digit == "*" || item.digit == "#" ? 0 : 1) {
                                    if item.digit == "*" {
                                        Image(systemName: "asterisk")
                                            .font(.system(size: 24, weight: .regular))
                                            .frame(height: 36)
                                    } else {
                                        Text(item.digit)
                                            .font(.system(size: 34, weight: .regular))
                                            .frame(height: 36)
                                    }
                                    if !(item.digit == "*" || item.digit == "#") {
                                        Text(item.sub.isEmpty ? " " : item.sub)
                                            .font(.system(size: 9.5, weight: .bold))
                                            .tracking(1.8)
                                            .foregroundStyle(.white.opacity(0.68))
                                            .frame(height: 11)
                                    }
                                }
                                .foregroundStyle(.white)
                                .frame(width: buttonSize, height: buttonSize)
                                .contentShape(Circle())
                            }
                            .buttonStyle(InCallGlassCircleStyle(isActive: false))
                        }
                    }
                }
            }

            // Native iOS Phone in-call keypad footer: [empty] | [Red Hangup] | ["隐藏"]
            HStack(spacing: columnSpacing) {
                Color.clear
                    .frame(width: buttonSize, height: buttonSize)

                hangupCircleButton(size: buttonSize)

                Button {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showKeypad = false
                    }
                } label: {
                    Text("隐藏")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
    }

    // MARK: - Incoming Call Fullscreen Ringing Controls

    private func incomingRingingSection(buttonSize: CGFloat) -> some View {
        VStack(spacing: 34) {
            HStack(spacing: 96) {
                Button(action: onOpenCallerSms) {
                    VStack(spacing: 7) {
                        Image(systemName: "message.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white)
                        Text("信息")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
                .buttonStyle(.plain)

                Button(action: onMinimize) {
                    VStack(spacing: 7) {
                        Image(systemName: "iphone")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white)
                        Text("收起")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 84) {
                VStack(spacing: 10) {
                    hangupCircleButton(size: buttonSize)
                    Text("拒绝")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(.white.opacity(0.9))
                }

                VStack(spacing: 10) {
                    Button {
                        DialerFeedbackEngine.shared.playCallAction()
                        state.callUIManager.answerActiveCallLocally()
                    } label: {
                        Image(systemName: "phone.fill")
                            .font(.system(size: 31, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: buttonSize, height: buttonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(InCallActionCircleStyle(fillColor: Color(red: 0.20, green: 0.78, blue: 0.35)))

                    Text("接听")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .padding(.bottom, 10)
    }

    private func hangupCircleButton(size: CGFloat) -> some View {
        Button {
            DialerFeedbackEngine.shared.playCallAction()
            state.callUIManager.hangupActiveCallLocally()
        } label: {
            Image(systemName: "phone.down.fill")
                .font(.system(size: 31, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(InCallActionCircleStyle(fillColor: Color(red: 0.92, green: 0.23, blue: 0.21)))
        .accessibilityLabel("挂断")
    }

    private func transmitOtpDigitsSequentially(_ otp: String) {
        guard !isSendingOtpDtmf else { return }
        isSendingOtpDtmf = true
        Task { @MainActor in
            for ch in otp {
                let digit = String(ch)
                DialerFeedbackEngine.shared.playKeypadPress(digit, playTone: true)
                dtmfHistory.append(ch)
                state.sendDTMF(digit)
                try? await Task.sleep(for: .milliseconds(210))
            }
            isSendingOtpDtmf = false
        }
    }
}

// MARK: - Native In-Call Frosted Button Components

private struct InCallGridButton: View {
    let icon: String
    let title: String
    let size: CGFloat
    let isActive: Bool
    let isEnabled: Bool
    var hasNotificationDot: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 9) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: icon)
                        .font(.system(size: 27, weight: .regular))
                        .foregroundStyle(isActive ? Color.black : Color.white.opacity(isEnabled ? 1.0 : 0.36))
                        .frame(width: size, height: size)
                        .contentShape(Circle())

                    if hasNotificationDot {
                        Circle()
                            .fill(Color(red: 0.20, green: 0.84, blue: 0.38))
                            .frame(width: 11, height: 11)
                            .overlay(Circle().stroke(Color.black.opacity(0.45), lineWidth: 1.5))
                            .offset(x: -4, y: 4)
                    }
                }
                .background(
                    Circle()
                        .fill(isActive ? Color.white : Color.white.opacity(isEnabled ? 0.15 : 0.08))
                )

                Text(title)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.white.opacity(isEnabled ? 0.90 : 0.38))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(width: size + 16)
            }
        }
        .buttonStyle(InCallGridPressStyle())
        .disabled(!isEnabled)
    }
}

private struct InCallGridPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .opacity(configuration.isPressed ? 0.84 : 1.0)
            .animation(
                configuration.isPressed
                    ? .easeOut(duration: 0.05)
                    : .easeOut(duration: 0.20),
                value: configuration.isPressed
            )
    }
}

private struct InCallGlassCircleStyle: ButtonStyle {
    let isActive: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle()
                    .fill(
                        isActive
                            ? Color.white
                            : Color.white.opacity(configuration.isPressed ? 0.34 : 0.15)
                    )
            )
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(
                configuration.isPressed
                    ? .easeOut(duration: 0.04)
                    : .easeOut(duration: 0.22),
                value: configuration.isPressed
            )
    }
}

private struct InCallActionCircleStyle: ButtonStyle {
    let fillColor: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle()
                    .fill(fillColor)
                    .overlay(
                        Circle()
                            .fill(Color.black.opacity(configuration.isPressed ? 0.22 : 0.0))
                    )
                    .shadow(color: fillColor.opacity(0.32), radius: 10, y: 4)
            )
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(
                configuration.isPressed
                    ? .easeOut(duration: 0.05)
                    : .spring(response: 0.25, dampingFraction: 0.78),
                value: configuration.isPressed
            )
    }
}
