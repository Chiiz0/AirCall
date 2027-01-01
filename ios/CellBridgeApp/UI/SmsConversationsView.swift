import SwiftUI
import UIKit

public struct SmsConversationsView: View {
    @Bindable var state: BridgeAppState
    @State private var navPath: [String] = []
    @State private var showComposeSheet = false
    @State private var copiedOtpBanner: String?

    public var body: some View {
        NavigationStack(path: $navPath) {
            Group {
                if state.threads.isEmpty {
                    ContentUnavailableView(
                        "暂无短信会话",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("安卓网关收到的双卡短信与验证码会通过 AES-256-GCM 端到端加密实时推送至此。")
                    )
                } else if state.filteredThreads.isEmpty {
                    ContentUnavailableView.search(text: state.smsSearchQuery)
                } else {
                    List(state.filteredThreads) { thread in
                        NavigationLink(value: thread.peerNumber) {
                            HStack(alignment: .top, spacing: 12) {
                                Circle()
                                    .fill(thread.unreadCount > 0 ? Color.blue : Color.clear)
                                    .frame(width: 9, height: 9)
                                    .padding(.top, 6)

                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(thread.peerDisplayName ?? thread.peerNumber)
                                            .font(.headline)
                                        if thread.peerDisplayName != nil {
                                            Text(thread.peerNumber)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(thread.latestSimLabel)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.secondary.opacity(0.15), in: Capsule())
                                        Spacer()
                                        Text(BridgeTimestampFormatter.formatListTimestamp(ms: thread.latestTimestampMs))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }

                                    Text(thread.latestBody)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)

                                    if let otp = thread.latestOtp {
                                        Button {
                                            UIPasteboard.general.string = otp
                                            copiedOtpBanner = otp
                                        } label: {
                                            Label("复制验证码 \(otp)", systemImage: "doc.on.doc.fill")
                                                .font(.caption.weight(.semibold))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 4)
                                                .background(Color.blue.opacity(0.14), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                state.deleteThread(thread.peerNumber)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            if thread.unreadCount > 0 {
                                Button {
                                    state.markThreadRead(thread.peerNumber)
                                } label: {
                                    Label("已读", systemImage: "envelope.open")
                                }
                                .tint(.blue)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("短信会话")
            .navigationDestination(for: String.self) { peer in
                let sub = state.threads.first(where: { $0.peerNumber == peer })?.latestSubId ?? state.selectedDialSubID
                SmsChatDetailView(state: state, peerNumber: peer, initialSubID: sub)
            }
            .onChange(of: state.pendingNavigationSmsPeer) { _, targetPeer in
                guard let targetPeer, !targetPeer.isEmpty else { return }
                navPath = [targetPeer]
                state.pendingNavigationSmsPeer = nil
            }
            .searchable(text: $state.smsSearchQuery, prompt: "搜索号码、短信内容或验证码")
            .toolbar {
                if state.threads.contains(where: { $0.unreadCount > 0 }) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("全部已读") {
                            state.markAllThreadsRead()
                        }
                        .font(.subheadline)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showComposeSheet = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                }
            }
            .overlay(alignment: .top) {
                if let copied = copiedOtpBanner {
                    Text("已复制验证码：\(copied)")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 6)
                        .task {
                            try? await Task.sleep(for: .seconds(1.8))
                            copiedOtpBanner = nil
                        }
                }
            }
            .sheet(isPresented: $showComposeSheet) {
                NewSmsComposeSheet(state: state)
            }
            .onAppear {
                state.reloadMessagesFromSQLite()
                if let targetPeer = state.pendingNavigationSmsPeer, !targetPeer.isEmpty {
                    navPath = [targetPeer]
                    state.pendingNavigationSmsPeer = nil
                }
            }
        }
    }
}

public struct SmsChatDetailView: View {
    @Bindable var state: BridgeAppState
    let peerNumber: String

    @State private var draftText: String = ""
    @State private var replySubID: Int32

    public init(state: BridgeAppState, peerNumber: String, initialSubID: Int32) {
        self.state = state
        self.peerNumber = peerNumber
        self._replySubID = State(initialValue: initialSubID)
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(state.messages(for: peerNumber)) { msg in
                            messageBubble(msg)
                                .id(msg.id)
                        }
                    }
                    .padding(14)
                }
                .onAppear {
                    if let lastID = state.messages(for: peerNumber).last?.id {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
                .onChange(of: state.messages(for: peerNumber).count) { _, _ in
                    if let lastID = state.messages(for: peerNumber).last?.id {
                        withAnimation {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            VStack(spacing: 8) {
                HStack {
                    Text("发送卡槽:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("SIM", selection: $replySubID) {
                        if state.sims.isEmpty {
                            Text("SIM1").tag(Int32(1))
                            Text("SIM2").tag(Int32(2))
                        } else {
                            ForEach(state.sims) { sim in
                                Text(sim.displayLabel).tag(sim.sub_id)
                            }
                        }
                    }
                    .pickerStyle(.segmented)
                }

                HStack(spacing: 10) {
                    TextField("iMessage 风格双卡短信回复...", text: $draftText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)

                    Button {
                        let body = draftText
                        draftText = ""
                        state.sendSMS(to: peerNumber, body: body, subID: replySubID)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .gray : .blue)
                    }
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(.systemBackground))
        }
        .navigationTitle(state.displayName(for: peerNumber) ?? peerNumber)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    state.placeCall(to: peerNumber, subID: replySubID)
                } label: {
                    Image(systemName: "phone.fill")
                }
            }
        }
        .onAppear {
            state.markThreadRead(peerNumber)
        }
    }

    private func messageBubble(_ msg: StoredSMSItem) -> some View {
        let isOut = (msg.direction == "outbound")
        return HStack {
            if isOut { Spacer(minLength: 48) }
            VStack(alignment: isOut ? .trailing : .leading, spacing: 4) {
                Text(msg.body)
                    .font(.body)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(isOut ? Color.blue : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                    .foregroundStyle(isOut ? Color.white : Color.primary)
                    .contextMenu {
                        Button {
                            UIPasteboard.general.string = msg.body
                        } label: {
                            Label("复制短信全文", systemImage: "doc.on.doc")
                        }
                        if let otp = msg.extractedOtp {
                            Button {
                                UIPasteboard.general.string = otp
                            } label: {
                                Label("复制验证码 \(otp)", systemImage: "key.horizontal")
                            }
                        }
                        if isOut && msg.deliveryStatus == .failed {
                            Button {
                                state.retryFailedOutboundSMS(msg)
                            } label: {
                                Label("重新发送", systemImage: "arrow.clockwise")
                            }
                        }
                        Button(role: .destructive) {
                            state.deleteSingleMessage(msgId: msg.msgId)
                        } label: {
                            Label("删除此条消息", systemImage: "trash")
                        }
                    }

                HStack(spacing: 6) {
                    Text(msg.simLabel)
                    Text(BridgeTimestampFormatter.formatListTimestamp(ms: msg.timestampMs))
                    if isOut {
                        Text(deliveryStatusLabel(msg.deliveryStatus))
                            .foregroundStyle(msg.deliveryStatus == .failed ? .red : .secondary)
                        if msg.deliveryStatus == .failed {
                            Button("重发") {
                                state.retryFailedOutboundSMS(msg)
                            }
                            .fontWeight(.semibold)
                            .foregroundStyle(.red)
                        }
                    }
                    if let otp = msg.extractedOtp {
                        Button("复制 \(otp)") {
                            UIPasteboard.general.string = otp
                        }
                        .fontWeight(.semibold)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            if !isOut { Spacer(minLength: 48) }
        }
    }

    private func deliveryStatusLabel(_ status: SmsDeliveryStatusWire) -> String {
        switch status {
        case .queued: "排队中"
        case .sentToCarrier: "已发往运营商 ✓"
        case .delivered: "对方已送达 ✓✓"
        case .failed: "发送失败 ✕"
        case .unspecified: ""
        }
    }
}

private struct NewSmsComposeSheet: View {
    @Bindable var state: BridgeAppState
    @Environment(\.dismiss) private var dismiss

    @State private var recipient = ""
    @State private var bodyText = ""
    @State private var selectedSub: Int32 = 1
    @State private var showContactPicker = false

    var body: some View {
        NavigationStack {
            Form {
                Section("目标号码与发送 SIM 卡") {
                    HStack {
                        TextField("收件人号码 (如 10086 / +86138...)", text: $recipient)
                            .keyboardType(.phonePad)
                        Button {
                            showContactPicker = true
                        } label: {
                            Image(systemName: "person.crop.circle.badge.plus")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("从通讯录选择收件人")
                    }

                    Picker("发送 SIM 卡", selection: $selectedSub) {
                        if state.sims.isEmpty {
                            Text("SIM1").tag(Int32(1))
                            Text("SIM2").tag(Int32(2))
                        } else {
                            ForEach(state.sims) { sim in
                                Text(sim.displayLabel).tag(sim.sub_id)
                            }
                        }
                    }
                }

                Section("短信内容") {
                    TextEditor(text: $bodyText)
                        .frame(minHeight: 110)
                }
            }
            .navigationTitle("新建短信")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") {
                        state.sendSMS(to: recipient, body: bodyText, subID: selectedSub)
                        dismiss()
                    }
                    .disabled(recipient.trimmingCharacters(in: .whitespaces).isEmpty || bodyText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                selectedSub = state.selectedDialSubID
            }
            .sheet(isPresented: $showContactPicker) {
                SystemContactPhonePicker { pickedNumber in
                    let cleaned = pickedNumber.filter { $0.isNumber || $0 == "+" }
                    if !cleaned.isEmpty {
                        recipient = cleaned
                    }
                }
            }
        }
    }
}
