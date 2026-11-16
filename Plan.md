针对**国行一加 11（型号 `PHB110`，骁龙 8 Gen 2 / `SM8550`，ColorOS 系统）\**与\**全自研现代协议栈**，以下是一份可直接作为 `SPEC.md` 投喂给代码 Agent（如 Claude Code、Codex、Cursor）执行的完整工程架构与实施规范。

## 一、 硬件基线排雷与核心技术选型（必读约束）

在让代码 Agent 动手写代码前，必须将以下**国行一加 11 (`PHB110`) 的底层硬件事实**写入项目的 `AGENTS.md` / `CLAUDE.md`，避免 Agent 照搬老旧开源代码踩坑：

1. **高通 `SM8550` 音频架构巨变（严禁使用旧版 `tinymix` 方案）**：
   - 一加 11 搭载的 `SM8550` (`kalama`) 已全面弃用传统高通 `tinyalsa` 路由，改用 **Qualcomm AudioReach (AGM + PAL)** 架构。老款骁龙芯片上的 `Incall_Music Audio Mixer MultiMedia1` 混音器节点在 `SM8550` 上**不存在**。
   - **正确路径**：利用 Android 13+ 原生引入的系统特权级 **Call Redirection / Call Audio Interception** 框架（`CALL_AUDIO_INTERCEPTION` + `AudioManager.MODE_CALL_REDIRECT` + `AudioAttributes.Builder.setForCallRedirection()`），在框架层完成纯数字上下行语音接管并自动切断手机物理听筒与麦克风。   
2. **摒弃传统 SIP/Asterisk，采用纯 Go + WebRTC (Opus) 全栈架构**：
   - **控制面（信令 + 短信 + 双卡状态）**：基于 **TLS 1.3 WebSocket + Protobuf（或严格类型化 JSON-RPC）** 双向长连接。
   - **媒体面（双向高清语音）**：端到端采用 **WebRTC (Opus 编码，16kHz/48kHz 单声道，20ms 帧长，开启 In-band FEC 与 DTX)**。服务端使用 **Go `pion/webrtc/v4`** 实现轻量级背靠背媒体流转发（B2BUA Track Relay）并内嵌 **`pion/turn`** 服务，编译为**单一静态二进制文件**，无需额外部署 FreeSWITCH 或 `coturn`。
3. **一加 ColorOS 专属系统对抗项**：
   - **防冻结（OplusHansManager）**：网关 APK 必须通过 Magisk / KernelSU / APatch 挂载至 `/system/priv-app` 获取系统级特权，并加入 Doze 白名单，防止 ColorOS 后台“墓碑机制（Hans）”冻结音频与网络线程。
   - **电池旁路限充节点**：Oplus 内核充电控制路径为 `/sys/class/oplus_chg/battery/mmi_charging_enable`（备选 `/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable`），写入 `0` 停止充电并保持当前电量，写入 `1` 恢复充电。   

## 二、 Monorepo 仓库目录结构规范

要求代码 Agent 按单一仓库（Monorepo）初始化，确保三端协议 Schema 严格同步：

Plaintext

