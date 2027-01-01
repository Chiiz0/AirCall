@preconcurrency import AVFoundation
import SwiftUI
import UIKit

private struct GatewayNodePicker: View {
    @Binding var selection: SharedKeychain.NodeSelection
    let hasSecondary: Bool

    var body: some View {
        Picker("连接方式", selection: Binding(
            get: { selection.available(hasSecondary: hasSecondary) },
            set: { selection = $0 }
        )) {
            Text("自动优选").tag(SharedKeychain.NodeSelection.automatic)
            Text("固定主节点").tag(SharedKeychain.NodeSelection.primary)
            if hasSecondary {
                Text("固定备用节点").tag(SharedKeychain.NodeSelection.secondary)
            }
        }
    }
}

public struct GatewaySettingsView: View {
    @Bindable var state: BridgeAppState

    @State private var showQRScanner: Bool = false
    @State private var showPairingSheet: Bool = false
    @State private var confirmClearData: Bool = false
    @State private var currentProbe: UUID?
    @State private var nodeReports: [SharedKeychain.HealthNodeProbeReport] = []
    @State private var selectedMode: CallUIModePreference = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto
    @State private var bannerMessage: String?

    @State private var wssURL: String = SharedKeychain.serverWSSURL
    @State private var secondaryWSSURL: String = SharedKeychain.secondaryServerWSSURL
    @State private var nodeSelection = SharedKeychain.nodeSelection
    @State private var signedJWT: String = SharedKeychain.iosSignedJWT
    @State private var smsAESKeyB64: String = SharedKeychain.smsAESKeyBase64
    @State private var rootCAPEM: String = SharedKeychain.serverRootCAPEM

    private var configuredEndpoints: [String] {
        SharedKeychain.buildDistinctWSSEndpoints(primary: wssURL, secondary: secondaryWSSURL)
    }

    private var isProbingNodes: Bool { currentProbe != nil }

    private var isInCall: Bool { state.activeCall != nil || state.callUIManager.hasActiveCall }

