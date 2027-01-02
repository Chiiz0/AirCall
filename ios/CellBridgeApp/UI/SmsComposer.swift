import SwiftUI

struct SMSComposer: View {
    let state: BridgeAppState
    let recipient: String
    @Binding var draft: SMSDraft
    @FocusState.Binding var focused: Bool
    let onSent: (String, Int32) -> Void
    @State private var sendFailed = false
    @State private var choosingLine = false
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var pickerWidth: CGFloat = 276

    private var lines: [SMSLine] { SMSRouting.lines(state.sims) }
    private var selected: SMSLine? { lines.first { $0.id == draft.subID } }
    private var number: String? { SMSRouting.recipient(recipient) }
    private var hasText: Bool { !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var notice: String? {
        if lines.isEmpty { return "等待网关同步 SIM 卡" }
        if selected == nil { return "原 SIM 卡不可用，请重新选卡" }
        if !recipient.isEmpty, number == nil { return "请输入有效的收件人号码" }
        if state.isDemoMode { return "演示模式，短信不会实际发出" }
        if !state.serverConnected { return "连接已断开，短信将在重连后发送" }
        if !state.androidOnline { return "安卓网关离线" }
        return nil
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 4) { editor }
        } else {
            editor.background(.bar)
        }
        #else
        editor.background(.bar)
        #endif
    }

    private var editor: some View {
        VStack(spacing: height == .compact ? 2 : 5) {
            if let notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(.regularMaterial, in: Capsule())
            }
            HStack(alignment: .bottom, spacing: 8) {
                lineMenu
                HStack(alignment: .bottom, spacing: 2) {
                    TextField("短信", text: $draft.text, axis: .vertical)
                        .focused($focused)
                        .lineLimit(1...(height == .compact || typeSize.isAccessibilitySize ? 2 : 5))
                        .padding(.leading, 14)
                        .padding(.vertical, 11)
                        .frame(minHeight: 44)
                        .accessibilityLabel("短信内容")
                        .accessibilityIdentifier("sms.body")
                    Button {
                        guard let number, let selected else { return }
                        guard state.sendSMS(to: number, body: draft.text, subID: selected.id) else {
                            sendFailed = true
                            return
                        }
                        draft.text = ""
                        onSent(number, selected.id)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, hasText && number != nil && selected != nil ? Color.green : Color(.systemGray3))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasText || number == nil || selected == nil)
                    .accessibilityLabel("发送短信")
                    .accessibilityHint(selected.map { "使用 SIM 卡 \($0.slot)，\($0.pickerName)" } ?? "")
                    .accessibilityIdentifier("sms.send")
                }
                .modifier(SMSInputBackground())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, height == .compact ? 2 : 6)
        .onChange(of: lines, initial: true) {
            if lines.isEmpty { choosingLine = false }
            if draft.subID == nil, !lines.isEmpty {
                draft.subID = state.simPreferences.smsID() ?? state.selectedDialSubID
            }
        }
        .alert("短信未能加入发送队列", isPresented: $sendFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("已保留短信内容，请检查 SIM 卡和本机存储空间后重试。")
        }
    }

    private var lineMenu: some View {
        Button {
            choosingLine = true
        } label: {
            HStack(spacing: 5) {
                if let selected {
                    SIMSlotBadge(slot: selected.slot, selected: true)
                } else {
                    Image(systemName: "simcard").font(.body)
                }
                Image(systemName: "chevron.down").font(.caption2.bold())
            }
            .foregroundStyle(.white)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 44)
            .modifier(SMSInputBackground(tint: selected == nil ? .secondary : .accentColor))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(lines.isEmpty)
        .accessibilityLabel("选择发送卡")
        .accessibilityValue(selected.map { "SIM 卡 \($0.slot)，\($0.pickerName)" } ?? "未选择")
        .accessibilityIdentifier("sms.line")
        .sensoryFeedback(.selection, trigger: draft.subID)
        .popover(isPresented: $choosingLine, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                ForEach(lines) { line in
                    if line.id != lines.first?.id { Divider().padding(.leading, 54) }
                    lineOption(line)
                }
            }
            .frame(idealWidth: min(max(pickerWidth, 276), 328), maxWidth: 328)
            .padding(.vertical, 6)
            .presentationCompactAdaptation(.popover)
        }
    }

    private func lineOption(_ line: SMSLine) -> some View {
        let active = line.id == draft.subID
        return Button {
            draft.subID = line.id
            state.rememberLine(.sms, subID: line.id, slot: line.slot)
            choosingLine = false
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "\(line.slot).square.fill")
                    .font(.title2)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(line.pickerName)
                        .font(.body.weight(.medium))
                    Text(line.phoneNumber ?? "号码未知")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .truncationMode(.middle)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "checkmark")
                    .font(.body.bold())
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)
                    .opacity(active ? 1 : 0)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("SIM 卡 \(line.slot)，\(line.pickerName)")
        .accessibilityValue(line.phoneNumber ?? "号码未知")
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("sms.line.\(line.slot)")
    }
}