```
cellbridge/
├── AGENTS.md                       # 全局硬件约束、架构红线与构建命令说明
├── proto/
│   └── cellbridge/v1/bridge.proto  # 统一信令、短信、SIM状态、设备遥测协议定义
├── server/                         # Go 1.24+ 核心中继与推送网关 (单二进制部署)
│   ├── cmd/cellbridge-server/
│   ├── internal/
│   │   ├── signaling/              # WebSocket 连接池、设备鉴权、状态机协调
│   │   ├── media/                  # pion/webrtc 双向音频桥接 + 内置 pion/turn
│   │   ├── push/                   # Apple HTTP/2 PushKit (VoIP) + APNs 推送器
│   │   └── store/                  # SQLite (WAL模式) 存储离线短信、通话记录与幂等队列
│   └── Dockerfile
├── android/                        # Kotlin, MinSDK 33 (Android 13+)
│   ├── app/                        # 核心网关 APK (com.cellbridge.agent)
│   │   └── src/main/java/com/cellbridge/agent/
│   │       ├── telecom/            # Companion InCallService + 双卡拨号/接听/DTMF控制
│   │       ├── audio/              # SM8550 双策略纯数字通话音频捕获与注入引擎
│   │       ├── sms/                # 双卡短信特权收发 + ColorOS 验证码防拦截监听
│   │       ├── rtc/                # WebRTC PeerConnection + 自定义 JavaAudioDeviceModule
│   │       └── hardware/           # Oplus 电池限充守护 + 飞行模式基带自愈 Watchdog
│   └── magisk-module/              # 自动打包 priv-app 权限配置与 SELinux/系统挂载脚本
└── ios/                            # Swift 6 + SwiftUI, iOS 17.4+
    ├── CellBridgeApp/
    │   ├── CallEngine/             # CallKit 与 LiveCommunicationKit 自适应封装层
    │   ├── Push/                   # PushKit VoIP 注册与普通 APNs 注册
    │   ├── RTC/                    # WebRTC.xcframework + RTCAudioSession 手动生命周期锁
    │   └── UI/                     # 双卡拨号盘、类 iMessage 短信会话、一加11状态监控面板
    └── NotificationServiceExt/     # 通知扩展：解密短信推送并提取验证码支持锁屏一键复制
```

## 三、 核心协议与呼叫状态机规范 (`proto` / Signaling)

### 1. 信令消息模型

所有控制信令走单一 TLS WebSocket 通道（推荐 Protobuf 或带 `seq` / `ack` 的 JSON Envelope），核心事件集：

| **方向**               | **消息类型 (type)**           | **核心字段与职责说明**                                       |
| ---------------------- | ----------------------------- | ------------------------------------------------------------ |
| Android → Server       | `sim.status_sync`             | 上报双卡 `slotIndex (0/1)`、`subId`、运营商名称、本机号码、5G/VoLTE 注册状态、信号 `dBm`、一加电池电量与温度 |
| Android → Server       | `call.inbound_ringing`        | 携带 `callId`、`subId`、`callerNumber`；此时一加 11 **保持振铃不接听** |
| Server → iOS           | `PushKit Payload`             | 仅在来电时发送！携带 `callId`、`callerNumber`、`simLabel`、`sdpOffer`（预协商加速） |
| iOS → Server → Android | `call.answer` / `call.reject` | iOS 用户滑块接听或拒接；Android 收到 `call.answer` 后才真正调用 `Call.answer()` 接通基带 |
| iOS → Server → Android | `call.dial`                   | iOS 发起外呼：指定 `subId` 与 `calleeNumber`                 |
| 双向                   | `call.dtmf` / `call.hangup`   | 发送按键音（`0-9`, `*`, `#`）或任意一端挂断同步（携带挂断原因枚举） |
| 双向                   | `rtc.sdp` / `rtc.ice`         | WebRTC SDP Offer/Answer 与 Trickle ICE Candidate 交换        |
| Android → Server → iOS | `sms.inbound`                 | 携带 `msgId (UUID)`、`subId`、`sender`、`body`、`timestamp`；需服务端落盘并等待 iOS `sms.ack` 确认 |
| iOS → Server → Android | `sms.outbound`                | 指定 `subId`、`recipient`、`body`；Android 返回 `sms.send_result`（含运营商送达回执） |
| iOS → Server → Android | `device.command`              | 远程运维指令：切换飞行模式重驻网、开关充电限制、触发音频环回自检 |

### 2. 来电异步唤醒时序（严防 PushKit 违规崩溃）

1. **运营商呼入一加 11**：Android `BridgeInCallService` 捕获 `STATE_RINGING`，生成唯一 `callId`，建立到 Go Server 的上行 WebRTC 通道（处于静音预备态），发送 `call.inbound_ringing`。
2. **服务端驻留与唤醒**：Go Server 将会话置为 `PARKING_FOR_IOS`（最长等待 35 秒），立即向 Apple HTTP/2 接口推送 **PushKit VoIP Push**。   
3. **iOS 极速接管（关键铁律）**：
   - iOS 收到 `pushRegistry(_:didReceiveIncomingPushWith:for:completion:)` 后，**必须在同一运行循环内无条件同步调用 `CallKit` 或 `LiveCommunicationKit` 上报来电**，再执行 `completion()`。
   - 后台并行连接 Go Server 的 WebSocket：若此时主叫已提前挂断，Server 立即下发 `call.hangup(REMOTE_CANCEL)`，iOS 调用系统接口结束振铃（**绝不能发第二次 PushKit 来取消通话**，否则会被 iOS 判定未汇报来电直接强杀并拉黑推送证书）。
