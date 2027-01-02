<div align="center">

# AirCall

**自托管双卡 / eSIM 蜂窝高清语音、验证码短信与云端防骚扰桥接系统（Android 13+ ↔ iPhone）**

[![CI](https://github.com/Chiiz0/AirCall/actions/workflows/ci.yml/badge.svg)](https://github.com/Chiiz0/AirCall/actions/workflows/ci.yml)
[![Release](https://github.com/Chiiz0/AirCall/actions/workflows/release.yml/badge.svg)](https://github.com/Chiiz0/AirCall/releases)
[![Go 1.24+](https://img.shields.io/badge/Go-1.24+-00ADD8?logo=go&logoColor=white)](server/)
[![Android 13+](https://img.shields.io/badge/Android-13%2B%20(Root)-3DDC84?logo=android&logoColor=white)](android/)
[![iOS 17.4+](https://img.shields.io/badge/iOS-17.4%2B%20(Swift%206)-000000?logo=apple&logoColor=white)](ios/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[English](README.md) | **简体中文**

</div>

---

**AirCall**（底层基于自研 `CellBridge` 协议栈）可将任意已获取 Root 权限的 **全品牌 Android 13+ (API 33+) 手机**转化为无人值守的纯数字双卡 / eSIM 蜂窝语音与短信网关，由**单一静态二进制 Go WebRTC 中继服务**连接至 **iPhone (`iOS 17.4+`，原生兼容外版 `CallKit` 与国行 `CH/A` `LiveCommunicationKit`)**。

全栈零 SIP / Asterisk / FreeSWITCH / `coturn` 外部依赖，彻底摒弃旧款芯片脆弱的 `tinymix` 混音器脚本；自托管用户无需购买 `$99/年` Apple 开发者账号或自行使用 Xcode 编译，所有推送均采用私有密钥端到端 `AES-256-GCM` 加密。

## 目录

- [系统拓扑概览](#系统拓扑概览)
- [核心技术特性](#核心技术特性)
- [安卓品牌与 ROM 适配矩阵](#安卓品牌与-rom-适配矩阵)
- [快速部署指南（3 分钟上手）](#快速部署指南3-分钟上手)
- [境内外双节点联邦集群（CN ↔ Global）](#境内外双节点联邦集群cn--global)
- [本地编译与自动化测试](#本地编译与自动化测试)
- [项目文档索引](#项目文档索引)
- [隐私与安全保障](#隐私与安全保障)
- [参与贡献](#参与贡献)
- [开源许可证](#开源许可证)

---

## 系统拓扑概览

```mermaid
flowchart LR
    subgraph Android["Rooted Android 13+ 蜂窝网关\n(APK + 通用 Magisk/KSU/APatch 模块)"]
        A1["三层纯数字通话音频引擎\nMODE_CALL_REDIRECT / TYPE_TELEPHONY / COMPAT"]
        A2["双卡 & eSIM 电话接管 + 验证码防拦截"]
        A3["系统级 CallScreeningService + 智能限充守护"]
    end

    subgraph Cluster["用户自托管 Go 中继（单节点或境内外双活联邦集群）"]
        S1["零配置自动签发 PKI 与端到端密钥\n(--auto-init · /api/v1/enroll)"]
        S2["单端口 TLS 1.3 + WebRTC ICE-TCP 复用\n(8443/tcp · SQLite WAL · 云端防骚扰)"]
        S3["Pion WebRTC 零转码 Opus 直通桥接\n(3479/udp ICEUDPMux + 3478/udp TURN)"]
    end

    subgraph PushPath["零知识推送唤醒链路"]
        R1["无状态盲转发推送网关\n(或自备 .p8 直连)"]
        P1["Apple PushKit VoIP &\nTime-Sensitive APNs"]
    end

    subgraph iPhone["iPhone 客户端 (iOS 17.4+ · Swift 6)"]
        I1["CallKit (外版) &\nLiveCommunicationKit (国行 CH/A)"]
        I2["NotificationServiceExt\nAES-256-GCM 本地解密与锁屏验证码提取"]
        I3["Opus 48kHz + 手动 RTCAudioSession 生命周期锁"]
    end

    Android <-->|"每设备独立 P-256 mTLS\n+ SRTP (3479/udp 或 8443/tcp)"| Cluster
    Cluster <-->|"锚定 Root CA / 双 CA + Ed25519 JWT\n+ SRTP (3479/udp 或 8443/tcp)"| iPhone
    Cluster -->|"仅转发 AES-256-GCM 密文"| R1
    R1 -->|"HTTP/2 ES256 盲签"| P1
    P1 -->|"密文推送唤醒"| iPhone
```

---

## 核心技术特性

### 1. 跨芯片纯数字通话音频引擎 (`android/.../audio/`)
- **彻底告别 `tinymix` / `tinyalsa` 兼容泥潭**：全面基于 Android 13+ 系统特权数字音频路由，覆盖高通骁龙 AudioReach (`SM8550`+)、联发科天玑、Google Tensor 与三星 Exynos 平台；自动协商 `48 / 32 / 16 / 8 kHz`（`PCM_16BIT` 单声道、`20 ms` 帧）并经连续低通抗混叠滤波重采样对接 WebRTC `48 kHz` Opus：
  1. **策略 A（首选 — `MODE_CALL_REDIRECT`）**：通过 `AudioManager.MODE_CALL_REDIRECT` + `AudioAttributes.Builder.setForCallRedirection()` 接管数字上下行，系统 `AudioPolicyService` 自动切断物理听筒与物理麦克风（机身零外放、零环境杂音）。
  2. **策略 B（实时热切回退 — `TYPE_TELEPHONY`）**：检测到部分定制固件下行持续全零或读取阻塞时，自动无感热切至 `AudioDeviceInfo.TYPE_TELEPHONY` 直绑路由并持续锁定物理听筒与麦克风静音。
  3. **策略 C（魔改 ROM 兜底 — `INCALL_REDIRECT_COMPAT`）**：适配拦截了 Java 层 `setMode(5)` 但原生 `AudioPolicyManager` 仍识别 `setForCallRedirection()` 的深度定制固件。
- **本机系统回铃音物理隔离 (`TelecomRingbackRoute`)**：外呼期间精准匹配系统 `UID 1000` 信令提示音并重定向至 `REMOTE_SUBMIX` 虚拟设备，杜绝安卓备用机外放响铃，同时向 iPhone 转发运营商早期媒体或合成标准 `450 Hz` 数字回铃音。
- **全双工无损双讲**：纯数字捕获无物理声学回声，显式关闭 Android 端软硬件 AEC 与 NS，确保双方同时说话不吞字、不削波。

### 2. 多品牌无人值守硬件与后台保活守护 (`android/magisk-module/` & `hardware/`)
- **通用 Magisk / KernelSU / APatch 特权模块**：挂载 `/system/priv-app/CellBridgeAgent`，按设备实际环境动态注入厂商 SELinux 规则，统一豁免 Doze、App Standby 及各厂后台冻结机制（ColorOS `OplusHansManager`、小米 HyperOS/MIUI `Millet`/`PowerKeeper`、三星 `Freecess`、vivo `ABE`）。
- **无头默认电话或伴生模式可选**：默认以非侵入伴生模式（`BridgeInCallService`）与系统原生电话共存；亦支持一键设为默认电话应用（`ROLE_DIALER` / `HeadlessInCallService`）实现 100% 息屏静默后台通话。
- **极性感知智能充电旁路锁 (`ChargeControlCatalog`)**：自动探测一加/OPPO/真我、Pixel、小米、三星、vivo 等正反向 sysfs 控电节点（`<= 45%` 补电、`>= 55%` 停充、`>= 42.0 °C` 紧急断充并推送高温告警），支持自定义 `/sys/path:enableVal:disableVal` 覆盖。
- **180 秒断网自愈与验证码防拦截**：双卡独立监测蜂窝驻网与 IMS VoLTE 注册，连续 180 秒失联自动利用 Root 切换飞行模式重驻网；结合最高优先级 `SMS_RECEIVED` / `WAP_PUSH_RECEIVED` 广播与 `content://sms` 观察者（按 `[号码, sha256(正文), ±5s]` 幂等去重），绕过定制系统对验证码短信的第三方读取限制。

### 3. 单二进制 Go 核心中继与境内外双活集群 (`server/`)
- **零外部重型依赖**：纯静态编译单二进制（`CGO_ENABLED=0`），内置 TLS 1.3 WebSocket 信令（Protobuf v3 与规范化 JSON 双编码）、`pion/webrtc/v4` 零转码 Opus RTP 转发、内嵌 `pion/turn/v4` 穿透服务与纯 Go SQLite (WAL) 持久化队列。
- **单端口 TCP 协议智能分流 (`8443/tcp`)**：首 4 字节无损嗅探技术让 `:8443/tcp` 同时承载 TLS 1.3 HTTPS/WSS 控制面与 **RFC 4571 WebRTC ICE-TCP** 媒体候选；即便身处封禁全部 UDP 端口的企业/酒店网络，通话语音也能经 TCP `8443` 自动回退连通。
- **零配置 PKI、45 天证书自动续期与双 CA 兼容**：首次启动（`--auto-init`）自动生成 ECDSA P-256 Root CA、符合 Apple SC-081v3 规范的 45 天自动轮换服务端证书、Ed25519 密钥与 `AES-256-GCM` 推送密钥，同时原生支持 Let's Encrypt 公网证书与内部 mTLS CA 双轨并行。
- **境内外双节点 Active-Active 联邦集群 (`cluster export` / `cluster join`)**：境内与海外节点通过单一 `:8443` mTLS 专线 (`/ws/peer`) 实时同步设备凭证、吊销列表、离线短信与防骚扰策略，支持跨节点实时桥接 Opus RTP 语音流及跨境 APNs 推送自动委派。

### 4. 系统级跨平台防骚扰与自建云端情报中心 (`shield/`)
- **PushKit 唤醒前静默拦截**：融合 Android 系统级 `CallScreeningService` (`ROLE_CALL_SCREENING`) 与服务端规则引擎，骚扰来电在挂起阶段即直接静默拦截（`SPAM_INTERCEPTED`），绝不触发 iPhone 锁屏响铃。
- **双卡独立策略与零明文通讯录匹配**：支持按 SIM 1 / SIM 2 独立配置漫游保号卡全拦、匿名号码拦截、陌生人拦截（采用 `SHA-256("cb-contact:" + 号码)` 16 位加盐哈希比对，通讯录绝不上传明文）、营销号段（拦截 `400/800/1010` 及 7 位以上 `95*`，自动放行 `955xx` 五位银行客服）、虚拟运营商号段、国际长途、3 分钟重拨放行与夜间免打扰时段。
- **联邦标记与远程情报源订阅**：自动汇聚手机 ROM 本地拦截标记（`OEM_CLOUD_MARK`），支持定时拉取远程 TXT/JSON 骚扰号段订阅源及自定义 `< 250 ms` HTTP Webhook 信誉查询。

### 5. 国行与外版自适应 iOS 客户端 (`ios/`，`iOS 17.4+`)
- **iPhone Duo** 展开后可同时查看短信列表和会话、拦截规则和记录、网关状态和详情。拨号和通话控件随折叠方向分区。完整的内外屏适配需使用 [iOS 27.1 或更新的 SDK](https://developer.apple.com/iphone-duo/prepare/) 构建。
- **ProMotion** 由系统按滚动和转场需要动态调节刷新率。通话计时仍每秒更新一次。
- **外版 `CallKit` 与国行 `CH/A` `LiveCommunicationKit` 双引擎**：合规支持锁屏全屏/横幅接听、灵动岛驻留、双向通话保持 (`Hold`)、蓝牙路由切换及纯本地通讯录姓名展示。
- **原生电话级通话页与一键验证码自动按键**：复刻 iOS 原生毛玻璃通话界面与顶部绿条悬浮胶囊；通话接通期间若收到 10 分钟内的新验证码短信，面板自动点亮 **「验证码」** 按钮，一键按序自动发送 DTMF 按键音完成银行/客服语音验证。
- **锁屏端到端解密与验证码提取**：`NotificationServiceExt` 在通知到达瞬间本地解密 `AES-256-GCM` 短信并落盘共享 SQLite (WAL)，自动提取 4–8 位中英文验证码，支持锁屏下拉一键复制与指定原 SIM 卡快捷回复。
- **中继节点选择**支持按实测延迟自动优选，也可直接指定国内节点或国际节点。

---

## 安卓品牌与 ROM 适配矩阵

要求 **Android 13+ (API 33+)** 且具备 **Magisk / KernelSU / APatch** Root 权限。

| 品牌 / 系统固件 | 芯片平台 | 数字通话音频策略 | 智能停充节点与极性 (`enable` / `disable`) |
| :--- | :--- | :--- | :--- |
| **一加 / OPPO / 真我** (ColorOS / OxygenOS / RealmeUI) | 骁龙 AudioReach / 天玑 | 策略 A (`MODE_CALL_REDIRECT`) + 自动热切策略 B | `oplus_chg/battery/mmi_charging_enable` (`1` / `0`) |
| **Google Pixel 7 / 8 / 9 系列** (Pixel UI / GrapheneOS / LineageOS) | Tensor G2–G4 / 骁龙 | 策略 A (`MODE_CALL_REDIRECT`) 首选，原生 pSIM + eSIM | `soc:google,charger/charge_disable` (`0` / `1`) |
| **小米 / Redmi / POCO** (HyperOS / MIUI 14+) | 骁龙 / 天玑 | 策略 A 自动热切策略 B / C | `qcom-battery/input_suspend` 或 `tran_aichg_disable_charger` (`0` / `1`) |
| **三星 Galaxy S / Z / A 系列** (OneUI 5.1+) | 骁龙 / Exynos | 策略 A 自动热切策略 B（支持 `ICCID` 精确选卡） | `power_supply/battery/batt_slate_mode` (`0` / `1`) |
| **vivo / iQOO** (OriginOS / FuntouchOS) | 骁龙 / 天玑 | 策略 A 自动热切策略 B / C | `power_supply/cms/charging_enabled` (`1` / `0`) |
| **荣耀 / 索尼 / 华硕 / 摩托罗拉 / Nothing / 类原生** | 骁龙 / 天玑 | 三层自适应 (`A → B → C`) | `input_suspend` (`0` / `1`)、`charging_enabled` (`1` / `0`) 或自定义节点 |

---

## 快速部署指南（3 分钟上手）

### 防火墙需放行端口

| 端口 | 协议 | 用途说明 |
| :--- | :--- | :--- |
| `8443` | `TCP` | TLS 1.3 WebSocket 信令（`/ws`、`/ws/peer`）、OTA 配对（`/api/v1/enroll`）、健康检查（`/healthz`）及 WebRTC **ICE-TCP** 单端口回退 |
| `3479` | `UDP` | `pion/webrtc` 单端口 `ICEUDPMux` 零转码 Opus 语音媒体转发 |
| `3478` 与 `49152-49252` | `UDP` | 内置 `pion/turn` 穿透中继服务（动态短期 HMAC-SHA1 凭证，应对运营商对称 NAT） |

### 1. 一键部署自托管服务端

**方式 A：Docker Compose 零配置启动（推荐）**

```bash
git clone https://github.com/Chiiz0/AirCall.git
cd AirCall

CELLBRIDGE_PUBLIC_IP=<你的服务器公网IPv4> \
CELLBRIDGE_PUSH_RELAY_URL=https://push.cellbridge.app \
docker compose up -d

# 查看首次启动自动生成的 24 小时一次性配对码、cellbridge://enroll 链接及终端原生二维码：
docker compose logs cellbridge-server
```

**方式 B：Linux 一键安装脚本**

```bash
curl -fsSL https://raw.githubusercontent.com/Chiiz0/AirCall/main/server/deploy/install.sh | sudo bash
```

### 2. 配对安卓网关手机（零电脑 / 零 ADB）

1. 从 [GitHub Releases](https://github.com/Chiiz0/AirCall/releases) 下载最新 `CellBridge-Magisk-<version>.zip`，在 Android 13+ Root 手机的 **Magisk / KernelSU / APatch** 中刷入并重启。
2. 打开桌面上的 **AirCall** 应用，在顶部 **Quick Pair with Self-Hosted Server** 填入服务器地址（`https://<服务器IP或域名>:8443`）与一次性配对码（`CB-XXXX-XXXX-XXXX-XXXX`），点击一键配对。
3. 服务端自动为该手机签发**设备独立的 ECDSA P-256 mTLS 客户端证书**并存入 Direct-Boot 存储区，手机意外重启后无需解锁屏幕即可自动重连上线。

### 3. 配对 iPhone 客户端（`iOS 17.4+`）

1. 在 iPhone 打开 **AirCall**，切换至底部 **「网关」** 标签页。
2. 直接扫描服务端终端输出的二维码（或点击 `cellbridge://enroll?...` 链接 / 手动输入服务器地址与配对码）。
3. 客户端自动校验 Root CA SHA-256 指纹（`ca_fp`），并将自建 CA 锚点、设备专属 Ed25519 JWT 与 256 位 `AES-256-GCM` 推送解密密钥安全写入 App Group Keychain。

### 日常设备管理、增发配对码与即时吊销

```bash
# 随时为新设备生成 30 分钟有效的一次性配对码与终端 UTF-8 二维码：
docker exec cellbridge-server cellbridge-server enroll --data-dir /data --host <你的服务器公网IPv4>

# 审计当前已配对的全部安卓与 iOS 设备、鉴权方式及最近活跃 IP / 时间：
docker exec cellbridge-server cellbridge-server devices list --data-dir /data

# 立即吊销丢失或淘汰的旧设备（拉黑凭证并清除推送令牌；在线会话约 2 秒内强制断开，不影响其他设备）：
docker exec cellbridge-server cellbridge-server devices revoke <device_id> --data-dir /data
```

---

## 境内外双节点联邦集群（CN ↔ Global）

针对「安卓网关常驻境内、持 iPhone 在海外漫游（或双线路容灾）」场景，AirCall 支持两台自托管服务器组成无外部数据库依赖的双活联邦集群：

```bash
# 1. 在国内节点（cn）导出共享 PKI 与端到端加密信任包
cellbridge-server cluster export --data-dir ./data --origin-host cn.example.com:8443 --out cluster-bundle.json

# 2. 将 cluster-bundle.json 安全传至国际节点（global）并完成初始化
cellbridge-server cluster join --bundle cluster-bundle.json --data-dir ./data --node-id global \
  --public-ip <海外节点公网IPv4> --public-host global.example.com

# 3. 启动国际节点，与国内节点建立 mTLS 对等连接
cellbridge-server --data-dir ./data --node-id global --node-region global \
  --public-ip <海外节点公网IPv4> --public-host global.example.com \
  --peer-url wss://cn.example.com:8443/ws/peer
```

国内节点与国际节点对等。组网后，`enroll` 生成的配对二维码会携带两个节点的地址。在 iPhone 上打开 **「网关 → 中继节点 → 连接方式」**，可选择 **自动优选**、**国内节点** 或 **国际节点**。指定节点后，启动和重连都跳过测速，只连接所选节点。无法识别地区的自建节点显示地址。详见[部署与集群运维手册](docs/deployment.md)。

---

## 本地编译与自动化测试

### 环境依赖
- **Go** `1.24+` 与 `protoc`（用于生成 `proto/` 绑定）
- **JDK 17** 与 **Android SDK** (`API 33+`)
- **Xcode 16+** 与 **Swift 6**（macOS 环境，用于构建 `ios/`）

### 常用构建与测试命令

```bash
# 运行全栈自动化测试套件（Go -race 竞态检测 + Android JUnit + iOS Swift 6 CoreTests）：
make test

# 从 proto/cellbridge/v1/bridge.proto 重新生成 Go 与 Android 协议绑定代码：
make proto

# 编译静态 Go 服务端二进制、签名版 Android Release APK + Magisk 模块、以及 iOS 客户端：
make server release-android ios
```

### Phase 0 安卓数字通话音频独立验证 (ADB)

在适配新机型或新 ROM 时，无需配对服务端即可通过 ADB 独立验证数字下行内录与上行测试音注入：

```bash
# 1. 使用卡槽 0 (SIM 1) 拨打运营商免费客服热线（如 10086 / 10000）：
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_DIAL \
  --es number 10086 --ei slot 0

# 2. 开启 15 秒纯数字通话探针：录制下行语音至 WAV 并向上行注入测试音：
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_AUDIO_PROBE \
  --es wav_out /data/local/tmp/downlink.wav \
  --es wav_in /data/local/tmp/test_tone.wav \
  --ei duration_sec 15
```

---

## 项目文档索引

| 文档路径 | 内容说明 |
| :--- | :--- |
| [README.md](README.md) | 英文国际标准版项目说明文档 (English Overview & Quick Start) |
| [docs/architecture.md](docs/architecture.md) | 系统架构与密码学安全设计（三端拓扑、零知识盲推送、单端口 ICE-TCP 复用、双节点联邦与云端防骚扰原理） |
| [docs/deployment.md](docs/deployment.md) | 部署、双节点集群组网与运维手册（Docker / `systemd`、Let's Encrypt 双 CA、反向代理、CLI 与环境变量全表） |
| [docs/outbound-audio.md](docs/outbound-audio.md) | 通话音频链路、系统回铃音物理隔离、跨 ROM 自适应回退策略与无声故障排查指南 |
| [AGENTS.md](AGENTS.md) | 硬件底层红线、PushKit 与 `RTCAudioSession` 状态机铁律及 AI 编码 Agent 架构约束规范 |
| [CONTRIBUTING.md](CONTRIBUTING.md) | 贡献指南、测试规范、新机型兼容性反馈与 Pull Request 流程 |
| [SECURITY.md](SECURITY.md) | 安全威胁模型、端到端密钥隔离机制与安全漏洞负责任披露流程 |
| [CHANGELOG.md](CHANGELOG.md) | 版本演进记录与重要架构变更日志 |

---

## 隐私与安全保障

- **语音与短信 100% 私有自托管**：双向语音 RTP 媒体流与 SQLite WAL 短信/通话记录仅存在于你自己的服务器与配对手机上。
- **端到端加密推送 (`AES-256-GCM`)**：来电唤醒（`encrypted_voip`）、短信通知（`encrypted_sms`）与高温告警（`encrypted_alert`）全部由用户自建服务端使用私有 256 位密钥完成本地加密（`nonce[12] || ciphertext || tag[16]`）。无论是无状态盲转发网关 `push-relay` 还是 Apple APNs 服务器，均无法获知来电号码、短信正文或验证码明文。
- **设备级独立凭证与秒级吊销**：每台配对安卓手机拥有独立的 ECDSA P-256 mTLS 客户端证书，每台 iPhone 拥有独立的 Ed25519 签名 JWT；单台设备吊销后约 2 秒内即切断在线会话并拉黑指纹，无需重置其他设备密钥。
- **通讯录零明文上传**：防骚扰陌生人识别采用加盐 16 位 SHA-256 截断摘要（`SHA-256("cb-contact:" + 规范化号码)`），来电与短信联系人姓名完全在 iPhone 本地实时解析。
- **出口 IP 查询**可在「网关」页手动刷新。已配对且未通话时，打开该页会通过独立的 HTTPS 请求向 `https://ezip.net.cn/api/ip` 查询本机出口 IP 和地区。结果仅供选路参考，不会切换节点，查询失败也不影响连接。请求不携带配对信息，App 不持久化出口 IP。

完整威胁模型与漏洞上报方式请参阅 [SECURITY.md](SECURITY.md)。

---

## 参与贡献

非常欢迎提交 Bug 修复、新安卓机型/ROM 的数字通话音频与充电旁路节点适配报告以及功能改进！在提交代码前，请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 并确保遵守 [AGENTS.md](AGENTS.md) 中记录的硬件与协议红线。

---

## 开源许可证

本项目基于 [MIT License](LICENSE) 开源发布。
