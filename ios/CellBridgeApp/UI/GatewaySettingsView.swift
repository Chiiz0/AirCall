import SwiftUI

public struct GatewaySettingsView: View {
    @Bindable var state: BridgeAppState

    @State private var wssURL: String = SharedKeychain.serverWSSURL
    @State private var signedJWT: String = SharedKeychain.iosSignedJWT
    @State private var smsAESKeyB64: String = SharedKeychain.smsAESKeyBase64
    @State private var selectedMode: CallUIModePreference = CallUIModePreference(rawValue: SharedKeychain.callUIModeRaw) ?? .auto
    @State private var savedBanner = false

    public var body: some View {
        NavigationStack {
            Form {
                Section("Go 核心中继连接 (TLS 1.3 WebSocket)") {
                    TextField("wss://bridge.example.com:8443/ws?role=ios&format=json", text: $wssURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    SecureField("Ed25519 签名 JWT (cellbridge-server keygen 输出)", text: $signedJWT)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    SecureField("Base64 32字节 AES-256-GCM 密钥", text: $smsAESKeyB64)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("端到端短信推送加密密钥 (共享至 NotificationServiceExt)")
                } footer: {
                    Text("通过 App Group Keychain 同步给通知解密扩展，使苹果 APNs 服务器无法窥探银行与登录验证码明文。")
                }

                Section {
                    Picker("系统来电接管模式", selection: $selectedMode) {
                        ForEach(CallUIModePreference.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    LabeledContent("当前激活引擎", value: state.callUIManager.activeBackendName)
                } header: {
                    Text("国行 CH/A 与外版自适应来电界面")
                } footer: {
                    Text("国行 iPhone 在 iOS 17.4+ 下自动采用原生 LiveCommunicationKit (支持 PushKit 唤醒、灵动岛与横幅接听)，避开国行固件 CallKit 限制。")
                }

                Section {
                    Button {
                        state.saveSettingsAndReconnect(
                            wssURL: wssURL,
                            jwt: signedJWT,
                            aesKeyB64: smsAESKeyB64,
                            uiMode: selectedMode
                        )
                        savedBanner = true
                    } label: {
                        Text("保存配置并立即重连")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("网关配置")
            .overlay(alignment: .top) {
                if savedBanner {
                    Text("已写入 App Group Keychain 并重连")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 8)
                        .task {
                            try? await Task.sleep(for: .seconds(1.6))
                            savedBanner = false
                        }
                }
            }
        }
    }
}
