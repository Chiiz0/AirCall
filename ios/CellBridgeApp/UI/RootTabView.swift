import SwiftUI

public struct RootTabView: View {
    @Bindable var state: BridgeAppState
    @State private var isCallMinimized = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var callAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86)
    }

    public init(state: BridgeAppState) {
        self.state = state
    }

    public var body: some View {
        let showingCall = state.activeCall != nil && !isCallMinimized
        ZStack {
            TabView(selection: $state.selectedTab) {
                DualSimDialerView(state: state)
                    .tabItem {
                        Label("双卡拨号", systemImage: "phone.fill")
                    }
                    .tag(BridgeTab.dialer)

                SmsConversationsView(state: state)
                    .id(state.smsSession)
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
            .allowsHitTesting(!showingCall)
            .accessibilityHidden(showingCall)
            #if compiler(>=6.2)
            .modifier(AdaptiveTabBar(reduceMotion: reduceMotion))
            #endif

            if let call = state.activeCall, !isCallMinimized {
                ActiveCallOverlayView(
                    state: state,
                    call: call,
                    onMinimize: {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        withAnimation(callAnimation) {
                            isCallMinimized = true
                        }
                    },
                    onOpenCallerSms: {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        state.openSMS(to: call.remoteNumber, subID: call.subID)
                        withAnimation(callAnimation) {
                            isCallMinimized = true
                        }
                    }
                )
                .id(call.uuid)
                .preferredColorScheme(.dark)
                .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
                .zIndex(10)
            }
        }
        .safeAreaInset(edge: .top) {
            if let call = state.activeCall, isCallMinimized {
                minimizedCallStatusBar(call: call)
                    .adaptiveStatusPlacement()
            }
        }
        .onChange(of: state.activeCall?.callID, initial: true) { _, newCallID in
            isCallMinimized = false
            UIApplication.shared.isIdleTimerDisabled = (newCallID != nil)
        }
        .onChange(of: showingCall, initial: true) { _, visible in
            if visible {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
        .overlay(alignment: .top) {
            if let banner = state.pairingBannerMessage {
                AirCallBanner(message: banner)
                    .task(id: banner) {
                        try? await Task.sleep(for: .seconds(2.5))
                        guard !Task.isCancelled, state.pairingBannerMessage == banner else { return }
                        state.pairingBannerMessage = nil
                    }
            }
        }
        .animation(callAnimation, value: showingCall)
    }

    private func minimizedCallStatusBar(call: ActiveCallSession) -> some View {
        let simInfo = CallLineDisplay(subID: call.subID, label: call.simLabel, slotIndex: call.slotIndex, sims: state.sims)
        let identity = call.identity(in: state)

        return Button {
            DialerFeedbackEngine.shared.playSelectionTick()
            withAnimation(callAnimation) {
                isCallMinimized = false
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: call.isOnHold ? "pause.fill" : "phone.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)

                if let slot = simInfo.slotNumber {
                    SIMSlotBadge(slot: slot)
                        .environment(\.colorScheme, .dark)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(identity.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                    if let region = identity.region {
                        Text(region)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.85))
                            .accessibilityLabel("号码归属地 \(region)")
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)

                Spacer(minLength: 0)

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
                    Text(!call.isOutgoing ? "来电" : call.state == .alerting ? "振铃中…" : "正在呼叫…")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }

                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .modifier(StatusSurface(isCall: true))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.top, 4)
        .accessibilityHint("返回通话")
        .accessibilityIdentifier("call.restore")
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

#if compiler(>=6.2)
private struct AdaptiveTabBar: ViewModifier {
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(reduceMotion ? .never : .onScrollDown)
        } else {
            content
        }
    }
}
#endif

extension View {
    /// On tall windows the sidebar overlays the destination. On wide windows
    /// keep both columns in place as the user moves between rows.
    func adaptiveColumns<Selection: Equatable>(
        _ visibility: Binding<NavigationSplitViewVisibility>, selection: Selection?
    ) -> some View {
        navigationSplitViewStyle(.balanced)
            .modifier(SplitColumns(visibility: visibility, selection: selection))
    }
}

private struct SplitColumns<Selection: Equatable>: ViewModifier {
    @Binding var visibility: NavigationSplitViewVisibility
    let selection: Selection?
    @State private var tall = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { $0.size.height > $0.size.width } action: { isTall in
                tall = isTall
                visibility = isTall && selection != nil ? .automatic : .all
            }
            .onChange(of: selection) { _, destination in
                visibility = tall && destination != nil ? .automatic : .all
            }
    }
}

struct AirCallBanner: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .modifier(StatusSurface(isCall: false))
            .padding(.top, 8)
            .adaptiveStatusPlacement()
            .allowsHitTesting(false)
    }
}

