import SwiftUI
import UIKit

public struct SmsChatDetailView: View {
    let state: BridgeAppState
    let target: SMSDestination
    @State private var contactRequest: ContactRequest?
    @State private var draft: SMSDraft
    @FocusState private var focused: Bool
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    public init(state: BridgeAppState, peerNumber: String, initialSubID: Int32) {
        self.init(state: state, target: SMSDestination(peer: peerNumber, subID: initialSubID))
    }

    init(state: BridgeAppState, target: SMSDestination) {
        self.state = state
        self.target = target
        var initial = state.smsDrafts[target.peer] ?? SMSDraft()
        if let composition = target.composition { initial.recipient = composition.recipient }
        initial.subID = state.simPreferences.smsID(
            draft: initial.subID, requested: target.subID, recent: state.messages(for: target.peer).last?.subId
        )
        _draft = State(initialValue: initial)
    }

    private var line: SMSLine? { SMSRouting.lines(state.sims).first { $0.id == draft.subID } }
    private var recipient: String { draft.recipient ?? target.peer }

    public var body: some View {
        conversation
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                contactTitle
                ToolbarItem(placement: .topBarTrailing) {
                    Button("拨打电话", systemImage: "phone.fill") {
                        if let line { state.placeCall(to: recipient, subID: line.id) }
                    }
                    .disabled(line == nil || state.activeCall != nil || state.isDemoMode || SMSRouting.recipient(recipient) == nil)
                    .accessibilityLabel(line.map { "用 SIM 卡 \($0.slot) 拨打电话" } ?? "拨打电话")
                }
            }
            .modifier(ContactActionPresenter(state: state, request: $contactRequest,
                                             perform: state.performContactAction))
            .task(id: target.composition) {
                if target.composition != nil { focused = true }
            }
            .onChange(of: draft) {
                if !draft.text.isEmpty || state.smsDrafts[target.peer] != nil {
                    state.smsDrafts[target.peer] = draft.text.isEmpty ? nil : draft
                }
            }
    }

    @ViewBuilder private var conversation: some View {
        let timeline = SMSMessageTimeline(state: state, target: target, focused: $focused)
        let composer = SMSComposer(state: state, recipient: recipient, draft: $draft, focused: $focused) { _, _ in
            state.smsDrafts[target.peer] = nil
        }
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            timeline
                .scrollEdgeEffectStyle(.hard, for: .top)
                .safeAreaBar(edge: .bottom, spacing: 0) { composer }
        } else {
            VStack(spacing: 0) { timeline; composer }
        }
        #else
        VStack(spacing: 0) { timeline; composer }
        #endif
    }

    @ToolbarContentBuilder private var contactTitle: some ToolbarContent {
        let title = ToolbarItem(placement: .topBarLeading) {
            let peer = PhonePeerDisplay(target.peer, name: state.displayName(for: target.peer))
            let compact = verticalSizeClass == .compact
            let layout = peer.name != nil || compact
                ? AnyLayout(HStackLayout(spacing: 10))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            let label = layout {
                if let name = peer.name {
                    ContactAvatar(name: name, size: compact ? 30 : 36)
                }
                Text(peer.title)
                    .font(.headline)
                    .truncationMode(peer.name == nil ? .middle : .tail)
                if let region = peer.region {
                    SMSPeerMetadata(primary: nil, region: region)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .dynamicTypeSize(...(peer.region == nil ? DynamicTypeSize.xxxLarge : .xLarge))
                .foregroundStyle(.primary)
                // An unbounded name can push both toolbar actions into the overflow menu.
                .frame(minWidth: 44, maxWidth: compact ? 300 : 192,
                       minHeight: 44, alignment: .leading)
                // A toolbar Button otherwise shrinks to the avatar's tap target.
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
            Group {
                if peer.name != nil {
                    Button { contactRequest = .view(recipient) } label: { label }
                        .contextMenu {
                            ContactMenuActions(number: recipient, known: true, request: $contactRequest)
                        }
                        .accessibilityHint("轻点查看和编辑联系人，长按可复制号码")
                } else {
                    Menu {
                        ContactMenuActions(number: target.peer, known: false, request: $contactRequest)
                    } label: { label }
                    .menuIndicator(.hidden)
                    .accessibilityHint(SMSRouting.recipient(target.peer) == nil
                                       ? "轻点可复制号码" : "轻点可添加联系人或复制号码")
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sms.contact")
        }
        #if compiler(>=6.4) && !AIRCALL_SDK_27_0
        if #available(iOS 27.1, *) {
            title.sharedBackgroundVisibility(.hidden).axisBehavior(.horizontalOnly)
        } else if #available(iOS 26.0, *) {
            title.sharedBackgroundVisibility(.hidden)
        } else {
            title
        }
        #elseif compiler(>=6.2)
        if #available(iOS 26.0, *) {
            title.sharedBackgroundVisibility(.hidden)
        } else {
            title
        }
        #else
        title
        #endif
    }
}