4. **接通桥接**：用户在 iPhone 锁屏点击接听 → iOS 激活 `AVAudioSession` 并完成 WebRTC 握手 → Server 通知 Android → Android 执行 `call.answer(STATE_AUDIO_ONLY)` 并启动数字音频桥接协程，端到端延迟控制在 80ms 以内。

## 四、 模块一：一加 11 (`PHB110`) Android 网关实施细则

### 1. Magisk / KernelSU 特权模块构建 (`magisk-module`)   

构建脚本需将编译好的 APK 放入模块目录 `system/priv-app/CellBridgeAgent/CellBridgeAgent.apk`，并生成特权白名单文件 `system/etc/permissions/privapp-permissions-com.cellbridge.agent.xml`：

XML

```
<?xml version="1.0" encoding="utf-8"?>
<permissions>
    <privapp-permission name="com.cellbridge.agent">
        <permission name="android.permission.CALL_AUDIO_INTERCEPTION"/>
        <permission name="android.permission.MODIFY_AUDIO_ROUTING"/>
        <permission name="android.permission.CAPTURE_AUDIO_OUTPUT"/>
        <permission name="android.permission.CAPTURE_VOICE_COMMUNICATION_OUTPUT"/>
        <permission name="android.permission.MODIFY_PHONE_STATE"/>
        <permission name="android.permission.READ_PRIVILEGED_PHONE_STATE"/>
        <permission name="android.permission.CONTROL_INCALL_EXPERIENCE"/>
        <permission name="android.permission.ANSWER_PHONE_CALLS"/>
        <permission name="android.permission.CALL_PHONE"/>
        <permission name="android.permission.READ_CALL_LOG"/>
        <permission name="android.permission.RECEIVE_SMS"/>
        <permission name="android.permission.SEND_SMS"/>
        <permission name="android.permission.READ_SMS"/>
        <permission name="android.permission.START_ACTIVITIES_FROM_BACKGROUND"/>
    </privapp-permission>
</permissions>
```

在模块的 `service.sh` 启动脚本中（等待 `sys.boot_completed == 1` 后）自动执行保活与权限加固：

Bash

```
#!/system/bin/sh
until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
PKG="com.cellbridge.agent"
dumpsys deviceidle whitelist +$PKG
cmd appops set $PKG RECEIVE_SMS allow
cmd appops set $PKG READ_SMS allow
cmd appops set $PKG SEND_SMS allow
cmd appops set $PKG PLAY_AUDIO allow
cmd appops set $PKG RECORD_AUDIO allow
am start-foreground-service -n $PKG/.service.BridgeForegroundService
```

### 2. 非侵入式通话信令接管 (`Companion InCallService`)

无需替换 ColorOS 原生电话拨号盘：

- 在 `AndroidManifest.xml` 注册继承自 `android.telecom.InCallService` 的服务，声明权限 `android.permission.BIND_INCALL_SERVICE`，并将 `android.telecom.IN_CALL_SERVICE_UI` 设为 `false`。
- 凭借 `priv-app` 中的 `CONTROL_INCALL_EXPERIENCE` 权限，`TelecomManager` 会在每次来电和去电时自动绑定该服务，直接通过 `Call` 对象读取归属 SIM 卡 (`call.details.accountHandle`)、号码，并执行 `answer()`、`disconnect()`、`playDtmfTone()`。
- **双卡指定呼出**：遍历 `telecomManager.callCapablePhoneAccounts` 匹配目标 `SubscriptionInfo.subscriptionId`，将其装入 `Bundle(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, handle)` 后调用 `telecomManager.placeCall()`。

### 3. `SM8550` 纯数字通话音频引擎（主备双策略自适应）

集成 `org.lsposed.hiddenapibypass:hiddenapibypass` 解锁 Android 隐藏系统 API 访问。实现 `CallAudioTap` 接口，内建两套策略并支持配置切换：