    private var isPaired: Bool {
        let hasCustomHost = !wssURL.contains("127.0.0.1") && !wssURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasCustomHost && !signedJWT.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var pinnedCACount: Int {
        SharedKeychain.parsePEMCertificates(rootCAPEM).count
    }

    private var activeHeadline: String {
        if state.isDemoMode { return "离线演示模式" }
        if state.serverConnected {
            if state.activeServerNodeLabel.hasPrefix("国际节点") { return "已连接 · 国际节点" }
            if state.activeServerNodeLabel.hasPrefix("国内节点") { return "已连接 · 国内节点" }
            return "已连接网关"
        }
        return isPaired ? "正在重连服务器…" : "尚未配对网关"
    }

    private var activeHostSubtitle: String {
        if state.isDemoMode { return "本地模拟双卡与验证码体验" }
        if !state.activeServerNodeLabel.isEmpty {
            return state.activeServerNodeLabel
        }
        if isPaired {
            return SharedKeychain.compactHostPort(nodeSelection == .secondary ? secondaryWSSURL : wssURL)
        }
        return "扫码或输入配对码即可接入自建中继"
    }

    private var statusDotColor: Color {
        if state.isDemoMode { return .purple }
        if state.serverConnected { return .green }
        return isPaired ? .orange : .secondary
    }

    public var body: some View {
        NavigationStack {
            List {
                // 1. Live Status & Smart Dual-Node Routing Hero Card
                Section {
                    connectionOverviewCard

                    if isPaired && !state.isDemoMode {
                        GatewayNodePicker(
                            selection: Binding(get: { nodeSelection }, set: selectNode),
                            hasSecondary: configuredEndpoints.count == 2
                        )
                        .disabled(isInCall)

                        ForEach(displayedNodes) { item in
                            nodeLatencyRow(item)
                        }

                        if nodeSelection == .automatic {
                            Button {
                                DialerFeedbackEngine.shared.playSelectionTick()
                                Task { await refreshNodeProbe(reconnectIfFaster: true) }
                            } label: {
                                HStack(spacing: 8) {
                                    if isProbingNodes {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: "bolt.horizontal.circle.fill")
                                            .foregroundStyle(.blue)
                                    }
                                    Text(isProbingNodes ? "正在检测节点延迟…" : "重新测速并优选节点")
                                        .font(.subheadline.weight(.medium))
                                }
                            }
                            .disabled(isProbingNodes || isInCall)
                        }
                    }
                } header: {
                    Text("当前连接与节点")
                } footer: {
                    if isPaired && !state.isDemoMode {
                        if isInCall {
                            Text("通话结束后可切换节点。")
                        } else if nodeSelection != .automatic {
                            Text("启动和重连时只连接所选节点，跳过测速。节点不可用时，请手动切换。")
                        } else if configuredEndpoints.count == 2 {
                            Text("自动测速并选择可用节点。固定节点后，启动和重连时将跳过测速。")
                        } else {
                            Text("可在「节点地址与证书密钥」中添加备用节点。")
                        }
                    }
                }

                // 2. Clean 2-Action Pairing Section
                Section("快速配对") {
                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        showQRScanner = true
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("扫码一键配对")
                                    .foregroundStyle(.primary)
                                Text("扫描服务端终端或面板二维码，自动同步双节点与证书")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.title3)
                                .foregroundStyle(.blue)
                        }
                    }

                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        showPairingSheet = true
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("配对码或剪贴板导入")
                                    .foregroundStyle(.primary)
                                Text("输入一次性配对码 CB-XXXX 或粘贴配对链接")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "key.horizontal.fill")
                                .font(.subheadline)
                                .foregroundStyle(.blue)
                        }
                    }
                }
                .disabled(isInCall)

                // 3. Call Interface Preference (Instant Apply)
                Section {
                    Picker("系统来电界面", selection: $selectedMode) {
                        ForEach(CallUIModePreference.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .onChange(of: selectedMode) { _, newMode in
                        DialerFeedbackEngine.shared.playSelectionTick()
                        SharedKeychain.callUIModeRaw = newMode.rawValue
                        state.callUIManager.updateModePreference(newMode)
                    }
                } header: {
                    Text("通话偏好")
                } footer: {
                    Text("当前生效引擎：\(state.callUIManager.activeBackendName)。国行 iPhone 在 iOS 17.4+ 下自动适配灵动岛与系统级横幅接听。")
                }

                // 4. Advanced Sub-page & Reset
                Section("高级与数据") {
                    NavigationLink {
                        AdvancedGatewaySettingsView(
                            state: state,
                            onSaved: { msg in
                                syncLocalFieldsFromKeychain()
                                bannerMessage = msg
                                Task { await refreshNodeProbe(reconnectIfFaster: false) }
                            }
                        )
                    } label: {
                        HStack {
                            Label("节点地址与证书密钥", systemImage: "server.rack")
                            Spacer()
                            Text(advancedTrailingSummary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if isPaired || !state.allMessages.isEmpty || !state.recentCalls.isEmpty {
                        Button(role: .destructive) {
                            confirmClearData = true
                        } label: {
                            Label("解除配对并清除本地记录", systemImage: "trash")
                        }
                        .disabled(isInCall)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("网关配置")
            .onAppear {
                syncLocalFieldsFromKeychain()
                if nodeSelection == .automatic && nodeReports.isEmpty {
                    Task { await refreshNodeProbe(reconnectIfFaster: false) }
                }
            }
            .onChange(of: state.pairingBannerMessage) { _, msg in
                guard msg != nil else { return }
                syncLocalFieldsFromKeychain()
                Task { await refreshNodeProbe(reconnectIfFaster: false) }
            }
            .sheet(isPresented: $showQRScanner) {
                PairingQRScannerSheet { scannedCode in
                    showQRScanner = false
                    if let url = URL(string: scannedCode), scannedCode.lowercased().hasPrefix("cellbridge://") {
                        state.handlePairingDeepLink(url)
                        bannerMessage = "已识别二维码，正在完成配对…"
                    } else {
                        showPairingSheet = true
                    }
                }
            }
            .sheet(isPresented: $showPairingSheet) {
                ManualPairingSheet(state: state) { successMsg in
                    syncLocalFieldsFromKeychain()
                    bannerMessage = successMsg
                    Task { await refreshNodeProbe(reconnectIfFaster: false) }
                }
                .presentationDetents([.medium, .large])
            }
            .confirmationDialog(
                "确认解除当前网关配对，并清除本机缓存的短信与通话记录？",
                isPresented: $confirmClearData,
                titleVisibility: .visible
            ) {
                Button("解除配对并清除数据", role: .destructive) {
                    guard !isInCall else { return }
                    state.resetAllCredentialsAndLocalHistory()
                    nodeReports = []
                    syncLocalFieldsFromKeychain()
                }
                Button("取消", role: .cancel) {}
            }
            .overlay(alignment: .top) {
                if let msg = bannerMessage {
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 8)
                        .task(id: msg) {
                            try? await Task.sleep(for: .seconds(2.3))
                            bannerMessage = nil
                        }
                }
            }
        }
    }

    // MARK: - Subviews

    private var connectionOverviewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 10, height: 10)
                    .shadow(color: statusDotColor.opacity(0.45), radius: 4)

                VStack(alignment: .leading, spacing: 2) {
                    Text(activeHeadline)
                        .font(.headline)
                    Text(activeHostSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if let rtt = state.signalingRttMs, state.serverConnected {
                    Text("\(rtt) ms")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background((rtt < 120 ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                        .foregroundStyle(rtt < 120 ? .green : .orange)
                }
            }

            if isPaired || state.isDemoMode {
                HStack(spacing: 8) {
                    statusChip(
                        icon: "antenna.radiowaves.left.and.right",
                        text: state.androidOnline ? "\(state.gatewayModel) 在线" : "安卓网关离线",
                        tint: state.androidOnline ? .green : .secondary
                    )
                    statusChip(
                        icon: "lock.shield.fill",
                        text: "端到端加密",
                        tint: .blue
                    )
                    statusChip(
                        icon: pinnedCACount > 0 ? "checkmark.seal.fill" : "globe",
                        text: pinnedCACount > 0 ? "自建 CA" : "公网证书",
                        tint: .secondary
                    )
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func statusChip(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.11), in: Capsule())
        .foregroundStyle(tint)
    }

    private var displayedNodes: [SharedKeychain.HealthNodeProbeReport] {
        if !nodeReports.isEmpty {
            return nodeReports
        }
        return configuredEndpoints.map { ep in
            let base = SharedKeychain.normalizeEnrollServerBaseURL(ep)
            let hp = SharedKeychain.compactHostPort(ep)
            return SharedKeychain.HealthNodeProbeReport(
                baseURL: base,
                hostPort: hp,
                reachable: state.serverConnected && isActiveHost(hp),
                rttMs: nil,
                regionTitle: guessRegionLabel(for: hp),
                peerConnected: false,
                androidOnline: state.androidOnline,
                pushLabel: "",
                errorMessage: nil
            )
        }
    }

    private func isActiveHost(_ hostPort: String) -> Bool {
        guard !hostPort.isEmpty else { return false }
        if nodeSelection != .automatic {
            let pinned = nodeSelection == .primary ? wssURL : secondaryWSSURL
            return SharedKeychain.compactHostPort(pinned).caseInsensitiveCompare(hostPort) == .orderedSame
        }
        if state.activeServerNodeLabel.localizedCaseInsensitiveContains(hostPort) {
            return true
        }
        let bestHost = SharedKeychain.compactHostPort(SharedKeychain.lastBestWSSEndpoint)
        if state.activeServerNodeLabel.isEmpty, !bestHost.isEmpty {
            return bestHost.caseInsensitiveCompare(hostPort) == .orderedSame
        }
        return false
    }

    private func guessRegionLabel(for hostPort: String) -> String {
        let lower = hostPort.lowercased()
        if lower.contains("ezcnet") || lower.contains("global") || lower.contains("hk") || lower.contains("sg") {
            return "国际节点"
        }
        if lower.contains("infinimesh") || lower.contains("cn") {
            return "国内节点"
        }
        return "自建节点"
    }

    private func nodeLatencyRow(_ item: SharedKeychain.HealthNodeProbeReport) -> some View {
        let active = state.serverConnected && isActiveHost(item.hostPort)
        let isPrimary = item.baseURL.caseInsensitiveCompare(SharedKeychain.normalizeEnrollServerBaseURL(wssURL)) == .orderedSame
        let role = isPrimary ? "主节点" : "备用节点"
        let status: (symbol: String, tint: Color) = if active {
            ("checkmark.circle.fill", .green)
        } else if item.reachable {
            ("circle.fill", .green.opacity(0.65))
        } else if item.errorMessage != nil {
            ("exclamationmark.circle", .orange)
        } else {
            ("circle", .secondary)
        }
        return HStack(spacing: 10) {
            Image(systemName: status.symbol)
                .font(.system(size: active ? 16 : 9, weight: .semibold))
                .foregroundStyle(status.tint)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(nodeSelection == .automatic ? "\(role) · \(item.regionTitle)" : role)
                        .font(.subheadline.weight(active ? .semibold : .regular))
                    if active {
                        Text("当前使用")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    } else if item.peerConnected {
                        Text("已互联")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(item.hostPort)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if let rtt = item.rttMs {
                Text("\(rtt) ms")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(rtt < 120 ? .green : .secondary)
            } else if let err = item.errorMessage {
                Text("不可达")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .help(err)
            }
        }
        .padding(.vertical, 2)
    }

    private var advancedTrailingSummary: String {
        let count = max(1, configuredEndpoints.count)
        let nodeText = count >= 2 ? "双节点" : "单节点"
        if state.isDemoMode { return "演示中" }
        return pinnedCACount > 0 ? "\(nodeText) · 自建 CA" : "\(nodeText) · 公网 TLS"
    }

    private func selectNode(_ selection: SharedKeychain.NodeSelection) {
        guard !isInCall, selection != nodeSelection else { return }
        DialerFeedbackEngine.shared.playSelectionTick()
        state.setNodeSelection(selection)
        syncLocalFieldsFromKeychain()
        if nodeSelection == .automatic {
            Task { await refreshNodeProbe(reconnectIfFaster: false) }
        }
    }

    private var canProbeNodes: Bool {
        isPaired && !state.isDemoMode && !isInCall &&
            nodeSelection == .automatic && SharedKeychain.nodeSelection == .automatic
    }

    private func refreshNodeProbe(reconnectIfFaster: Bool) async {
        guard canProbeNodes, !isProbingNodes else { return }
        let probe = UUID()
        currentProbe = probe
        let reports = await SharedKeychain.probeServerHealthNodes(
            wssOrBaseURL: wssURL,
            secondaryWSSOrBaseURL: secondaryWSSURL,
            rootCAPEM: rootCAPEM
        )
        // The user may have pinned a node or changed credentials while the requests were in flight.
        guard currentProbe == probe else { return }
        currentProbe = nil
        guard canProbeNodes else { return }
        nodeReports = reports

        if reconnectIfFaster {
            if let fastest = reports.first(where: { $0.reachable && $0.rttMs != nil }) {
                if !state.serverConnected || !isActiveHost(fastest.hostPort) {
                    state.wsClient.reconnectWithUpdatedCredentials()
                    bannerMessage = "\(fastest.regionTitle) 延迟最低，正在重新连接…"
                } else {
                    bannerMessage = "当前已处于最优节点 \(fastest.regionTitle) (\(fastest.rttMs ?? 0) ms)"
                }
            } else if let firstErr = reports.first?.errorMessage {
                bannerMessage = "测速未连通：\(firstErr)"
            }
        }
    }

    private func syncLocalFieldsFromKeychain() {
        if nodeSelection != SharedKeychain.nodeSelection || wssURL != SharedKeychain.serverWSSURL ||
            secondaryWSSURL != SharedKeychain.secondaryServerWSSURL || rootCAPEM != SharedKeychain.serverRootCAPEM {
            nodeReports = []
            currentProbe = nil
        }
        nodeSelection = SharedKeychain.nodeSelection
        wssURL = SharedKeychain.serverWSSURL
        secondaryWSSURL = SharedKeychain.secondaryServerWSSURL
        signedJWT = SharedKeychain.iosSignedJWT
        smsAESKeyB64 = SharedKeychain.smsAESKeyBase64
        rootCAPEM = SharedKeychain.serverRootCAPEM
        selectedMode = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto
    }
}

// MARK: - Focused Manual Pairing / Clipboard Import Sheet

private struct ManualPairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var state: BridgeAppState
    let onPaired: (String) -> Void

    @State private var serverInput: String = ""
    @State private var codeInput: String = ""
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        importFromClipboard()
                    } label: {
                        HStack {
                            Image(systemName: "doc.on.clipboard.fill")
                                .foregroundStyle(.blue)
                            Text("从剪贴板识别配对链接或配置文件")
                                .fontWeight(.medium)
                        }
                    }
                    .disabled(isSubmitting)
                } footer: {
                    Text("仅在点击此按钮时读取一次剪贴板，支持识别 cellbridge://enroll 配对链接、ios-provision.json 与 credentials.env。")
                }

                Section("手动输入配对码") {
                    TextField("服务器地址 (如 aircall.ezcnet.com:9443)", text: $serverInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    TextField("一次性配对码 (CB-XXXX-XXXX-XXXX-XXXX)", text: $codeInput)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    Button {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        submitManualPairing()
                    } label: {
                        HStack {
                            Spacer()
                            if isSubmitting {
                                ProgressView().padding(.trailing, 6)
                            }
                            Text("立即配对接入")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(isSubmitting || serverInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .disabled(state.activeCall != nil || state.callUIManager.hasActiveCall)
            .navigationTitle("配对接入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func submitManualPairing() {
        isSubmitting = true
        errorMessage = nil
        Task {
            do {
                try await state.enrollWithPairingCode(serverOrLink: serverInput, code: codeInput)
                isSubmitting = false
                onPaired("配对成功！已自动同步节点与证书")
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSubmitting = false
            }
        }
    }

    private func importFromClipboard() {
        guard let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clip.isEmpty else {
            errorMessage = "剪贴板为空"
            return
        }
        if let link = SharedKeychain.extractEmbeddedEnrollLink(from: clip) {
            serverInput = link
            submitManualPairing()
            return
        }
        let parsed = SharedKeychain.parseProvisioningPayload(clip)
        if parsed.hasAnyField {
            state.isDemoMode = false
            SharedKeychain.applyProvisioningBundle(parsed)
            state.wsClient.reconnectWithUpdatedCredentials()
            onPaired("已从剪贴板导入网关配置并重连")
            dismiss()
            return
        }
        errorMessage = "未在剪贴板识别到配对链接或有效配置"
    }
}

// MARK: - Clean Advanced Sub-Page (Nodes, TLS Certificate & E2EE Keys)

private struct AdvancedGatewaySettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var state: BridgeAppState
    let onSaved: (String) -> Void

    @State private var primaryHostInput: String = SharedKeychain.compactHostPort(SharedKeychain.serverWSSURL)
    @State private var secondaryHostInput: String = SharedKeychain.compactHostPort(SharedKeychain.secondaryServerWSSURL)
    @State private var nodeSelection = SharedKeychain.nodeSelection
    @State private var signedJWT: String = SharedKeychain.iosSignedJWT
    @State private var smsAESKeyB64: String = SharedKeychain.smsAESKeyBase64
    @State private var rootCAPEM: String = SharedKeychain.serverRootCAPEM
    @State private var isFetchingCA: Bool = false
    @State private var showRawCAPEM: Bool = false
    @State private var showRawSecrets: Bool = false
    @State private var localStatus: String?

    private var pinnedCACount: Int {
        SharedKeychain.parsePEMCertificates(rootCAPEM).count
    }

    private var caShortFP: String? {
        SharedKeychain.rootCAFingerprintShort(rootCAPEM)
    }

    private var isAESKeyValid: Bool {
        let trimmed = smsAESKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = Data(base64Encoded: trimmed) else { return false }
        return data.count == 32
    }

    private var isJWTPlausible: Bool {
        signedJWT.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").count == 3
    }

    private var primaryEndpoint: String {
        SharedKeychain.endpointForHostInput(primaryHostInput, stored: SharedKeychain.serverWSSURL)
    }

    private var secondaryEndpoint: String {
        SharedKeychain.endpointForHostInput(secondaryHostInput, stored: SharedKeychain.secondaryServerWSSURL)
    }

    private var hasSecondary: Bool {
        SharedKeychain.buildDistinctWSSEndpoints(primary: primaryEndpoint, secondary: secondaryEndpoint).count == 2
    }

    private var isInCall: Bool { state.activeCall != nil || state.callUIManager.hasActiveCall }

    var body: some View {
        Form {
            Section {
                LabeledContent("主节点") {
                    TextField("如 aircall.infinimesh.cloud:8443", text: $primaryHostInput)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                LabeledContent("备用节点") {
                    TextField("可选，如 aircall.ezcnet.com:9443", text: $secondaryHostInput)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                GatewayNodePicker(selection: $nodeSelection, hasSecondary: hasSecondary)
                    .disabled(isInCall)
            } header: {
                Text("服务器节点地址")
            } footer: {
                if isInCall {
                    Text("通话结束后可保存节点配置。")
                } else if nodeSelection == .secondary && !hasSecondary {
                    Text("当前没有独立的备用节点，保存后将固定主节点。")
                } else {
                    Text("填写域名和端口即可自动补全 WSS 地址。固定节点后，启动和重连时只连接该节点，不测速、不自动切换。")
                }
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(pinnedCACount > 0 ? "已信任自建 Root CA" : "系统默认信任 (支持 Let's Encrypt)")
                            .font(.subheadline.weight(.medium))
                        if let fp = caShortFP {
                            Text("SHA-256 指纹：\(fp)…")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("服务端使用 Let's Encrypt 公网证书时无需配置 CA")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: pinnedCACount > 0 ? "checkmark.shield.fill" : "globe")
                        .foregroundStyle(pinnedCACount > 0 ? .green : .blue)
                }

                Button {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    fetchCAFromConfiguredNodes()
                } label: {
                    HStack(spacing: 8) {
                        if isFetchingCA {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.down.doc.fill")
                        }
                        Text(pinnedCACount > 0 ? "从服务器刷新 Root CA" : "从服务器自动获取 Root CA")
                    }
                }
                .disabled(isFetchingCA)

                if !rootCAPEM.isEmpty {
                    Button("清除自建 CA (改用 Let's Encrypt / 系统证书)", role: .destructive) {
                        DialerFeedbackEngine.shared.playSelectionTick()
                        rootCAPEM = ""
                        localStatus = "已清除自建 CA，点击右上角保存后生效"
                    }
                }

                DisclosureGroup("手动查看或粘贴 PEM 证书", isExpanded: $showRawCAPEM) {
                    TextEditor(text: $rootCAPEM)
                        .font(.system(.caption2, design: .monospaced))
                        .frame(minHeight: 88, maxHeight: 140)
                }
            } header: {
                Text("TLS 1.3 证书信任")
            }

            Section("设备身份与端到端加密") {
                DisclosureGroup(isExpanded: $showRawSecrets) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Ed25519 设备签名 JWT")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SecureField("Header.Payload.Signature", text: $signedJWT)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("AES-256-GCM 推送端到端密钥 (Base64)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SecureField("32 字节 Base64 密钥", text: $smsAESKeyB64)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)
                } label: {
                    HStack {
                        Text("配对密钥状态")
                        Spacer()
                        Text(isJWTPlausible && isAESKeyValid ? "JWT 与 AES 正常" : "待完善")
                            .font(.footnote)
                            .foregroundStyle(isJWTPlausible && isAESKeyValid ? .green : .orange)
                    }
                }

                LabeledContent("设备标识") {
                    Text(SharedKeychain.deviceID)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Section("演示与调试") {
                Toggle(
                    "离线功能演示模式",
                    isOn: Binding(
                        get: { state.isDemoMode },
                        set: { state.setDemoPreviewMode($0) }
                    )
                )
            }

            if let localStatus {
                Section {
                    Text(localStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("节点与证书")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存并重连") {
                    DialerFeedbackEngine.shared.playSelectionTick()
                    saveChanges()
                }
                .fontWeight(.semibold)
                .disabled(isInCall || isFetchingCA)
            }
        }
    }

    private func fetchCAFromConfiguredNodes() {
        isFetchingCA = true
        localStatus = nil
        let candidates = SharedKeychain.resolvedWSSURLs(
            primary: primaryEndpoint, secondary: secondaryEndpoint, selection: nodeSelection
        )
        Task {
            do {
                let fetched = try await SharedKeychain.fetchServerRootCAPEM(candidates: candidates)
                rootCAPEM = fetched.pem
                localStatus = "已获取 \(fetched.summary)（指纹 \(fetched.sha256Hex.prefix(12))…），点击右上角保存即可生效"
            } catch {
                localStatus = "获取失败：\(error.localizedDescription)"
            }
            isFetchingCA = false
        }
    }

    private func saveChanges() {
        guard !isInCall else { return }
        guard !primaryEndpoint.isEmpty else {
            localStatus = "请输入有效的主节点地址"
            return
        }
        guard secondaryHostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasSecondary else {
            localStatus = "请填写与主节点不同的有效备用地址，或留空"
            return
        }
        let currentMode = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto
        state.isDemoMode = false
        state.saveSettingsAndReconnect(
            wssURL: primaryEndpoint,
            secondaryWSSURL: secondaryEndpoint,
            jwt: signedJWT,
            aesKeyB64: smsAESKeyB64,
            rootCAPEM: rootCAPEM,
            uiMode: currentMode,
            nodeSelection: nodeSelection.available(hasSecondary: hasSecondary)
        )
        onSaved("已保存节点配置并重新连接")
        dismiss()
    }
}

// MARK: - QR Scanner Sheet

private struct PairingQRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onCodeScanned: (String) -> Void
    @State private var cameraError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                QRScannerRepresentable(onCodeScanned: onCodeScanned, onCameraUnavailable: { msg in
                    cameraError = msg
                })
                .ignoresSafeArea()

                if let cameraError {
                    ContentUnavailableView(
                        "相机不可用",
                        systemImage: "camera.metering.unknown",
                        description: Text(cameraError)
                    )
                    .background(Color(.systemBackground))
                } else {
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(Color.green, lineWidth: 3)
                        .frame(width: 240, height: 240)
                }
            }
            .navigationTitle("扫描配对二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onCodeScanned: (String) -> Void
    let onCameraUnavailable: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerVC {
        let vc = ScannerVC()
        vc.onCodeScanned = onCodeScanned
        vc.onCameraUnavailable = onCameraUnavailable
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerVC, context: Context) {}

    final class ScannerVC: UIViewController, @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
        var onCodeScanned: ((String) -> Void)?
        var onCameraUnavailable: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var didEmit = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let videoDevice = AVCaptureDevice.default(for: .video),
                  let videoInput = try? AVCaptureDeviceInput(device: videoDevice),
                  session.canAddInput(videoInput) else {
                onCameraUnavailable?("当前设备无可用摄像头，请使用配对码方式接入。")
                return
            }
            session.addInput(videoInput)
            let metadataOutput = AVCaptureMetadataOutput()
            guard session.canAddOutput(metadataOutput) else {
                onCameraUnavailable?("无法初始化二维码扫描引擎。")
                return
            }
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
            metadataOutput.metadataObjectTypes = [.qr]

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.layer.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer

            let captureSession = session
            DispatchQueue.global(qos: .userInitiated).async {
                captureSession.startRunning()
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.layer.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let captureSession = session
            if captureSession.isRunning {
                DispatchQueue.global(qos: .background).async {
                    captureSession.stopRunning()
                }
            }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !didEmit,
                  let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  obj.type == .qr,
                  let val = obj.stringValue,
                  !val.isEmpty else { return }
            didEmit = true
            session.stopRunning()
            onCodeScanned?(val)
        }
    }
}