private struct StatusSurface: ViewModifier {
    let isCall: Bool
    private let green = Color(red: 0.03, green: 0.46, blue: 0.23)

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(isCall ? .regular.tint(green).interactive() : .regular, in: Capsule())
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder private func fallback(_ content: Content) -> some View {
        if isCall {
            content.background(green.gradient, in: Capsule())
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

private extension View {
    // Status capsules sit above the tabs, outside any navigation split view.
    // Keep the entire control on one side of an active vertical division.
    func adaptiveStatusPlacement() -> some View {
        modifier(StatusPlacement())
    }
}

private struct StatusPlacement: ViewModifier {
    @State private var excludedWidth: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: 480)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
            .padding(.trailing, excludedWidth)
            #if compiler(>=6.4) && !AIRCALL_SDK_27_0
            .onGeometryChange(for: CGFloat.self) { proxy in
                if #available(iOS 27.1, *),
                   let fold = proxy.reservedRegions(kind: .division).first(where: { $0.frame.height > $0.frame.width }),
                   fold.frame.minX > 0, fold.frame.minX < proxy.size.width {
                    return min(proxy.size.width, proxy.size.width - fold.frame.minX + fold.margins.leading)
                }
                return 0
            } action: { width in
                excludedWidth = width
            }
            #endif
    }
}

// MARK: - Native iOS In-Call Fullscreen Experience

private extension ActiveCallSession {
    @MainActor func identity(in state: BridgeAppState) -> CallerIdentity {
        CallerIdentity(
            number: remoteNumber.count <= 6 ? remoteNumber : DualSimDialerView.formatDialedDisplay(remoteNumber),
            name: remoteDisplayName ?? state.displayName(for: remoteNumber),
            region: remoteRegion
        )
    }
}

private struct ActiveCallOverlayView: View {
    @Bindable var state: BridgeAppState
    let call: ActiveCallSession
    let onMinimize: () -> Void
    let onOpenCallerSms: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .footnote) private var captionHeight: CGFloat = 18

    // These belong to the session, above the layout that changes during a fold.
    @State private var showKeypad = false
    @State private var showQuality = false
    @State private var dtmfHistory = ""
    @State private var isSendingOtpDtmf = false