- **策略 A（首选：Android 13+ `MODE_CALL_REDIRECT` 标准数字重定向）**：
  1. 通话进入 `STATE_ACTIVE` 时，通过反射调用 `AudioAttributes.Builder` 的隐藏方法 `.setForCallRedirection()`：   
     - **下行抓取（对方声音 → WebRTC 发送轨）**：构建带 `setForCallRedirection()` 与内部捕获源 `VOICE_DOWNLINK`（或 `VOICE_CALL`）的 `AudioRecord`（`16000Hz` 或 `48000Hz`, `PCM_16BIT`, `MONO`, `20ms` 缓冲区）。   
     - **上行注入（WebRTC 接收轨 → 基带发送）**：构建带 `USAGE_VOICE_COMMUNICATION` + `setForCallRedirection()` 的 `AudioTrack`。   
  2. 调用 `audioManager.mode = 5`（即 `AudioManager.MODE_CALL_REDIRECT`）。此时 Android `AudioPolicyService` 会自动断开基带与一加 11 物理听筒、物理麦克风的硬件 Patch，机身完全静音且不采集房间环境杂音，同时保持上述数字 `AudioRecord` / `AudioTrack` 全双工运行。   
  3. 通话结束时务必恢复 `audioManager.mode = AudioManager.MODE_NORMAL`。
- **策略 B（兜底：针对部分定制 ColorOS 版本的 `TYPE_TELEPHONY` 直连模式）**：
  - 若检测到 `MODE_CALL_REDIRECT` 下静音或路由失败，自动回退：枚举 `audioManager.getDevices(GET_DEVICES_OUTPUTS / INPUTS)` 找到 `AudioDeviceInfo.TYPE_TELEPHONY` 节点，调用 `audioTrack.setPreferredDevice(telephonyOut)` 注入上行、`AudioRecord(VOICE_DOWNLINK)` 采集下行，并调用 `audioManager.adjustStreamVolume(STREAM_VOICE_CALL, ADJUST_MUTE, 0)` 将手机听筒静音。   
- **对接 WebRTC**：使用 `io.getstream:stream-webrtc-android` 提供的 `JavaAudioDeviceModule` 自定义音频输入输出回调（或直接实现 `AudioDeviceModule`），把上述 20ms PCM 帧无损喂入 WebRTC PeerConnection，**关闭手机端的软件回声消除（AEC）与降噪（NS）**（因为是纯数字内录，无物理声学回声，关闭 AEC 可大幅提升音质与双讲表现）。   

### 4. ColorOS 短信防拦截与双卡收发

- **接收**：注册最高优先级 (`android:priority="2147483647"`) 的 `SMS_RECEIVED` 广播接收器（支持多段长短信 `SmsMessage.createFromPdu` 拼接与 `subscription` 提取）以及 `WAP_PUSH_RECEIVED` / Class-0 闪信监听；同时挂载 `content://sms` 的 `ContentObserver` 作为去重兜底（基于 `[sender, body_hash, timestamp_window_5s]` 幂等去重），彻底绕过 ColorOS 对含“验证码”字样短信的第三方读取限制。
- **发送**：调用 `context.getSystemService(SmsManager::class.java).createForSubscriptionId(subId).sendMultipartTextMessage(...)`，通过 `PendingIntent` 跟踪发送成功或失败状态码回传给 iOS。

### 5. 硬件常驻守护协程 (`HardwareGuardian`)

- **Oplus 智能控电**：每 60 秒读取 `/sys/class/power_supply/battery/capacity` 与温度。当电量高于 `55%` 时向 `/sys/class/oplus_chg/battery/mmi_charging_enable` 写入 `0`；低于 `45%` 时写入 `1`；若电池温度高于 `42°C` 立即断电并推送高温告警至 iPhone。
- **基带防假死自愈**：监听 `TelephonyCallback.ServiceStateListener`，若连续 180 秒处于 `STATE_OUT_OF_SERVICE` 或 IMS (VoLTE) 掉注册，自动利用 Root 执行 `cmd connectivity airplane-mode enable && sleep 5 && cmd connectivity airplane-mode disable` 重新驻网。

## 五、 模块二：Go 核心服务端实施细则 (`server`)

