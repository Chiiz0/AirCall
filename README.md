# CellBridge (AirCall)

全自研现代协议栈双卡 / eSIM 蜂窝语音与短信桥接系统：支持 **全品牌 Android 13+ (API 33+) Root 手机**（一加 / OPPO / 真我、小米 / Redmi / POCO、Google Pixel、三星 Galaxy、vivo / iQOO、荣耀、Nothing / 索尼 / 华硕 / 摩托罗拉及 LineageOS/类原生等，涵盖高通骁龙、联发科天玑、Google Tensor、三星 Exynos 平台）与 **iPhone (`iOS 17.4+`，兼容国行 `CH/A` 与外版机型)**。

---

## 核心技术特性

- **跨平台纯数字通话音频三层自适应引擎 (`android/.../audio/`)**：
  - 彻底摒弃旧款芯片上脆弱且不跨平台的 `tinymix` / `tinyalsa` 混音器脚本，全面采用 Android 13+ 系统级数字音频路由，支持 `48kHz / 32kHz / 16kHz / 8kHz` 自动采样率协商与线性抗混叠重采样：
    1. **策略 A（首选 — `MODE_CALL_REDIRECT`）**：通过 `AudioManager.MODE_CALL_REDIRECT` + `AudioAttributes.Builder.setForCallRedirection()` 接管数字上下行，系统 `AudioPolicyService` 自动切断手机物理听筒与物理麦克风（机身零外放、零环境音采集）。
    2. **策略 B（实时热切回退 — `TYPE_TELEPHONY`）**：当检测到部分定制固件对策略 A 出现零能量静音或阻塞读取时，自动热切换至 `AudioDeviceInfo.TYPE_TELEPHONY` 直绑路由（支持 `VOICE_DOWNLINK` / `VOICE_CALL` 多源探测）并静音物理听筒与麦克风。
    3. **策略 C（深度定制 ROM 兼容 — `INCALL_REDIRECT_COMPAT`）**：针对拦截了 Java 层 `setMode(5)` 但原生 C++ `AudioPolicyManager` 仍支持 `setForCallRedirection()` 标志位的魔改固件提供第三级兜底。
  - WebRTC 侧显式关闭软硬件 AEC 与 NS，确保纯数字通话全双工双讲清晰无损。
- **多品牌无人值守硬件与杀后台守护 (`HardwareGuardian` + 通用 Magisk 模块)**：
  - Magisk / KernelSU / APatch 模块挂载至 `/system/priv-app/CellBridgeAgent`，按设备动态注入 SELinux 规则（避免非 Oplus 机型因未知类型报错），并统一豁免 Doze、App Standby Bucket 与各厂后台冻结器（ColorOS `OplusHansManager`、小米 HyperOS/MIUI `Millet/PowerKeeper`、三星 `Freecess`、vivo `ABE`）。
  - **多品牌极性感知智能充电旁路锁 (`ChargeControlCatalog`)**：自动识别正反向 sysfs 节点（45% 补电、55% 停充、`>=42°C` 紧急断充告警），并支持自定义 `/sys/path/node:enableVal:disableVal` 覆盖；即使在未暴露充电开关的内核上也自动降级保留 `42°C` 高温远程告警。
  - **180 秒无服务 / VoLTE 掉注册自愈**：自动触发飞行模式切换（含 `cmd connectivity` 与 `settings` 双回退）重驻网。
  - **双物理卡 + eSIM 与短信兼容**：支持按 `subId` / `ICCID` 精确绑定 `PhoneAccountHandle`（适配三星 OneUI、小米 HyperOS 与 Pixel eSIM），单条短信走 `sendTextMessage`、长短信走 `sendMultipartTextMessage` 规避 IMS 拼接头兼容问题。