    private static let dtmfKeypadRows: [[(digit: String, sub: String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")]
    ]

    private var isRinging: Bool {
        !call.isOutgoing && call.connectedAt == nil
    }

    private var recentFreshOtp: String? {
        let cutoffMs = Int64(Date().timeIntervalSince1970 * 1000) - 10 * 60 * 1000
        // The message store is chronological. Resizing the controls only needs
        // the recent window, even when the inbox contains thousands of messages.
        for message in state.allMessages.reversed() {
            guard message.timestampMs >= cutoffMs else { break }
            if message.direction == "inbound", let otp = message.extractedOtp, !otp.isEmpty {
                return otp
            }
        }
        return nil
    }

    var body: some View {
        GeometryReader { proxy in
            #if compiler(>=6.4) && !AIRCALL_SDK_27_0
            if #available(iOS 27.1, *), horizontalSizeClass == .regular, verticalSizeClass == .regular {
                // The system keeps controls below or beside the fold, even if its
                // reserved region moves. A compact split can hide its secondary.
                ArrangementView {
                    callerPane
                } secondary: {
                    controlsPane
                }
                .arrangementViewStyle(.split)
            } else {
                compactCall(in: proxy.size)
            }
            #else
            compactCall(in: proxy.size)
            #endif
        }
        .background { nativeInCallBackdrop.ignoresSafeArea() }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .sheet(isPresented: $showQuality) {
            CallQualityView(state: state, callID: call.callID, live: true)
        }
    }

    @ViewBuilder
    private func compactCall(in size: CGSize) -> some View {
        if size.width > size.height && size.width >= 480 {
            HStack(spacing: 0) {
                callerPane
                controlsPane
            }
        } else {
            let maxControlsHeight: CGFloat = isRinging ? 278 : (showKeypad ? 492 : 390)
            let identityHeight: CGFloat = showKeypad ? 150 : 186
            VStack(spacing: 0) {
                callerPane
                controlsPane
                    .frame(height: min(maxControlsHeight, max(size.height * 0.52, size.height - identityHeight)))
            }
        }
    }

    private var callerPane: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 8) {
                    topBar
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                    Spacer(minLength: 0)
                    callerIdentityHeader(availableHeight: proxy.size.height)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var controlsPane: some View {
        GeometryReader { proxy in
            let metrics = InCallGridMetrics(
                size: proxy.size, keypad: showKeypad, ringing: isRinging, captionHeight: captionHeight
            )
            VStack(spacing: metrics.gap) {
                // Keep answer, end and hide-keypad reachable at any text size.
                ScrollView {
                    Group {
                        if isRinging {
                            ringingShortcuts
                        } else if showKeypad {
                            dtmfKeypad(metrics)
                        } else {
                            callControls(metrics)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: max(0, proxy.size.height - metrics.footerSpace))
                }
                .scrollBounceBehavior(.basedOnSize)
                if isRinging {
                    answerControls(metrics)
                } else {
                    keypadFooter(metrics)
                }
            }
            .padding(.vertical, metrics.gap)
            .callGlassGroup()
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

    private var topBar: some View {
        let sim = CallLineDisplay(subID: call.subID, label: call.simLabel, slotIndex: call.slotIndex, sims: state.sims)
        return HStack(spacing: 6) {
            Button(action: onMinimize) {
                Image(systemName: "chevron.down")
                    .frame(width: 44, height: 44)
                    .callGlassCircle()
            }
            .accessibilityLabel("收起通话页面")

            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if let slot = sim.slotNumber { SIMSlotBadge(slot: slot) }
                Text(sim.carrierName)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if sim.isVoLTE {
                    Text("HD")
                        .font(.caption2.bold())
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .accessibilityElement(children: .combine)
            .foregroundStyle(.white.opacity(0.9))
            Spacer(minLength: 0)

            Button { showQuality = true } label: {
                Image(systemName: "chart.xyaxis.line")
                    .frame(width: 44, height: 44)
                    .callGlassCircle()
            }
            .accessibilityLabel("实时通话质量")
        }
        .font(.body.weight(.semibold))
        .buttonStyle(.plain)
        .callGlassGroup()
    }

    private func callerIdentityHeader(availableHeight: CGFloat) -> some View {
        let identity = call.identity(in: state)
        let typing = showKeypad && !dtmfHistory.isEmpty
        return VStack(spacing: 7) {
            if availableHeight >= 320 && !showKeypad {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(height: min(108, availableHeight * 0.24))
                    .accessibilityHidden(true)
            }
            callStatusSubtitle
                .font(.headline.monospacedDigit())
                .foregroundStyle(.white.opacity(0.78))
            Text(typing ? String(dtmfHistory.suffix(15)) : identity.title)
                .font(showKeypad ? .title : .largeTitle.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(showKeypad || identity.name == nil ? 1 : 2)
                .minimumScaleFactor(0.62)
            if identity.name != nil && !showKeypad && !identity.number.isEmpty {
                Text(identity.number)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            if !typing, let region = identity.region {
                Text(region)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .accessibilityLabel("号码归属地 \(region)")
            }
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var callStatusSubtitle: some View {
        if call.isOnHold {
            Text("保留")
        } else if let connectedAt = call.connectedAt {
            TimelineView(.periodic(from: connectedAt, by: 1)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(connectedAt)))
                Text(RootTabView.formatElapsedDuration(elapsed))
            }
        } else if !call.isOutgoing {
            Text("AirCall 语音来电")
        } else if call.state == .alerting {
            Text("对方振铃中…")
        } else {
            Text("正在呼叫…")
        }
    }

    private func setKeypadVisible(_ visible: Bool) {
        DialerFeedbackEngine.shared.playSelectionTick()
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
            showKeypad = visible
        }
    }

    private func callControls(_ metrics: InCallGridMetrics) -> some View {
        let isConnected = call.connectedAt != nil
        let freshOtp = recentFreshOtp
        return VStack(spacing: metrics.gap) {
            HStack(spacing: 0) {
                InCallGridButton(icon: "mic.slash.fill", title: "静音", metrics: metrics, isActive: call.isMuted) {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    state.callUIManager.setMutedLocally(!call.isMuted)
                }
                InCallGridButton(icon: "circle.grid.3x3.fill", title: "拨号键盘", metrics: metrics) {
                    setKeypadVisible(true)
                }
                InCallGridButton(icon: "speaker.wave.3.fill", title: "免提", metrics: metrics, isActive: call.isSpeakerOn) {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    state.callUIManager.setSpeakerLocally(!call.isSpeakerOn)
                }
            }
            HStack(spacing: 0) {
                InCallGridButton(
                    icon: "pause.fill", title: "保留", metrics: metrics,
                    isActive: call.isOnHold, isEnabled: isConnected
                ) {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    state.callUIManager.setOnHoldLocally(!call.isOnHold)
                }
                InCallGridButton(icon: "message.fill", title: "信息", metrics: metrics, action: onOpenCallerSms)
                InCallGridButton(
                    icon: "key.fill", title: freshOtp.map { "验证码 \($0)" } ?? "验证码",
                    metrics: metrics, isActive: isSendingOtpDtmf,
                    isEnabled: isConnected && !call.isOnHold && freshOtp != nil && !isSendingOtpDtmf,
                    hasNotificationDot: isConnected && freshOtp != nil
                ) {
                    guard let otp = freshOtp else { return }
                    transmitOtpDigitsSequentially(otp)
                }
            }
        }
    }

    private func dtmfKeypad(_ metrics: InCallGridMetrics) -> some View {
        let size = metrics.diameter
        return VStack(spacing: metrics.gap) {
            ForEach(Self.dtmfKeypadRows.indices, id: \.self) { rowIdx in
                HStack(spacing: 0) {
                    ForEach(Self.dtmfKeypadRows[rowIdx], id: \.digit) { item in
                        Button {
                            DialerFeedbackEngine.shared.playKeypadPress(item.digit, playTone: true)
                            dtmfHistory.append(item.digit)
                            state.sendDTMF(item.digit)
                        } label: {
                            VStack(spacing: 0) {
                                if item.digit == "*" {
                                    Image(systemName: "asterisk")
                                        .font(.system(size: size * 0.32))
                                } else {
                                    Text(item.digit)
                                        .font(.system(size: size * 0.44))
                                    if item.digit != "#" {
                                        Text(item.sub.isEmpty ? " " : item.sub)
                                            .font(.system(size: max(8, size * 0.13), weight: .bold))
                                            .tracking(1)
                                            .foregroundStyle(.white.opacity(0.75))
                                    }
                                }
                            }
                            .frame(width: size, height: size)
                            .callGlassCircle()
                        }
                        .accessibilityLabel(item.digit)
                        .buttonStyle(.plain)
                        .frame(width: metrics.columnWidth)
                    }
                }
            }
        }
    }

    private func keypadFooter(_ metrics: InCallGridMetrics) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: metrics.columnWidth, height: 1)
            hangupCircleButton(size: metrics.diameter)
                .frame(width: metrics.columnWidth)
            Group {
                if showKeypad {
                    Button { setKeypadVisible(false) } label: {
                        Text("隐藏")
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("隐藏拨号键盘")
                } else {
                    Color.clear
                }
            }
            .frame(width: metrics.columnWidth, height: metrics.diameter)
        }
    }

    private var ringingShortcuts: some View {
        HStack(spacing: 48) {
            Button(action: onOpenCallerSms) {
                Label("信息", systemImage: "message.fill")
                    .frame(minWidth: 64, minHeight: 44)
            }
            Button(action: onMinimize) {
                Label("收起", systemImage: "iphone")
                    .frame(minWidth: 64, minHeight: 44)
            }
        }
        .font(.subheadline)
        .buttonStyle(.plain)
    }

    private func answerControls(_ metrics: InCallGridMetrics) -> some View {
        HStack(spacing: metrics.columnWidth * 0.6) {
            VStack(spacing: 6) {
                hangupCircleButton(size: metrics.diameter)
                Text("拒绝").accessibilityHidden(true)
            }
            VStack(spacing: 6) {
                Button {
                    DialerFeedbackEngine.shared.playCallAction()
                    state.callUIManager.answerActiveCallLocally()
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: metrics.diameter * 0.4, weight: .medium))
                        .frame(width: metrics.diameter, height: metrics.diameter)
                        .contentShape(Circle())
                }
                .buttonStyle(InCallActionCircleStyle(fillColor: .green))
                .accessibilityLabel("接听")
                Text("接听").accessibilityHidden(true)
            }
        }
        .font(.footnote)
    }

    private func hangupCircleButton(size: CGFloat) -> some View {
        Button {
            DialerFeedbackEngine.shared.playCallAction()
            state.callUIManager.hangupActiveCallLocally()
        } label: {
            Image(systemName: "phone.down.fill")
                .font(.system(size: size * 0.4, weight: .medium))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(InCallActionCircleStyle(fillColor: .red))
        .accessibilityLabel(isRinging ? "拒绝" : "挂断")
    }

    private func transmitOtpDigitsSequentially(_ otp: String) {
        guard !isSendingOtpDtmf else { return }
        isSendingOtpDtmf = true
        Task { @MainActor in
            for ch in otp {
                // The user can minimize the controls or change calls between digits.
                guard let active = state.activeCall, active.uuid == call.uuid,
                      active.callID == call.callID, active.connectedAt != nil, !active.isOnHold else { break }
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

// MARK: - In-call controls

private extension View {
    @ViewBuilder
    func callGlassGroup() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 0) { self }
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func callGlassCircle(active: Bool = false) -> some View {
        if active {
            background(.white, in: Circle())
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26, *) {
                glassEffect(.regular.interactive(), in: Circle())
            } else {
                background(.white.opacity(0.15), in: Circle())
            }
            #else
            background(.white.opacity(0.15), in: Circle())
            #endif
        }
    }
}

private struct InCallGridButton: View {
    let icon: String
    let title: String
    let metrics: InCallGridMetrics
    var isActive = false
    var isEnabled = true
    var hasNotificationDot = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: metrics.diameter * 0.36))
                    .foregroundStyle(isActive ? .black : .white)
                    .frame(width: metrics.diameter, height: metrics.diameter)
                    .callGlassCircle(active: isActive)
                    .overlay(alignment: .topTrailing) {
                        if hasNotificationDot {
                            Circle()
                                .fill(.green)
                                .frame(width: 11, height: 11)
                                .overlay(Circle().stroke(.black.opacity(0.45), lineWidth: 1.5))
                                .offset(x: -4, y: 4)
                        }
                    }
                Text(title)
                    .font(.footnote)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 2)
            }
            .frame(width: metrics.columnWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct InCallActionCircleStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let fillColor: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(fillColor, in: Circle())
            .opacity(configuration.isPressed ? 0.78 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: configuration.isPressed)
    }
}
