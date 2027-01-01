@preconcurrency import AVFoundation
import SwiftUI
import UIKit

public struct GatewaySettingsView: View {
    @Bindable var state: BridgeAppState

    @State private var enrollServerInput: String = ""
    @State private var enrollCodeInput: String = ""
    @State private var isEnrolling: Bool = false
    @State private var showQRScanner: Bool = false
    @State private var isProbingHealth: Bool = false
    @State private var healthProbeResult: String?
    @State private var confirmClearData: Bool = false

    @State private var wssURL: String = SharedKeychain.serverWSSURL
    @State private var secondaryWSSURL: String = SharedKeychain.secondaryServerWSSURL
    @State private var signedJWT: String = SharedKeychain.iosSignedJWT
    @State private var smsAESKeyB64: String = SharedKeychain.smsAESKeyBase64
    @State private var rootCAPEM: String = SharedKeychain.serverRootCAPEM
    @State private var selectedMode: CallUIModePreference = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto
    @State private var bannerMessage: String?

    private var pinnedCACount: Int {
        SharedKeychain.parsePEMCertificates(rootCAPEM).count
    }

    private var isAESKeyValid: Bool {
        let trimmed = smsAESKeyB64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = Data(base64Encoded: trimmed) else { return false }
        return data.count == 32
    }