- **单一静态二进制 Go 核心服务端 (`server/`)**：
  - 无 SIP / Asterisk / FreeSWITCH / `coturn` 外部依赖。
  - 控制面：TLS 1.3 WebSocket（二进制 Protobuf + 规范化 JSON 双编码；Android 端 ECDSA P-256 mTLS 双向证书 / WireGuard 密钥鉴权，iOS 端 Ed25519 签名 JWT 鉴权）。
  - 媒体面：`pion/webrtc/v4` 零转码 Opus (`48kHz`, `20ms`, `FEC+DTX`) 单端口 `ICEUDPMux` (`3479/udp`) 直通桥接 + 内置 `pion/turn/v4` (`3478/udp`) 动态短期 HMAC 穿透服务。
  - 推送面：单一 Apple `.p8` 密钥 HTTP/2 双通道推送（`PushKit VoIP` 严格单次唤醒 + `AES-256-GCM` 端到端加密短信 `Time-Sensitive` 通知 + `410 Gone` 失效令牌自动清理）。
- **国行与外版自适应 iOS 客户端 (`ios/`)**：
  - Swift 6 + SwiftUI (`iOS 17.4+`)，统一封装 `CallKit` (`CXProvider`) 与国行合规 `LiveCommunicationKit` (`ConversationManager`)，支持双向通话保持 (`CallHold`)、DTMF 与本地通讯录姓名匹配（纯本地解析，零上传）。
  - 支持自建 Root CA 证书自动锚定 (`SecTrustSetAnchorCertificates`) 与 `cellbridge://pair` 一键深度链接配对，无需在 iOS 系统设置中手工安装描述文件。
  - `NotificationServiceExt` 在锁屏通知到达时本地解密 AES-256-GCM 短信、落盘共享 SQLite (WAL)、同步桌面未读角标，并自动提取 4–8 位中英文验证码支持锁屏一键复制与原卡快捷回复。

---

## 安卓品牌与 ROM 适配矩阵（Android 13+ / API 33+，需 Magisk / KernelSU / APatch Root）

| 品牌 / 系统固件 | 芯片平台 | 数字通话音频策略 | 智能停充节点与极性 (`enable`/`disable`) |
| :--- | :--- | :--- | :--- |
| **一加 / OPPO / 真我** (ColorOS / OxygenOS / RealmeUI) | 骁龙 AudioReach / 天玑 | 策略 A (`MODE_CALL_REDIRECT`) 首选 | `oplus_chg/battery/mmi_charging_enable` (`1`/`0`) |
| **Google Pixel 7 / 8 / 9 系列** (Pixel UI / GrapheneOS / LineageOS) | Tensor G2–G4 / 骁龙 | 策略 A (`MODE_CALL_REDIRECT`) 首选，原生支持 pSIM + eSIM | `soc:google,charger/charge_disable` (`0`/`1`) |
| **小米 / Redmi / POCO** (HyperOS / MIUI 14+) | 骁龙 / 天玑 | 策略 A 自动热切策略 B/C | `qcom-battery/input_suspend` 或 `tran_aichg_disable_charger` (`0`/`1`) |
| **三星 Galaxy S / Z / A 系列** (OneUI 5.1+) | 骁龙 / Exynos | 策略 A 自动热切策略 B (`VOICE_CALL` + `ICCID` 选卡) | `power_supply/battery/batt_slate_mode` (`0`/`1`) |
| **vivo / iQOO** (OriginOS / FuntouchOS) | 骁龙 / 天玑 | 策略 A 自动热切策略 B/C | `power_supply/cms/charging_enabled` (`1`/`0`) |
| **荣耀 / 索尼 / 华硕 / 摩托罗拉 / Nothing / 类原生** | 骁龙 / 天玑 | 三层自适应 (`A -> B -> C`) | `input_suspend` (`0`/`1`) / `charging_enabled` (`1`/`0`) / 支持自定义节点 |

---

## 产品化三端分发与部署架构（详见 [ARCHITECTURE.md](ARCHITECTURE.md)）

CellBridge 对齐顶级自托管与商业混合生态（如 Tailscale、Bark、Home Assistant、Vaultwarden），采用 **「一键自托管服务端 + GitHub Releases 安卓发行版 + Apple App Store 官方标准客户端（配合零知识盲转发推送网关）」** 架构：