private struct SMSMessageTimeline: View {
    let state: BridgeAppState
    let target: SMSDestination
    @FocusState.Binding var focused: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var atEnd: Bool?
    @State private var followKeyboard = false
    @State private var positioned = false
    @State private var highlightedID: String?
    @State private var deleting: StoredSMSItem?
    @State private var retryError = false
    private var nearBottom: Bool { atEnd == true }

    init(state: BridgeAppState, target: SMSDestination, focused: FocusState<Bool>.Binding) {
        self.state = state
        self.target = target
        self._focused = focused
        self._highlightedID = State(initialValue: target.messageID)
    }

    var body: some View {
        let messages = state.messages(for: target.peer)
        let unread = messages.last { !$0.isRead && $0.direction == "inbound" }
        let canRead = scenePhase == .active && state.selectedTab == .sms && nearBottom && highlightedID == nil
        ScrollViewReader { proxy in
            SMSHistoryScroll(atEnd: $atEnd, searching: highlightedID != nil) {
                LazyVStack(spacing: 0) {
                    // Stable IDs without copying the entire history on each viewport change.
                    ForEach(messages.indices.lazy.map { (index: $0, element: messages[$0]) }, id: \.element.id) { index, message in
                        let previous = index == 0 ? nil : messages[index - 1]
                        let next = index + 1 < messages.count ? messages[index + 1] : nil
                        SMSBubble(message: message, previous: previous, next: next,
                                  highlighted: message.id == highlightedID,
                                  retry: { retryError = !state.retryFailedOutboundSMS(message) },
                                  delete: { deleting = message })
                            .id(message.id)
                    }
                    Color.clear.frame(height: 16).id("sms.end")
                }
                .padding(.horizontal, 17)
            }
            .scrollDismissesKeyboard(.interactively)
            .overlay {
                if messages.isEmpty {
                    ContentUnavailableView("还没有短信", systemImage: "message",
                                           description: Text("输入内容，开始会话。"))
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if atEnd == false, !messages.isEmpty {
                    Button {
                        scrollToEnd(proxy)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down")
                            if unread != nil { Text("新短信") }
                        }
                        .font(.subheadline.bold())
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.1), radius: 4, y: 1)
                    }
                    .accessibilityLabel("跳到最新短信")
                    .padding(12)
                }
            }
            .task(id: atEnd != nil) {
                // The search keyboard and navigation transition both change the first layout.
                guard atEnd != nil, !positioned else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                guard let id = highlightedID else {
                    positioned = true
                    proxy.scrollTo("sms.end", anchor: .bottom)
                    return
                }
                proxy.scrollTo(id, anchor: .center)
                try? await Task.sleep(for: .seconds(2.5))
                if !Task.isCancelled {
                    positioned = true
                    highlightedID = nil
                }
            }
            .onChange(of: messages.last?.id) { previous, _ in
                // Deleting the last message must not jump away from the reading position.
                guard previous == nil || messages.contains(where: { $0.id == previous }) else { return }
                if nearBottom || messages.last?.direction == "outbound" { scrollToEnd(proxy) }
            }
            .onChange(of: canRead ? unread?.id : nil, initial: true) { _, id in
                if id != nil { state.markThreadRead(target.peer) }
            }
            .onChange(of: focused) { _, editing in
                followKeyboard = editing && nearBottom && highlightedID == nil
                if followKeyboard { scrollToEnd(proxy) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                // A short conversation can become scrollable only after the keyboard settles.
                guard followKeyboard, focused else { return }
                followKeyboard = false
                scrollToEnd(proxy)
            }
        }
        .confirmationDialog("从本机删除这条短信？",
                            isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { message in
            Button("删除短信", role: .destructive) { state.deleteSingleMessage(msgId: message.id) }
            Button("取消", role: .cancel) {}
        }
        .alert("无法重新发送", isPresented: $retryError) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查原 SIM 卡是否可用。需要换卡时，可复制短信内容后选择其他卡发送。")
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            proxy.scrollTo("sms.end", anchor: .bottom)
        }
    }
}

