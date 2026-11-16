import SwiftUI
import UIKit

public struct SmsConversationsView: View {
    @Bindable var state: BridgeAppState
    @State private var showComposeSheet = false
    @State private var copiedOtpBanner: String?

    public var body: some View {
        NavigationStack {
            Group {
                if state.threads.isEmpty {
                    ContentUnavailableView(
                        "暂无短信会话",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("一加 11 收到的双卡短信与验证码会通过 AES-256-GCM 端到端加密实时推送至此。")
                    )
                } else {
                    List(state.threads) { thread in
                        NavigationLink {
                            SmsChatDetailView(
                                state: state,
                                peerNumber: thread.peerNumber,
                                initialSubID: thread.latestSubId
                            )
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Circle()
                                    .fill(thread.unreadCount > 0 ? Color.blue : Color.clear)
                                    .frame(width: 9, height: 9)
                                    .padding(.top, 6)

                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(thread.peerNumber)
                                            .font(.headline)
                                        Text(thread.latestSimLabel)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.secondary.opacity(0.15), in: Capsule())
                                        Spacer()
                                        Text(Date(timeIntervalSince1970: Double(thread.latestTimestampMs) / 1000.0), style: .time)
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
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("短信会话")
            .toolbar {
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
        .navigationTitle(peerNumber)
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

                HStack(spacing: 6) {
                    Text(msg.simLabel)
                    if isOut {
                        Text(deliveryStatusLabel(msg.deliveryStatus))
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

    var body: some View {
        NavigationStack {
            Form {
                Section("目标号码与发送 SIM 卡") {
                    TextField("收件人号码 (如 10086 / +86138...)", text: $recipient)
                        .keyboardType(.phonePad)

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
        }
    }
}