1. **极简自托管服务端 (`server/`)**：首次启动自动完成 ECDSA P-256 Root CA、TLS 1.3 证书、Ed25519 密钥与 `AES-256-GCM` 端到端加密密钥初始化（`--auto-init`），自动打印一次性配对码（`CB-XXXX-XXXX-XXXX-XXXX`）。**普通用户无需购买 `$99/年` Apple 开发者账号或手工管理证书**。
2. **GitHub Releases 安卓网关版 (`android/`)**：仓库 Release 自动构建发布签名版 `CellBridgeAgent.apk` 与通用 `CellBridge-Magisk.zip` 模块。刷入后直接在手机 App 输入「服务器地址 + 配对码」，服务端即动态签发**每台设备独立的 ECDSA P-256 mTLS 客户端证书**，全程无需电脑与 ADB。
3. **Apple App Store 官方 iOS 客户端 + 零知识盲推送网关 (`ios/` + `push-relay`)**：来电 `encrypted_voip`、短信 `encrypted_sms` 与硬件告警 `encrypted_alert` 全部在用户自建服务端使用私有 `AES-256-GCM` 密钥完成端到端加密，官方无状态 `cellbridge-server push-relay` 仅持有 App Store `.p8` 证书盲签转发密文，零数据库、零明文可见性；同时完整内置 Apple 隐私清单 (`PrivacyInfo.xcprivacy`)、审核演示模式与一键抹除本地数据功能。

---

## 快速部署与使用指南（普通用户 3 分钟上手）

### 1. 一键部署自托管服务端
> **防火墙放行端口**：`8443/tcp`（TLS 1.3 信令与 OTA 配对面）、`3479/udp`（WebRTC 单端口 `ICEUDPMux` 语音媒体面）、`3478/udp` 与 `49152-49252/udp`（内置 `pion/turn` 穿透中继）。

**方式 A：Docker Compose 零配置启动（推荐）**
```bash
CELLBRIDGE_PUBLIC_IP=<你的服务器公网IP> \
CELLBRIDGE_PUSH_RELAY_URL=https://push.cellbridge.app \
docker compose up -d

# 查看自动生成的 24 小时一次性配对码、cellbridge://enroll 链接及终端原生二维码（无需额外安装 qrencode）：
docker compose logs cellbridge-server
```

**方式 B：Linux 一键安装脚本（自动配置 Docker 或 systemd 沙箱服务）**
```bash
curl -fsSL https://raw.githubusercontent.com/your-org/CellBridge/main/server/deploy/install.sh | sudo bash
```

随时为新手机生成新的临时配对码，或审计 / 吊销已绑定的手机设备（无需重置其他手机的证书）：
```bash
# 生成 30 分钟一次性配对码（终端原生直接渲染 UTF-8 二维码，iPhone 打开「网关」页扫码配对）：
docker exec cellbridge-server cellbridge-server enroll --data-dir /data --host <你的服务器公网IP>

# 查看当前已配对的全部安卓与 iOS 设备及最近活跃 IP / 时间：
docker exec cellbridge-server cellbridge-server devices list --data-dir /data

# 立即吊销丢失或淘汰的旧设备（拉黑其凭证并清除推送令牌；在线设备约 2 秒内被断开，正在进行的通话同时结束）：
docker exec cellbridge-server cellbridge-server devices revoke <device_id> --data-dir /data
```

> **安卓鉴权**：启用 TLS 与客户端 CA 时（默认部署即是），服务端强制安卓端出示配对时签发的 mTLS 证书，不再接受共享令牌。若前置了会终止 TLS 的反向代理，可设置 `CELLBRIDGE_REQUIRE_ANDROID_MTLS=false`，之后配对的手机会改用每台独立、可单独吊销的令牌；但 `CELLBRIDGE_ANDROID_TOKEN` 共享令牌此时仍然有效且无法按设备吊销，泄露后需要更换。