private struct SMSHistoryScroll<Content: View>: View {
    @Binding var atEnd: Bool?
    let searching: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 18.0, *) {
            ScrollView { content() }
                .defaultScrollAnchor(searching ? .top : .bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
                .defaultScrollAnchor(atEnd == true && !searching ? .bottom : nil, for: .sizeChanges)
                // The viewport excludes the keyboard and composer. Only publish
                // threshold crossings, not a new UI state for every scroll frame.
                .onScrollGeometryChange(for: Bool?.self) { geometry in
                    guard geometry.visibleRect.height > 0 else { return nil }
                    return geometry.visibleRect.maxY + 64 >= geometry.contentSize.height
                } action: { _, value in
                    if let value { atEnd = value }
                }
        } else {
            ScrollView {
                content()
                    .onGeometryChange(for: Bool.self) { geometry in
                        guard let viewport = geometry.bounds(of: .scrollView) else { return false }
                        return geometry.size.height <= viewport.maxY + 64
                    } action: { atEnd = $0 }
            }
            .defaultScrollAnchor(searching ? .top : .bottom)
        }
    }
}

private struct SMSBubble: View {
    let message: StoredSMSItem
    let previous: StoredSMSItem?
    let next: StoredSMSItem?
    let highlighted: Bool
    let retry: () -> Void
    let delete: () -> Void
    @State private var expanded = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var outgoing: Bool { message.direction == "outbound" }
    private var failed: Bool { outgoing && message.deliveryStatus == .failed }
    private var pending: Bool { outgoing && message.deliveryStatus == .queued }
    private var timestamp: String { BridgeTimestampFormatter.formatListTimestamp(ms: message.timestampMs) }
    private var showHeader: Bool { !sameGroup(as: previous) }
    private var endsRun: Bool { next?.direction != message.direction || !sameGroup(as: next) }
    private var status: String {
        switch message.deliveryStatus {
        case .queued: "等待发送"
        case .sentToCarrier: "已发送"
        case .delivered: "已送达"
        case .failed: "发送失败"
        case .unspecified: ""
        }
    }

    private func sameGroup(as other: StoredSMSItem?) -> Bool {
        guard let other, other.subId == message.subId, other.slotIndex == message.slotIndex,
              abs(Double(message.timestampMs) - Double(other.timestampMs)) < 300_000 else { return false }
        let day = Date(timeIntervalSince1970: Double(message.timestampMs) / 1000)
        return Calendar.current.isDate(day, inSameDayAs: Date(timeIntervalSince1970: Double(other.timestampMs) / 1000))
    }