采用 Go 1.24+ 编写，无外部重型依赖，Docker 一键部署在你配备的优质服务器上：

1. **网络与安全设计**：
   - 推荐一加 11 与服务器之间额外套一层 **WireGuard / Tailscale**，或者直接使用 **mTLS（双向证书认证）** 建立 WebSocket 长连接；iOS 客户端使用 **Device Token + Ed25519 签名 JWT** 鉴权。   
   - 内置 **`pion/turn/v4`**：监听单一 UDP 端口（如 `3478`）并分配有限中继端口段，使用动态短期 HMAC 凭证（TURN REST API 标准），保证你在全球任何蜂窝漫游或严格 NAT 环境下使用 iPhone 都能 100% 穿透建立语音流。
2. **零转码 WebRTC 媒体桥接 (`pion/webrtc/v4`)**：
   - Server 分别与 Android 和 iOS 建立独立的 `webrtc.PeerConnection`，强制协商相同的 `audio/opus` (`48000Hz/2`, `minptime=10;useinbandfec=1;usedtx=1`)。
   - 使用 `webrtc.TrackLocalStaticRTP` 直接将 Android `TrackRemote` 读出的 RTP 包零拷贝转发给 iOS `TrackLocal`（反之亦然），无需服务端做昂贵的 PCM 重采样转码，CPU 占用近乎为零，延迟最低。
3. **双通道 Apple 推送引擎 (`apns2` HTTP/2 + `.p8` Auth Key)**：
   - 在你的 Apple Developer 后台创建一个 **APNs Auth Key (`.p8`)**（一个 `.p8` 密钥即可同时发送 VoIP PushKit 推送和普通 APNs 推送，永不过期！）：
     - **来电唤醒**：发送至 `apns-push-type: voip`，`apns-topic: <bundle_id>.voip`，`apns-priority: 10`，`apns-expiration: 0`（不缓存过期呼叫）。   
     - **新短信与系统告警**：发送至 `apns-push-type: alert`，`apns-topic: <bundle_id>`，Payload 中设置 `"interruption-level": "time-sensitive"` 与 `"mutable-content": 1`。Payload 内的短信正文可使用预共享对称密钥（AES-256-GCM）加密，这样即使经过苹果 APNs 服务器，苹果也看不到你的银行/登录验证码明文。

## 六、 模块三：iOS 客户端实施细则 (`ios`)

通过 Xcode 配置你的付费开发者账号，开启 `Push Notifications`、`Background Modes (Voice over IP, Audio, Remote notifications)`，打包上传至 **App Store Connect → TestFlight 内部测试**（无需等待人工审核即可立即在自己的 iPhone 上安装）。

### 1. 国行与外版自适应来电界面 (`CallUIManager` 协议封装)

定义统一的 `CallUIAdapter` 协议，根据设备型号或用户开关自动路由：

- **模式 1：`CallKit` (`CXProvider`)**：适用于外版 iPhone（及未触发限制的环境），拥有最完整的系统电话级锁屏界面、通话记录集成与蓝牙耳机控制。
- **模式 2：`LiveCommunicationKit` (`ConversationManager`)（iOS 17.4+ 原生支持）**：专为国行 `CH/A` iPhone 打造，合规支持 `PushKit` 锁屏唤醒、灵动岛驻留与系统级横幅接听，彻底避开国行固件对 `CallKit` 的底层拦截。

### 2. WebRTC 与 iOS 音频会话死锁防范（核心必做！）

这是自研 iOS VoIP 最容易出现“接通后双方无声”的地方，代码 Agent **必须严格按以下顺序实现**：

1. App 启动初始化 WebRTC 时，立即接管音频控制权：

   Swift

   ```
   let rtcAudioSession = RTCAudioSession.sharedInstance()
   rtcAudioSession.lockForConfiguration()
   rtcAudioSession.useManualAudio = true
   rtcAudioSession.isAudioEnabled = false
   try? rtcAudioSession.setCategory(AVAudioSession.Category.playAndRecord, with: [.allowBluetooth, .allowBluetoothA2DP])
   try? rtcAudioSession.setMode(AVAudioSession.Mode.voiceChat)
   rtcAudioSession.unlockForConfiguration()
   ```

