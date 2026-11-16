# CellBridge (AirCall)

全自研现代协议栈双卡蜂窝语音与短信桥接系统：专为 **国行一加 11 (`PHB110`，骁龙 8 Gen 2 / `SM8550`，ColorOS Android 13+)** 与 **iPhone (`iOS 17.4+`，兼容国行 `CH/A` 与外版机型)** 设计。

---

## 核心技术特性

- **`SM8550` (`kalama`) 纯数字通话音频引擎**：
  - 彻底摒弃旧款骁龙芯片上已失效的 `tinymix` / `tinyalsa` 路由，原生采用 Android 13+ 特权级 `AudioManager.MODE_CALL_REDIRECT` + `AudioAttributes.Builder.setForCallRedirection()`（策略 A），并内建 `AudioDeviceInfo.TYPE_TELEPHONY` 自适应回退（策略 B）。
  - 通话接通瞬间自动切断一加 11 物理听筒与物理麦克风硬件 Patch（机身零外放、零环境音采集），WebRTC 侧显式关闭软硬件 AEC 与 NS，确保全双工双讲清晰无损。
- **单一静态二进制 Go 核心服务端 (`server/`)**：
  - 无 SIP / Asterisk / FreeSWITCH / `coturn` 外部依赖。
  - 控制面：TLS 1.3 WebSocket（支持二进制 Protobuf 与规范化 JSON 双编码；Android 端 mTLS 双向证书 / WireGuard 密钥鉴权，iOS 端 Ed25519 签名 JWT 鉴权）。
  - 媒体面：`pion/webrtc/v4` 零转码 Opus (`48kHz`, `20ms`, `FEC+DTX`) RTP 包直通桥接 + 内置 `pion/turn/v4` 动态短期 HMAC 穿透服务。
  - 推送面：单一 Apple `.p8` 密钥 HTTP/2 双通道推送（`PushKit VoIP` 严格单次唤醒 + `AES-256-GCM` 端到端加密短信 `Time-Sensitive` 通知）。
- **国行与外版自适应 iOS 客户端 (`ios/`)**：
  - Swift 6 + SwiftUI (`iOS 17.4+`)，统一封装 `CallKit` (`CXProvider`) 与国行合规 `LiveCommunicationKit` (`ConversationManager`)。
  - 严格执行 `RTCAudioSession` 手动音频生命周期锁（杜绝接通无声死锁）与 `NWPathMonitor` 驱动的无缝 `ICE Restart`（Wi-Fi ↔ 5G 不断话）。
  - `NotificationServiceExt` 在锁屏通知到达时通过 App Group Keychain 本地解密 AES-256-GCM 短信、落盘共享 SQLite (WAL) 并自动提取 4–8 位中英文验证码支持锁屏一键复制与原卡快捷回复。
- **ColorOS 无人值守硬件守护 (`HardwareGuardian`)**：
  - Magisk / KernelSU / APatch 模块挂载至 `/system/priv-app/CellBridgeAgent`，自动加入 Doze 白名单。
  - Oplus `mmi_charging_enable` 智能电量锁（`>=55%` 停充、`<=45%` 补电、`>=42°C` 紧急断电并推送高温告警）与 180 秒无服务自动飞行模式重驻网自愈。

---

## 快速构建与部署指南

### 1. 生成全套 mTLS 证书、Ed25519 JWT 与 AES-256-GCM 密钥
```bash
make keygen
# 输出位于 ./certs/ (含 ca.crt, server.crt, server.key, android-phb110.crt, android-phb110.key, credentials.env)
```

### 2. 启动 Go 核心服务端
```bash
# 本地或服务器直接运行：
make server test-server
# 或使用 Docker Compose 一键部署：
cd server && CELLBRIDGE_PUBLIC_IP=<你的服务器公网IP> docker compose up -d --build
```

### 3. 构建一加 11 特权网关与 Magisk 模块
```bash
make magisk test-android
# 产物：android/build/cellbridge-phb110-magisk.zip
```
在 Magisk / KernelSU / APatch 中刷入 `cellbridge-phb110-magisk.zip` 并重启一加 11，打开 `CellBridge Gateway` 填入服务器 WSS 地址与证书。

#### Phase 0 一加 11 底座独立验证命令 (ADB)
```bash
# 1. 指定 SIM1 拨打 10086 免费热线：
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_DIAL \
  --es number 10086 --ei slot 0

# 2. 通话接通后录制 15 秒数字下行至 /data/local/tmp/downlink.wav 并注入上行测试音：
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_AUDIO_PROBE \
  --es wav_out /data/local/tmp/downlink.wav \
  --es wav_in /data/local/tmp/test_tone.wav \
  --ei duration_sec 15
```

### 4. 构建 iOS 客户端与通知解密扩展
```bash
make ios
```
在 Xcode 中打开 [CellBridge.xcodeproj](ios/CellBridge.xcodeproj)，配置你的付费开发者 Team 与 App Group (`group.com.cellbridge.shared`)，归档上传至 TestFlight 内部测试即可安装使用。