    var body: some View {
        VStack(spacing: 0) {
            if showHeader {
                HStack(spacing: 6) {
                    if message.slotIndex >= 0 { SIMSlotBadge(slot: Int(message.slotIndex) + 1) }
                    Text(timestamp)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, previous == nil ? 10 : 24)
                .padding(.bottom, 12)
            }
            VStack(alignment: outgoing ? .trailing : .leading, spacing: 6) {
                bubble
                if expanded {
                    Text("\(message.simLabel) · \(timestamp)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if failed {
                    Button(action: retry) {
                        Label("发送失败，轻点重发", systemImage: "exclamationmark.circle.fill")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.red)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("使用原 SIM 卡重新发送")
                } else if outgoing, pending || next == nil || expanded, !status.isEmpty {
                    Text(status).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.trailing, 4)
                }
                if let otp = message.extractedOtp { CopyOTPButton(code: otp) }
            }
            .frame(maxWidth: 540, alignment: outgoing ? .trailing : .leading)
            .padding(outgoing ? .leading : .trailing, typeSize.isAccessibilitySize ? 22 : 66)
            .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
            .padding(.top, showHeader ? 0 : (previous?.direction == message.direction ? 6 : 16))
        }
    }

    private var bubble: some View {
        let shape = SMSBubbleShape(outgoing: outgoing, tail: endsRun)
        return Text(message.body)
            .font(.body)
            .foregroundStyle(outgoing ? Color.white : Color.primary)
            .multilineTextAlignment(.leading)
            .lineSpacing(3)
            .padding(.horizontal, 17)
            .padding(.vertical, 11)
            .frame(minWidth: 44, minHeight: 44)
            .background(outgoing ? Color(red: 0.02, green: 0.53, blue: 0.23) : Color(.systemGray5), in: shape)
            .overlay {
                if highlighted { shape.stroke(.orange, lineWidth: 2.5) }
            }
            .contentShape(.contextMenuPreview, shape)
            .onTapGesture { expanded.toggle() }
            .accessibilityLabel("\(outgoing ? "发出" : "收到")，\(message.simLabel)，\(timestamp)，\(message.body)\(outgoing ? "，" + status : "")")
            .accessibilityHint("轻点查看或隐藏详情")
            .contextMenu {
                if let otp = message.extractedOtp {
                    Button("复制验证码 \(otp)", systemImage: "key") { UIPasteboard.general.string = otp }
                }
                Button("复制短信", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.body }
                if failed { Button("用原卡重发", systemImage: "arrow.clockwise", action: retry) }
                Button("删除", systemImage: "trash", role: .destructive, action: delete)
            }
    }
}

/// Draw the tail only on the final bubble in a run of messages from one side.
private struct SMSBubbleShape: Shape {
    let outgoing: Bool
    let tail: Bool

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let r = min(22, min(w, h) / 2)
        guard tail else { return Path(roundedRect: rect, cornerRadius: r) }
        var path = Path()
        path.move(to: CGPoint(x: 0, y: r))
        path.addArc(tangent1End: .zero, tangent2End: CGPoint(x: w, y: 0), radius: r)
        path.addArc(tangent1End: CGPoint(x: w, y: 0), tangent2End: CGPoint(x: w, y: h), radius: r)
        path.addArc(tangent1End: CGPoint(x: w, y: h), tangent2End: CGPoint(x: 0, y: h), radius: r)
        path.addLine(to: CGPoint(x: r, y: h))
        path.addQuadCurve(to: CGPoint(x: 8, y: h - 3), control: CGPoint(x: 12, y: h))
        path.addQuadCurve(to: CGPoint(x: -5, y: h), control: CGPoint(x: 3, y: h + 0.5))
        path.addQuadCurve(to: CGPoint(x: 0, y: h - 14), control: CGPoint(x: 0, y: h - 4))
        path.closeSubpath()
        let x = outgoing ? rect.maxX : rect.minX
        return path.applying(CGAffineTransform(translationX: x, y: rect.minY).scaledBy(x: outgoing ? -1 : 1, y: 1))
    }
}