private struct SMSInputBackground: ViewModifier {
    var tint: Color?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(tint).interactive(tint != nil), in: shape)
        } else {
            fallback(content, shape: shape)
        }
        #else
        fallback(content, shape: shape)
        #endif
    }

    private func fallback(_ content: Content, shape: RoundedRectangle) -> some View {
        content
            .background(tint ?? Color(.systemBackground), in: shape)
            .overlay {
                if tint == nil {
                    shape.strokeBorder(Color(.separator), lineWidth: 0.8)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct NewSmsComposeSheet: View {
    let state: BridgeAppState
    let onSent: (String, Int32) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var height
    @State private var didRequestFocus = false
    @State private var recipient = ""
    @State private var draft = SMSDraft()
    @State private var showContacts = false
    @State private var confirmDiscard = false
    @FocusState private var editingRecipient: Bool
    @FocusState private var editingBody: Bool

    private var suggestions: [SMSThreadSummary] {
        let query = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = PhoneNumberNormalizer.normalize(query)
        return Array(state.threads.lazy.filter { thread in
            (query.isEmpty || thread.peerNumber.contains(number) || thread.peerDisplayName?.localizedStandardContains(query) == true)
                && SMSRouting.recipient(thread.peerNumber) != nil
        }.prefix(8))
    }

    var body: some View {
        #if compiler(>=6.4) && !AIRCALL_SDK_27_0
        if #available(iOS 27.1, *) {
            composeForm.presentationPlacement(.trailing)
        } else {
            composeForm
        }
        #else
        composeForm
        #endif
    }

    @ViewBuilder private func recipientDetails(suggestions: [SMSThreadSummary]) -> some View {
        if let number = SMSRouting.recipient(recipient) {
            let peer = PhoneNumberNormalizer.normalize(number)
            // An exact match already shows this information in the selectable row.
            if !suggestions.contains(where: { $0.peerNumber == peer }) {
                let name = state.displayName(for: number)
                let region = PhoneRegion.label(for: number)
                if name != nil || region != nil {
                    SMSPeerMetadata(primary: name, region: region)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.bottom, height == .compact ? 4 : 8)
                }
            }
        }
    }

    private var composeForm: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if !typeSize.isAccessibilitySize {
                        Text("收件人").foregroundStyle(.secondary)
                    }
                    TextField(typeSize.isAccessibilitySize ? "收件人号码" : "号码", text: $recipient)
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                        .focused($editingRecipient)
                        .accessibilityLabel("收件人号码")
                        .accessibilityIdentifier("sms.recipient")
                    if !recipient.isEmpty {
                        Button("清除", systemImage: "xmark.circle.fill") {
                            recipient = ""
                            editingRecipient = true
                        }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                    }
                    Button { showContacts = true } label: {
                        Image(systemName: "plus.circle").font(.title2)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("从通讯录选择收件人")
                }
                .padding(.leading, 18)
                .padding(.trailing, 6)
                .padding(.vertical, height == .compact ? 0 : 4)
                let suggestions = editingRecipient ? self.suggestions : []
                recipientDetails(suggestions: suggestions)
                Divider()
                if !suggestions.isEmpty {
                    List {
                        Section(recipient.isEmpty ? "最近会话" : "匹配的会话") {
                            ForEach(suggestions) { thread in
                                Button { choose(thread.peerNumber) } label: {
                                    HStack(spacing: 12) {
                                        ContactAvatar(name: thread.peerDisplayName, size: 38)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(thread.peerDisplayName ?? thread.peerNumber)
                                                .font(.headline)
                                            SMSPeerMetadata(primary: thread.peerDisplayName == nil ? nil : thread.peerNumber,
                                                            region: PhoneRegion.label(for: thread.peerNumber))
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollDismissesKeyboard(.interactively)
                } else {
                    Color.clear.contentShape(Rectangle()).onTapGesture { editingBody = true }
                }
                SMSComposer(state: state, recipient: recipient, draft: $draft, focused: $editingBody) { number, subID in
                    onSent(number, subID)
                    dismiss()
                }
            }
            .navigationTitle("新建短信")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if draft.text.isEmpty { dismiss() } else { confirmDiscard = true }
                    }
                }
                if editingRecipient || editingBody {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("收起键盘", systemImage: "keyboard.chevron.compact.down") {
                            editingRecipient = false
                            editingBody = false
                        }
                    }
                }
            }
            .confirmationDialog("放弃这条短信？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("放弃短信", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            }
            .interactiveDismissDisabled(!draft.text.isEmpty)
            .task {
                guard !didRequestFocus else { return }
                didRequestFocus = true
                editingRecipient = true
            }
            .sheet(isPresented: $showContacts) {
                SystemContactPhonePicker { choose($0) }
            }
        }
    }

    private func choose(_ raw: String) {
        recipient = SMSRouting.recipient(raw) ?? raw
        editingBody = true
    }
}
