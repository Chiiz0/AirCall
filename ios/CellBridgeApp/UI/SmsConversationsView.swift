import SwiftUI
import UIKit

public struct SmsConversationsView: View {
    @Bindable var state: BridgeAppState
    @State private var path: [SMSDestination] = []
    @State private var composing = false
    @State private var filter = InboxFilter.all
    @State private var deleting: SMSThreadSummary?

    private enum InboxFilter: String, CaseIterable {
        case all = "全部短信"
        case unread = "未读短信"
        case codes = "验证码"
    }

    private var results: [SMSThreadSummary] {
        switch filter {
        case .all: state.filteredThreads
        case .unread: state.filteredThreads.filter { $0.unreadCount > 0 }
        case .codes: state.verificationThreads
        }
    }

    public var body: some View {
        NavigationStack(path: $path) {
            let results = self.results
            let lines = SMSRouting.lines(state.sims)
            List(results) { thread in
                let draft = filter != .codes && state.smsSearchQuery.isEmpty ? state.smsDrafts[thread.peerNumber] : nil
                let draftSlot = lines.first { $0.id == draft?.subID }?.slot
                SMSThreadRow(thread: thread, draft: draft?.text, draftSlot: draftSlot) {
                    path.append(SMSDestination(peer: thread.peerNumber, messageID: thread.matchedMessage?.id))
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 6, bottom: 10, trailing: 16))
                .swipeActions(edge: .leading) {
                    if thread.hasInbound { readButton(thread) }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    deleteButton(thread)
                }
                .contextMenu {
                    if thread.hasInbound { readButton(thread) }
                    Button("复制号码", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = thread.peerNumber
                    }
                    deleteButton(thread)
                }
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.immediately)
            .overlay {
                if results.isEmpty { emptyState }
            }
            .navigationTitle(filter == .all ? "短信" : filter.rawValue)
            .navigationDestination(for: SMSDestination.self) { target in
                SmsChatDetailView(state: state, target: target)
                    .id(target)
            }
            .searchable(text: $state.smsSearchQuery, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜索联系人、号码或短信")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("筛选短信", selection: $filter) {
                            ForEach(InboxFilter.allCases, id: \.self) { item in
                                Text(item.rawValue).tag(item)
                            }
                        }
                        if state.threads.contains(where: { $0.unreadCount > 0 }) {
                            Button("全部标为已读", systemImage: "envelope.open") {
                                state.markAllThreadsRead()
                            }
                        }
                    } label: {
                        Image(systemName: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel("筛选短信")
                    .accessibilityValue(filter.rawValue)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("新建短信", systemImage: "square.and.pencil") { composing = true }
                }
            }
            .confirmationDialog("删除与\(deleting?.peerDisplayName ?? deleting?.peerNumber ?? "")的所有短信？",
                                isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { thread in
                Button("删除会话", role: .destructive) { state.deleteThread(thread.peerNumber) }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("此操作会删除本机上的会话记录和草稿，无法撤销。")
            }
            .sheet(isPresented: $composing, onDismiss: openPendingThread) {
                NewSmsComposeSheet(state: state) { number, subID in
                    state.openSMS(to: number, subID: subID)
                }
            }
        }
        .onAppear {
            state.reloadMessagesFromSQLite()
            openPendingThread()
        }
        .onChange(of: state.pendingSMS) { openPendingThread() }
    }

    private func openPendingThread() {
        guard !composing, let target = state.pendingSMS else { return }
        state.pendingSMS = nil
        state.smsSearchQuery = ""
        filter = .all
        path = [target]
    }

    @ViewBuilder private var emptyState: some View {
        if !state.smsSearchQuery.isEmpty {
            ContentUnavailableView.search(text: state.smsSearchQuery)
        } else if filter != .all {
            ContentUnavailableView {
                Label(filter == .unread ? "没有未读短信" : "暂无验证码", systemImage: filter == .unread ? "envelope.open" : "key")
            } actions: {
                Button("查看全部短信") { filter = .all }
            }
        } else {
            ContentUnavailableView {
                Label("暂无短信", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text("网关收到的短信会显示在这里。")
            } actions: {
                Button("新建短信") { composing = true }
            }
        }
    }

    private func readButton(_ thread: SMSThreadSummary) -> some View {
        let unread = thread.unreadCount > 0
        return Button(unread ? "标为已读" : "标为未读", systemImage: unread ? "envelope.open.fill" : "envelope.badge.fill") {
            if unread { state.markThreadRead(thread.peerNumber) }
            else { state.markThreadUnread(thread.peerNumber) }
        }
        .tint(.blue)
    }

    private func deleteButton(_ thread: SMSThreadSummary) -> some View {
        Button("删除", systemImage: "trash", role: .destructive) { deleting = thread }
    }
}