    private var isJWTPlausible: Bool {
        let trimmed = signedJWT.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.split(separator: ".").count == 3
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("服务器地址 (如 https://203.0.113.10:8443)", text: $enrollServerInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    TextField("一次性配对码 (CB-XXXX-XXXX-XXXX-XXXX)", text: $enrollCodeInput)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    Button {
                        isEnrolling = true
                        Task {
                            do {
                                try await state.enrollWithPairingCode(
                                    serverOrLink: enrollServerInput,
                                    code: enrollCodeInput
                                )
                                syncLocalFieldsFromKeychain()
                                enrollCodeInput = ""
                                bannerMessage = "一键配对成功！已签发专属 JWT 并锚定 Root CA"
                            } catch {
                                bannerMessage = error.localizedDescription
                            }
                            isEnrolling = false
                        }
                    } label: {
                        HStack {
                            if isEnrolling {
                                ProgressView()
                                    .padding(.trailing, 6)
                            }
                            Label("输入配对码一键接入自建服务端", systemImage: "link.badge.plus")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isEnrolling || enrollServerInput.trimmingCharacters(in: .whitespaces).isEmpty)

                    Button {
                        showQRScanner = true
                    } label: {
                        Label("扫码一键配对 (识别终端或网页二维码)", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        guard let clip = UIPasteboard.general.string,
                              let link = SharedKeychain.extractEmbeddedEnrollLink(from: clip) else {
                            bannerMessage = "剪贴板中未找到 cellbridge://enroll 配对链接"
                            return
                        }
                        enrollServerInput = link
                        isEnrolling = true
                        Task {
                            do {
                                try await state.enrollWithPairingCode(serverOrLink: link, code: "")
                                syncLocalFieldsFromKeychain()
                                enrollCodeInput = ""
                                bannerMessage = "剪贴板一键配对成功！已签发专属 JWT 并锚定 Root CA"
                            } catch {
                                bannerMessage = error.localizedDescription
                            }
                            isEnrolling = false
                        }
                    } label: {
                        Label("从剪贴板识别配对链接一键接入", systemImage: "doc.on.clipboard.fill")
                    }
                    .disabled(isEnrolling)
                } header: {
                    Text("快速配对接入 (推荐 — 免手工导证书)")
                } footer: {
                    Text("在自建服务器运行 docker compose logs 或 cellbridge-server enroll 即可获取配对码，也可直接用系统相机打开 cellbridge://enroll 链接。")
                }

                Section {
                    if !state.activeServerNodeLabel.isEmpty {
                        LabeledContent("当前命中节点", value: state.activeServerNodeLabel)
                            .font(.caption)
                    }

                    TextField("主节点 (如国内 wss://cn.example.com:8443/ws?role=ios&format=json)", text: $wssURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    TextField("第二节点 (可选，如海外 wss://global.example.com:8443/ws)", text: $secondaryWSSURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    SecureField("Ed25519 签名 JWT", text: $signedJWT)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    if !signedJWT.isEmpty {
                        Label(
                            isJWTPlausible ? "Ed25519 JWT 格式校验通过" : "JWT 格式应为三段式 Header.Payload.Signature",
                            systemImage: isJWTPlausible ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(isJWTPlausible ? .green : .orange)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(
                                pinnedCACount > 0 ? "已锚定自建 Root CA 证书 (\(pinnedCACount) 张)" : "未配置自建 Root CA (使用系统默认信任链)",
                                systemImage: pinnedCACount > 0 ? "checkmark.shield.fill" : "shield"
                            )
                            .font(.caption)
                            .foregroundStyle(pinnedCACount > 0 ? .green : .secondary)
                            Spacer()
                            if !rootCAPEM.isEmpty {
                                Button("清除 CA", role: .destructive) {
                                    rootCAPEM = ""
                                }
                                .font(.caption)
                            }
                        }

                        TextEditor(text: $rootCAPEM)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(minHeight: 64, maxHeight: 100)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                    }
                } header: {
                    Text("双节点智能选路与连接参数 (国内/国外自动测速秒切)")
                } footer: {
                    Text("同时配置国内与海外两个互联节点时，App 每次连接与切换网络均会并发测速，国内网络自动走国内节点、海外网络自动走海外节点，单节点维护或故障无缝切换。")
                }

                Section {
                    SecureField("Base64 32字节 AES-256-GCM 密钥", text: $smsAESKeyB64)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    if !smsAESKeyB64.isEmpty {
                        Label(
                            isAESKeyValid ? "32 字节端到端 AES-256-GCM 密钥有效" : "密钥无效：需为解码后恰好 32 字节的 Base64 字符串",
                            systemImage: isAESKeyValid ? "lock.shield.fill" : "xmark.octagon.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(isAESKeyValid ? .green : .red)
                    }

                    Button {
                        if let clip = UIPasteboard.general.string {
                            if let link = SharedKeychain.extractEmbeddedEnrollLink(from: clip) {
                                enrollServerInput = link
                                isEnrolling = true
                                Task {
                                    do {
                                        try await state.enrollWithPairingCode(serverOrLink: link, code: "")
                                        syncLocalFieldsFromKeychain()
                                        bannerMessage = "剪贴板一键配对成功！已签发专属 JWT 并锚定 Root CA"
                                    } catch {
                                        bannerMessage = error.localizedDescription
                                    }
                                    isEnrolling = false
                                }
                                return
                            }
                            let parsed = SharedKeychain.parseProvisioningPayload(clip)
                            if let wss = parsed.wssURL { wssURL = wss }
                            if let alt = parsed.altWSSURL { secondaryWSSURL = alt }
                            if let jwt = parsed.jwt { signedJWT = jwt }
                            if let aes = parsed.aesKeyB64 { smsAESKeyB64 = aes }
                            if let ca = parsed.rootCAPEM { rootCAPEM = ca }
                            if parsed.hasAnyField {
                                bannerMessage = "已解析剪贴板配对配置 (WSS / JWT / AES / Root CA)"
                            } else {
                                bannerMessage = "剪贴板未检测到配对链接、ios-provision.json 或 credentials.env"
                            }
                        }
                    } label: {
                        Label("从剪贴板解析配对链接 / JSON / env", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("端到端来电与短信推送加密密钥 (App Group 共享)")
                } footer: {
                    Text("所有来电号码与短信验证码均使用您私有的 AES-256-GCM 密钥端到端加密，官方推送中转网关与苹果 APNs 服务器均无法解密任何明文。")
                }

                Section {
                    Picker("系统来电接管模式", selection: $selectedMode) {
                        ForEach(CallUIModePreference.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    LabeledContent("当前激活引擎", value: state.callUIManager.activeBackendName)
                    LabeledContent("设备标识 (device_id)", value: SharedKeychain.deviceID)
                } header: {
                    Text("国行 CH/A 与外版自适应来电界面")
                } footer: {
                    Text("国行 iPhone 在 iOS 17.4+ 下自动采用原生 LiveCommunicationKit (支持 PushKit 唤醒、灵动岛与横幅接听)，无需额外设置。")
                }

                Section {
                    Button {
                        state.isDemoMode = false
                        state.saveSettingsAndReconnect(
                            wssURL: wssURL,
                            secondaryWSSURL: secondaryWSSURL,
                            jwt: signedJWT,
                            aesKeyB64: smsAESKeyB64,
                            rootCAPEM: rootCAPEM,
                            uiMode: selectedMode
                        )
                        bannerMessage = "已保存至 App Group Keychain 并立即重连"
                    } label: {
                        Text("保存手动配置并重连")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }

                    Button {
                        isProbingHealth = true
                        let targetURL = wssURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? enrollServerInput
                            : wssURL
                        let ca = rootCAPEM
                        Task {
                            do {
                                let summary = try await SharedKeychain.probeServerHealth(wssOrBaseURL: targetURL, rootCAPEM: ca)
                                healthProbeResult = summary
                            } catch {
                                healthProbeResult = "探测失败: \(error.localizedDescription)"
                            }
                            isProbingHealth = false
                        }
                    } label: {
                        HStack {
                            if isProbingHealth {
                                ProgressView().padding(.trailing, 6)
                            }
                            Label("测试服务器 TLS 1.3 连通性 (/healthz)", systemImage: "network.badge.shield.half.filled")
                        }
                    }
                    .disabled(isProbingHealth)

                    if let healthProbeResult {
                        Text(healthProbeResult)
                            .font(.caption.monospaced())
                            .foregroundStyle(healthProbeResult.hasPrefix("探测失败") ? .red : .green)
                    }
                }

                Section("离线演示与本地数据隐私管理") {
                    Toggle(
                        "开启离线功能演示模式 (预览双卡与验证码体验)",
                        isOn: Binding(
                            get: { state.isDemoMode },
                            set: { state.setDemoPreviewMode($0) }
                        )
                    )

                    Button(role: .destructive) {
                        confirmClearData = true
                    } label: {
                        Label("清除本机全部配对密钥、短信与通话记录", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("网关配置")
            .sheet(isPresented: $showQRScanner) {
                PairingQRScannerSheet { scannedCode in
                    showQRScanner = false
                    if let url = URL(string: scannedCode), scannedCode.lowercased().hasPrefix("cellbridge://") {
                        state.handlePairingDeepLink(url)
                        bannerMessage = "已识别二维码，正在自动完成配对..."
                    } else {
                        enrollServerInput = scannedCode
                        bannerMessage = "已填入扫码内容，请确认后点击配对"
                    }
                }
            }
            .onChange(of: state.pairingBannerMessage) { _, msg in
                guard msg != nil else { return }
                syncLocalFieldsFromKeychain()
            }
            .confirmationDialog(
                "确认清除本机 Keychain 中的全部配对凭据及本地缓存的短信与通话记录？",
                isPresented: $confirmClearData,
                titleVisibility: .visible
            ) {
                Button("立即清除全部本机数据", role: .destructive) {
                    state.resetAllCredentialsAndLocalHistory()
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
                            try? await Task.sleep(for: .seconds(2.2))
                            bannerMessage = nil
                        }
                }
            }
        }
    }

    private func syncLocalFieldsFromKeychain() {
        wssURL = SharedKeychain.serverWSSURL
        secondaryWSSURL = SharedKeychain.secondaryServerWSSURL
        signedJWT = SharedKeychain.iosSignedJWT
        smsAESKeyB64 = SharedKeychain.smsAESKeyBase64
        rootCAPEM = SharedKeychain.serverRootCAPEM
    }
}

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
                onCameraUnavailable?("当前设备无可用摄像头（或处于模拟器环境），请直接在配置页粘贴配对码。")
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