### 2. 安装安卓端（从 GitHub Releases 下载，零 ADB 配对）
1. 从 GitHub Releases 下载最新 `CellBridge-Magisk-<version>.zip`，在 Android 13+ Root 手机的 Magisk / KernelSU / APatch 中刷入并重启。
2. 打开桌面上的 **CellBridge** 应用，在顶部 **Quick Pair with Self-Hosted Server** 填入服务器地址与 `CB-XXXX-XXXX-XXXX-XXXX` 配对码，点击一键配对即可自动签发独立 mTLS 证书并上线。

### 3. 安装 iPhone 端（App Store 标准客户端）
1. 在 iPhone (`iOS 17.4+`) 安装 **CellBridge**，从「网关」进入「输入配对码或从剪贴板导入」，填入服务器地址与 `CB-XXXX-XXXX-XXXX-XXXX` 配对码（或直接点击服务端日志输出的 `cellbridge://enroll?...` 链接）。
2. 客户端自动验证 Root CA SHA-256 指纹并写入 App Group Keychain（含自建 CA 锚定、Ed25519 JWT 与端到端 `AES-256-GCM` 推送解密密钥），即刻接管双卡来电与验证码通知。

### 网关状态和节点选择

iPhone 底部的「网关」同时显示设备在线状态、电量、温度、中继延迟和各张 SIM 卡的信号。点设备卡片查看电池保护和网络恢复。点「通话音频」查看路由、采样率或运行自检。右上角刷新按钮请求安卓重新上报状态。

在「网关 → 中继节点 → 连接方式」选择连接策略。通话期间无法切换。

| 选择 | 冷启动和断线重连 |
| --- | --- |
| 自动优选（默认） | 配置两个不同的节点时测速选路。通话中优先重试持有当前媒体会话的节点。 |
| 固定主节点 | 只连接主节点，跳过测速、后台复测和自动切换。 |
| 固定备用节点 | 只连接备用节点。若移除备用地址或将其改为与主节点相同，保存时改为固定主节点。 |

在「管理 → 节点地址与证书密钥」设置主、备用地址。固定选择会保留到下次启动。若所选节点不可达，可离线手动切换或恢复自动优选。页面中的中继延迟来自当前连接的心跳，与跨节点测速分开。

呼出路由、真机验证和断音排查见 [通话音频说明](OUTBOUND_AUDIO.md)。

---

## 开发者本地编译、自签与进阶工具

### 1. 编译全栈代码与运行自动化测试
```bash
# 运行 Go (-race)、Android JUnit、iOS Swift 6 全量单元与端到端集成测试：
make test

# 编译 Go 服务端、签名版 Android Release APK + Magisk 模块、iOS 客户端与通知扩展：
make server release-android ios
```

### 2. 运营官方零知识 App Store 推送中继 (`push-relay`) 或自备 `.p8` 直连
```bash
# 官方上架团队部署无状态零知识推送网关（仅需 Apple 开发者 .p8 密钥，无数据库，不接触任何用户 AES 密钥）：
./server/bin/cellbridge-server push-relay \
  --listen :8444 \
  --apns-p8 /etc/cellbridge/AuthKey_XXXXXXXXXX.p8 \
  --apns-key-id XXXXXXXXXX \
  --apns-team-id YYYYYYYYYY \
  --apns-bundle-id com.cellbridge.ios
```
（进阶开发者若自行使用 Xcode 重签名编译私有 Bundle ID，也可直接在自托管 `cellbridge-server` 配置 `--apns-p8` 直连 Apple APNs。）

### 3. 离线预生成证书与 Phase 0 安卓数字通话音频底座验证 (ADB)
```bash
# 离线生成静态 PKI 与配对包（可选，--auto-init 默认已自动处理）：
make keygen HOSTS="bridge.example.com,203.0.113.10"
make provision-android

# Phase 0 独立验证：卡槽 0 (SIM1) 拨打 10086 并录制 15 秒纯数字下行 WAV + 注入 440Hz 上行测试音：
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_DIAL \
  --es number 10086 --ei slot 0
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_AUDIO_PROBE \
  --es wav_out /data/local/tmp/downlink.wav \
  --es wav_in /data/local/tmp/test_tone.wav \
  --ei duration_sec 15
```