2. **仅当** `CXProviderDelegate.provider(_:didActivate audioSession:)`（或 `LiveCommunicationKit` 音频激活回调）触发时，才执行：

   Swift

   ```
   RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
   RTCAudioSession.sharedInstance().isAudioEnabled = true
   ```

3. 在挂断回调 `didDeactivate` 中立即调用 `isAudioEnabled = false` 与 `audioSessionDidDeactivate(audioSession)`。

### 3. 短信验证码无感提取 (`UNNotificationServiceExtension`)

新建 Notification Service Extension Target（通过 App Group 共享 Keychain 中的 AES-256 密钥与本地 SQLite 数据库）：

- 收到加密短信 APNs 后，在 Extension 进程内本地解密正文并写入本地数据库。
- 使用正则匹配中文/英文验证码（如 `(?:验证码|校验码|code|OTP)[^\d]{0,8}(\d{4,8})`），若命中则将通知副标题改写为 `验证码：849201（下拉通知一键复制）`，并注册带“复制验证码”与“快捷回复”按钮的 `UNNotificationCategory`。

## 七、 投喂给代码 Agent 的分阶段实施路线图 (Execution Milestones)

切忌让代码 Agent 一次性生成所有三端代码，建议将其拆分为 **4 个带明确验收门禁（Verification Gate）的迭代阶段**依次推进：

### Phase 0：一加 11 音频与特权底座验证（最先执行，1 天内跑通）

- **给 Agent 的任务**：仅编写 `android/` 下的最小化验证 APK 与 `magisk-module` 打包脚本。提供两个 ADB 广播触发命令：
  1. 触发拨打 `10086` / `10010` 免费客服热线。
  2. 通话接通后启用 `MODE_CALL_REDIRECT` + `setForCallRedirection()`，把抓到的下行客服语音录制成 `/data/local/tmp/downlink.wav`，同时把一段预置的 `test_tone.wav`（或 TTS 语音）通过上行 `AudioTrack` 注入进去，并验证手机听筒是否完全静音。   
- **验收标准**：一加 11 机身不发声，`downlink.wav` 清晰录下客服语音且无环境杂音；用另一部手机对打测试，对方能清晰听到注入的 `test_tone.wav`。

### Phase 1：服务端骨架 + 双卡短信全链路贯通

- **给 Agent 的任务**：生成 `proto/` 协议、`server/`（WebSocket + SQLite + APNs `.p8` 推送）与 Android 端双卡状态同步、短信特权监听/发送、Oplus 电池限充守护，以及 iOS 端的基础短信收发 UI + `NotificationServiceExtension`。
- **验收标准**：拔掉 SIM 卡插入一加 11，向副卡发送含验证码短信，iPhone 锁屏在 1 秒内弹出加密解密后的验证码通知，且可在 iPhone App 内指定 SIM1 或 SIM2 回复短信；一加 11 电量稳定锁死在 50%。

### Phase 2：WebRTC 语音桥接与双端呼叫状态机

- **给 Agent 的任务**：在 `server/` 中接入 `pion/webrtc/v4` 与内嵌 `pion/turn`；在 Android 端将 Phase 0 验证通过的 `CallAudioTap` 接入 WebRTC；在 iOS 端接入 `PushKit` + `CallKit`/`LiveCommunicationKit` + `WebRTC.xcframework` 手动音频会话管理。
- **验收标准**：
  1. 杀掉 iPhone 后台并锁屏，拨打一加 11 手机号，iPhone 在 500ms 内全屏响铃，接听后双向高清通话无回声、一加 11 本机静音。
  2. 主叫未接通前挂断，iPhone 响铃立即同步停止且 App 不被系统强杀。
  3. 从 iPhone 选卡外呼银行/运营商客服，按拨号盘数字键发送 DTMF 能正常通过语音菜单。

### Phase 3：弱网抗损与无人值守加固   

- **给 Agent 的任务**：加入 WebSocket 断线指数退避重连、ICE Restart（应对 iPhone 从 Wi-Fi 走到户外 5G 不断通话）、离线期间未读短信与未接来电增量补推，以及 iOS 端的一加 11 远程诊断面板（查看实时信号、电池温度、一键重启基带）。