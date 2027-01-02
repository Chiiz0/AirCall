import SwiftUI

struct ShieldCloudView: View {
    let state: BridgeAppState

    private enum Endpoint: String, Identifiable {
        case feed = "添加订阅源"
        case webhook = "查号接口"
        var id: Self { self }
    }

    @State private var editor: Endpoint?
    @State private var draft = ""
    @State private var removingFeed: String?
    @State private var clearWebhook = false

    private var policy: CallShieldPolicyWire { state.callShieldPolicy }
    private var feeds: [String] { policy.remote_feed_urls ?? [] }
    private var webhook: String { policy.custom_lookup_webhook_url ?? "" }
    private var interval: Int32 { max(1, policy.feed_refresh_interval_hours ?? 12) }
    private var address: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section {
                Toggle("识别陌生来电", isOn: setting(\.cloud_lookup_enabled))
                Toggle("共享骚扰标记", isOn: setting(\.federated_learning_enabled))
            } footer: {
                Text("开启识别后，中继服务器会查询陌生来电号码。开启共享后，网关标记的骚扰号码会加入同一服务器的规则库。")
            }

            Section("规则库") {
                LabeledContent("规则总数", value: "\(policy.cloud_intel_total_count ?? 0) 条")
                LabeledContent("其中来自共享标记", value: "\(policy.cloud_intel_federated_count ?? 0) 条")
                Picker("自动更新", selection: Binding(
                    get: { interval },
                    set: { hours in state.updateCallShieldPolicy { $0.feed_refresh_interval_hours = hours } }
                )) {
                    ForEach(Set([6, 12, 24, 72, interval]).sorted(), id: \.self) { hours in
                        Text("每 \(hours) 小时").tag(hours)
                    }
                }
                if let ms = policy.last_feed_sync_at_ms?.value, ms > 0 {
                    LabeledContent("上次更新", value: BridgeTimestampFormatter.formatListTimestamp(ms: ms))
                }
                if let status = policy.last_feed_sync_status, !status.isEmpty {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                Button("立即更新", systemImage: "arrow.clockwise") {
                    state.triggerRemoteShieldFeedRefresh()
                }
                .disabled(feeds.isEmpty || !state.serverConnected || state.isDemoMode)
            }

            Section {
                ForEach(feeds, id: \.self) { feed in
                    Label(displayAddress(feed), systemImage: "link")
                        .lineLimit(2)
                        .swipeActions(allowsFullSwipe: false) {
                            Button("移除", role: .destructive) { removingFeed = feed }
                        }
                }
                Button("添加订阅源", systemImage: "plus.circle") {
                    draft = ""
                    editor = .feed
                }
            } header: {
                Text("订阅源")
            } footer: {
                if state.isDemoMode {
                    Text("演示模式下不会向服务器发送更改。")
                } else if !state.serverConnected {
                    Text("中继未连接。设置将在重连后同步，暂时无法手动更新。")
                } else if feeds.isEmpty {
                    Text("添加订阅源后，服务器会定期获取号码和号段规则。")
                }
            }

            Section {
                Button {
                    draft = webhook
                    editor = .webhook
                } label: {
                    LabeledContent("查号接口", value: webhook.isEmpty ? "未设置" : displayAddress(webhook))
                        .lineLimit(2)
                }
            } footer: {
                Text("规则库未命中时，服务器会将陌生来电号码发送到此接口。请只使用可信服务。")
            }
        }
        .navigationTitle("云端识别")
        .navigationBarTitleDisplayMode(.inline)
        .alert("移除订阅源？", isPresented: Binding(
            get: { removingFeed != nil },
            set: { if !$0 { removingFeed = nil } }
        ), presenting: removingFeed) { feed in
            Button("移除", role: .destructive) { state.removeRemoteShieldFeedURL(feed) }
            Button("取消", role: .cancel) {}
        } message: { feed in
            Text(displayAddress(feed))
        }
        .sheet(item: $editor) { endpoint in
            addressEditor(endpoint)
        }
    }

    private func setting(_ key: WritableKeyPath<CallShieldPolicyWire, Bool?>) -> Binding<Bool> {
        Binding(
            get: { policy[keyPath: key] == true },
            set: { value in state.updateCallShieldPolicy { $0[keyPath: key] = value } }
        )
    }

    // Query strings and credentials can contain private access tokens.
    private func displayAddress(_ raw: String) -> String {
        guard let url = URL(string: raw), let host = url.host else { return "网址" }
        return host + url.path
    }

    private func validationError(_ endpoint: Endpoint) -> String? {
        let candidate = endpoint == .webhook ? address.replacingOccurrences(of: "{number}", with: "123") : address
        guard let url = URL(string: candidate, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.host?.isEmpty == false else { return "请输入完整的 HTTP 或 HTTPS 地址。" }
        if endpoint == .feed, feeds.contains(address) { return "已添加此订阅源。" }
        return nil
    }

    private func addressEditor(_ endpoint: Endpoint) -> some View {
        let error = validationError(endpoint)
        return NavigationStack {
            Form {
                Section {
                    ShieldAddressField(address: $draft)
                    if !address.isEmpty, let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                } header: {
                    Text("网址")
                } footer: {
                    if endpoint == .feed {
                        Text("支持 TXT、CSV 和 JSON 格式。添加后会同时开启骚扰拦截和陌生来电识别。")
                    } else {
                        Text("地址含 {number} 时，服务器通过 GET 发送来电号码。其他地址通过 POST 接收含号码和卡槽的 JSON。接口返回 {\"blocked\":true} 时拦截来电。")
                    }
                }
                if endpoint == .webhook, !webhook.isEmpty {
                    Button("移除查号接口", role: .destructive) { clearWebhook = true }
                        .confirmationDialog("移除查号接口？", isPresented: $clearWebhook, titleVisibility: .visible) {
                            Button("移除", role: .destructive) {
                                state.updateCallShieldPolicy { $0.custom_lookup_webhook_url = "" }
                                editor = nil
                            }
                        }
                }
            }
            .navigationTitle(endpoint.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { editor = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(endpoint == .feed ? "添加" : "保存") {
                        if endpoint == .feed {
                            state.addRemoteShieldFeedURL(address)
                        } else {
                            state.updateCallShieldPolicy { $0.custom_lookup_webhook_url = address }
                        }
                        editor = nil
                    }
                    .disabled(error != nil || (endpoint == .webhook && address == webhook))
                }
            }
            .interactiveDismissDisabled(draft != (endpoint == .feed ? "" : webhook))
        }
    }
}

private struct ShieldAddressField: View {
    @Binding var address: String
    @FocusState private var focused: Bool

    var body: some View {
        TextField("https://", text: $address, axis: .vertical)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focused)
            .accessibilityLabel("网址")
            .accessibilityIdentifier("shield.cloud.address")
            .task { focused = true }
    }
}