private struct SMSThreadRow: View {
    let thread: SMSThreadSummary
    let draft: String?
    let draftSlot: Int?
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var preview: StoredSMSItem { thread.previewMessage }
    private var name: String { thread.peerDisplayName ?? thread.peerNumber }
    private var timestamp: String {
        let date = Date(timeIntervalSince1970: Double(preview.timestampMs) / 1000)
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(date) { return "昨天" }
        if Calendar.current.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.defaultDigits).day())
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                HStack(spacing: 0) {
                    Circle()
                        .fill(thread.unreadCount > 0 ? Color.blue : Color.clear)
                        .frame(width: 10, height: 10)
                        .frame(width: 20)
                        .accessibilityLabel(thread.unreadCount > 0 ? "\(thread.unreadCount) 条未读" : "")
                    if !typeSize.isAccessibilitySize {
                        SMSAvatar(name: thread.peerDisplayName, size: 48)
                            .padding(.trailing, 12)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(name)
                                .font(.headline)
                                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            if let draftSlot {
                                SIMSlotBadge(slot: draftSlot)
                            } else if draft == nil, preview.slotIndex >= 0 {
                                SIMSlotBadge(slot: Int(preview.slotIndex) + 1)
                            }
                            Spacer(minLength: 0)
                            if !typeSize.isAccessibilitySize { dateLabel }
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        if typeSize.isAccessibilitySize { dateLabel }
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            if draft != nil {
                                Text("草稿").foregroundStyle(.red)
                            } else if preview.direction == "outbound", preview.deliveryStatus == .failed {
                                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                                    .accessibilityLabel("发送失败")
                            }
                            Text(draft ?? thread.previewBody)
                                .foregroundStyle(.secondary)
                                .lineLimit(2, reservesSpace: !typeSize.isAccessibilitySize && preview.extractedOtp == nil)
                        }
                        .font(.subheadline)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sms.thread.\(thread.peerNumber)")
            if let otp = preview.extractedOtp, draft == nil {
                CopyOTPButton(code: otp)
                    .id(otp)
                    .padding(.leading, typeSize.isAccessibilitySize ? 20 : 80)
                    .padding(.bottom, -6)
            }
        }
        .alignmentGuide(.listRowSeparatorLeading) { [typeSize] _ in typeSize.isAccessibilitySize ? 20 : 80 }
    }

    private var dateLabel: some View {
        Text(timestamp)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
    }
}

struct SMSAvatar: View {
    let name: String?
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(.systemGray2), Color(.systemGray)], startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay {
                if let first = name?.first {
                    Text(String(first).uppercased())
                        .font(.system(size: size * 0.45, weight: .medium))
                } else {
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.54))
                }
            }
            .foregroundStyle(.white)
            .accessibilityHidden(true)
    }
}

struct CopyOTPButton: View {
    let code: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = code
            copied = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                Text(copied ? "已复制" : "复制 \(code)")
            }
            .font(.subheadline.weight(.medium).monospacedDigit())
            .foregroundStyle(.tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.tint.opacity(0.10), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "验证码已复制" : "复制验证码 \(code)")
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { copied = false }
        }
    }
}
