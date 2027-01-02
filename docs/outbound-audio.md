# 通话音频链路、回铃隔离与故障排查指南

单通排查可按[四端诊断编号与日志留存](call-diagnostics.md)对齐两台手机和两台中继的记录。

本文档详细说明 AirCall 从发起/接听通话到挂断释放的完整跨端数字音频链路、Android 系统回铃音物理隔离机制、跨 ROM 自适应回退策略、实测验证数据以及出现无声或断音时的标准排查顺序。

---

## 1. 一通电话的端到端代码路径

| 阶段 | 核心处理逻辑 | 关键代码入口 |
| :--- | :--- | :--- |
| **1. 发起呼叫** | 选定目标 SIM 卡并生成唯一 `call_id`，向 iOS 系统通话框架申请呼出；系统确认启动后创建 WebRTC Offer，复核会话仍存活后发送 `call.dial`，拦截连点双击、取消后迟到的回调以及离线队列中的过期呼叫。 | [BridgeAppState](../ios/CellBridgeApp/Signaling/BridgeAppState.swift) · [CallUIManager](../ios/CellBridgeApp/CallEngine/CallUIManager.swift) · [BridgeWebSocketClient](../ios/CellBridgeApp/Signaling/BridgeWebSocketClient.swift) |
| **2. iOS 音频会话锁** | App 启动即锁定 `useManualAudio = true` 与 `isAudioEnabled = false`；**仅在**当前 `CallKit` 或 `LiveCommunicationKit` 适配器触发 `didActivate(audioSession:)` 时开启音频，`didDeactivate` 立即关闭，与蜂窝侧何时接通严格解耦。 | [ManualAudioSessionController](../ios/CellBridgeApp/RTC/ManualAudioSessionController.swift) |
| **3. 服务端零转码中继** | Go 服务端为 iOS 与 Android 两腿分别协商 SDP 与 ICE（跨节点联邦时由网关所在节点生成网关侧 Offer）；`pion/webrtc` 从接收轨读取 `48 kHz` Opus RTP 后直接零拷贝写入对端发送轨，无需等待蜂窝侧接通即可透传早期媒体。 | [handleCallDial](../server/internal/signaling/hub.go) · [handlePeerCallDial](../server/internal/signaling/federation.go) · [pumpRTP](../server/internal/media/bridge.go) |
| **4. 网关预置路由与拨号** | 安卓网关校验当前无活跃/保持通话且媒体配置有效，建立 WebRTC 会话，**预先启动数字通话音频引擎与系统回铃音虚拟路由**，最后调用 `TelecomManager.placeCall`；指定 SIM 卡不可用时直接报错绝不误拨另一张卡。 | [BridgeForegroundService](../android/app/src/main/java/com/cellbridge/agent/service/BridgeForegroundService.kt) · [DualSimTelecomController](../android/app/src/main/java/com/cellbridge/agent/telecom/DualSimTelecomController.kt) |
| **5. 振铃与回铃隔离** | Telecom `STATE_DIALING` 映射为 `ALERTING`。有运营商早期媒体（彩铃/语音提示）时直接转发原音；若连续 20 帧（约 400 ms）静音，网关合成标准 `450 Hz`（响 1 秒、停 4 秒）数字回铃音仅送入 WebRTC，同时将安卓系统自身提示音导向不外放的虚拟设备。 | [AdaptiveCallAudioEngine](../android/app/src/main/java/com/cellbridge/agent/audio/AdaptiveCallAudioEngine.kt) · [TelecomRingbackRoute](../android/app/src/main/java/com/cellbridge/agent/audio/TelecomRingbackRoute.kt) |
| **6. 接通与下行健康巡检** | `STATE_ACTIVE` 立即停止合成回铃音并复核数字通话路由，PHB110 将提示音隔离保留到挂断，其他机型接通时释放；仅基于接通后的原始蜂窝下行帧判定信号健康度并执行无感恢复；iOS 端开始计时并保持用户预设的静音/免提状态。 | [CallRedirectAudioStrategy](../android/app/src/main/java/com/cellbridge/agent/audio/CallRedirectAudioStrategy.kt) · [DownlinkHealth](../android/app/src/main/java/com/cellbridge/agent/audio/DownlinkHealth.kt) |
| **7. 挂断与状态清理** | Telecom 系统回调与远端挂断信令在同一串行队列执行，按 `call_id` 精确回收对应的媒体连接、音频模式与唤醒锁；若远程挂断早于 `onCallAdded` 到达则预先登记取消标记，忽略无归属的残留通话恢复事件。 | [BridgeInCallService](../android/app/src/main/java/com/cellbridge/agent/telecom/BridgeInCallService.kt) · [SignalingClient](../android/app/src/main/java/com/cellbridge/agent/signaling/SignalingClient.kt) |

### 双向数字媒体流水线

- **下行（对方语音 → iPhone）**：
  蜂窝基带 RX → `VOICE_DOWNLINK` 数字捕获 → 单声道 `PCM_16BIT`（每帧 `20 ms`） → 若采样率非 `48 kHz` 自动重采样至 `48 kHz` → 每帧拆分为两个 `10 ms` 块送入 Android WebRTC JNI 录音入口 → Opus RTP（`FEC + DTX`） → Go 中继零拷贝转发 → iPhone 解码输出至系统听筒、扬声器或蓝牙耳机。
- **上行（iPhone 话筒 → 对方）**：
  iPhone 麦克风 → Opus RTP → Go 中继零拷贝转发 → Android `AudioTrackSink` → 混成单声道并经**连续低通抗混叠滤波**降采样适配蜂窝采样率（`48 / 32 / 16 / 8 kHz`） → 拼装为 `20 ms` 帧由独立高优先级线程写入蜂窝基带 TX。WebRTC 数字模块不创建本机麦克风或扬声器。只有接通后才向蜂窝侧写入，保持通话时清空待处理的帧。

核心实现详见 [WebRtcBridgeEngine.kt](../android/app/src/main/java/com/cellbridge/agent/rtc/WebRtcBridgeEngine.kt)、[UplinkDownsampler.kt](../android/app/src/main/java/com/cellbridge/agent/rtc/UplinkDownsampler.kt) 与 [WebRTCClient.swift](../ios/CellBridgeApp/RTC/WebRTCClient.swift)。

---

## 2. 关键硬件难点与工程对策

### 2.1 安卓备用机本机外放系统回铃音
- **成因**：部分定制 ROM（如 ColorOS）在外呼等待接通期间，由系统 `UID 1000` 创建 `ToneGenerator` 走 `STREAM_DTMF` / `USAGE_VOICE_COMMUNICATION_SIGNALLING` 播放本地回铃音，输出目标直指物理扬声器，且通话期间将流音量写为 `0` 仍会被系统强制抬回最低档 `1`。
- **对策 (`TelecomRingbackRoute`)**：外呼拨号前和 PHB110 入呼接听前，单独将系统 `UID 1000` 的 `USAGE_VOICE_COMMUNICATION_SIGNALLING` 送至 `AUDIO_DEVICE_OUT_REMOTE_SUBMIX`。这条策略只隔离提示音，蜂窝人声另行处理。

### 2.2 `MODE_CALL_REDIRECT` 与 `TYPE_TELEPHONY` 的跨通话差异与无感热切
- **现象**：实测部分 AudioReach 机型（如一加 11 `PHB110`，Android 16）在模式 5（`MODE_CALL_REDIRECT`）下拨打运营商自动语音热线可正常采集 `VOICE_DOWNLINK`，但普通双人语音通话接通后独立下行可能持续返回全零静音帧；且 Telecom 会在拨号过程中将音频模式改回 `MODE_IN_CALL`。
- **分级热切策略**：
  - **PHB110 自动模式**下，等待接听期间若从未收到运营商早期媒体且连续 25 帧（约 500 ms）静音，切换至 `MODE_IN_CALL + TYPE_TELEPHONY`。外呼接通后首次有效信号前连续 50 帧近零仍可触发直连。切换前后沿用同一通电话的静音保护。
  - **PHB110 自动来电**在接通后首次以模式 5 启动时，如果电话路由有效且系统没有明确标记录音被静音，等待至少 100 帧且约 2 秒连续近零。临界点再次确认后只重开直绑下行，保留上行音轨。如果仍连续近零约 1 秒才尝试整路恢复。明确丢失路由或系统标记静音时仍以 50 帧判断。独立读写故障不等待静音门槛。持续静音和无信号无法仅凭波形完全区分，详见[本机决策字段](../android/CALL_QUALITY.md)。
  - **通用机型默认策略**：优先保留标准 `MODE_CALL_REDIRECT`；接通后若持续 75 帧静音先尝试按 `16 kHz` 重开独立下行，再过 75 帧尝试单独直绑 RX，连续 200 帧仍无信号则切换整条链路至 `TYPE_TELEPHONY` 直连。出现有效语音后的正常说话停顿绝不误触发切换。
  - **严禁实时混入 `VOICE_CALL` 混合源**：`VOICE_CALL` 音源会混入 iPhone 注入的上行语音，导致用户听到自己的数字回声并误判下行已恢复；实时桥接已严格排除混合源（仅独立 Phase 0 硬件探测允许测试）。

### 2.3 一加 11 来电和外呼的本机静音

`VOICE_DOWNLINK` 有能量只能说明数字下行可用。PHB110 在 `MODE_CALL_REDIRECT` 下仍可能从听筒听见对方。即使 `STREAM_VOICE_CALL` 报告静音，Telecom 恢复的 6/9 音量也可能留在 AudioFlinger。

PHB110 的 ColorOS 16 专用模式通过已有的 root 授权设置独立的语音接收设备静音位 `OPLUS_VC_DOWNLINK_MUTE_MODE`，再用 `OPLUS_GET_VC_DOWNLINK_MUTE_STATE` 回读。网关在远程接听或外拨前检查这层保护。来电首次接通在模式 2 等待通话流静音稳定，再请求模式 5。短暂进入普通模式也可能重置设备静音位，模式变化会触发复核。应用只在释放自己的通话时恢复原先未静音的通道。其他品牌不发送这一厂商参数。

- **来电**。专用网关模式从首路来电振铃起保护听筒和麦克风。待接期间 WebRTC 发送轨关闭，不打开蜂窝语音采集或注入。收到 iPhone 接听指令后，在提交蜂窝接听之前复核静音和提示音路由。重复指令、过期回调和准备期间的取消不应再次触发接听。关闭专用模式时，PHB110 在收到远程接听请求后才保护听筒和麦克风。
- **外呼和恢复**。拨号前开启保护。接通、保持后恢复、策略切换时复核，监听音量与麦克风变化。关键切换后约一秒内每 20 ms 复核，平时每 500 ms 复核。无法确认静音时终止对应的网关呼叫。每帧写入前核对上行均路由到 `TYPE_TELEPHONY`。一旦路由异常，暂停并清空旧轨，重新验证后只写新帧。
- **挂断**。远程挂断后立即停止媒体传输，等待匹配的 `onCallRemoved` 或确认电话已经结束后再恢复本机音频。只解除本次接管前未静音的通道。服务重启时仅在电话空闲后尝试回收上次未恢复的静音状态。

真机验收时分别测试普通来电立即接听、长振铃后接听、对方在接听前取消、保持后恢复、双方各自挂断、紧接着再拨出。把 iPhone 和安卓网关分开放置，确认双方人声可听、一加听筒和扬声器安静，网关旁的环境音不会发往对端。同步查看 `dumpsys audio` 的 `STREAM_VOICE_CALL` 静音标志和 `mic mute`，以及 `dumpsys media.metrics` 的实际输出设备。仅凭音量档位或 `MODE_CALL_REDIRECT` 不能确认听筒是否出声。

### 2.4 音频连续性、抗混叠滤波与弱网自愈
- **独立下行卡死自愈 (`TelephonyRxRecovery`)**：当检测到录音器状态失效、连续 50 次读取失败或约 `2.5 s` 未产出完整 `20 ms` 帧时，仅原地重开 RX 采集端，保持 TX 上行与物理静音锁不断流。
- **上行低通抗混叠降采样 (`UplinkDownsampler`)**：`48 kHz` 直通不加额外滤波；当蜂窝侧协商为 `32 / 16 / 8 kHz` 时启用连续状态低通滤波器（群延迟 `<= 1.5 ms`，`1 kHz` 幅度误差 `<= 1%`，`3 kHz` 幅度误差 `<= 2%`，奈奎斯特频率以上阻带残余 `< 1%`），消除高频语音折叠混叠失真。
- **弱网 SDP 重传与通话期断流恢复**：
  - iOS 发起呼叫未收到 Answer 时，按 `4s → 8s → 16s → 32s`（上限 32s）重发当前 `rtc.sdp` 而不重复触发蜂窝拨号。
  - 通话期间暂停后台跨节点择优切换。iOS 每秒采样一次。已建立的音频流若约 4 秒无新包且丢包补偿持续增长，会尝试在原节点重启 ICE。若同一候选对在连续停收和补偿增长期间还发出了至少两次连接检查且应答数未增加，可提前到约 2 秒尝试。ICE 已报告断连时，在持续 1.25 秒后的下一次采样重新检查。保留保持通话、协商中和 8 秒冷却保护。
- **呼叫归属隔离**：服务端在内存保留 120 秒已结束通话墓碑，安卓端保留最近 128 个已结束 `call_id`；已有活跃或保持通话时拒绝并发新呼出，严防迟到的异步回调污染新会话。

---

## 3. 真机实测基准记录（OnePlus 11 `PHB110` / Android 16 ↔ iPhone CallKit）

1. **运营商自动语音客服连续双通验证（中国电信 SIM 2 → `10000`）**：
   - 两通接通时长分别为 `10.190 s` 与 `10.662 s`，iPhone 周期采样累计接收 RTP 包 `352+` 与 `307+`，解码音频能量 `0.981` 与 `1.281`，建连初期后 `concealedSamples` 保持恒定零增长。
   - 系统提示音轨（442 / 472）全部经输出线程路由至 `REMOTE_SUBMIX` 虚拟设备（438 / 468），一加机身全程静音，iPhone 听筒客服语音清晰。
2. **普通真人双向通话与回铃隔离对照验证**：
   - 提前静音切换 + 接通 `600 ms` 密集静音复核策略下：外呼真实回铃期间系统 `ToneGenerator` 音轨完全落入 `AUDIO_DEVICE_OUT_REMOTE_SUBMIX`；接通后约 `1.08 s` 捕获首个独立 `VOICE_DOWNLINK` 有效语音帧。
   - 分室通话与两台手机同桌近距离免提复测均确认：**双向语音清晰、一加本机零外放、主被叫双方均无声学或数字回声**，挂断后双卡立即恢复空闲且音频模式还原为 `MODE_NORMAL`。

---

## 4. Phase 0 安卓底座独立验证命令 (ADB)

在适配全新品牌或升级 Android 大版本固件时，可通过内置的 `Phase0DebugReceiver`（受系统 `DUMP` 权限保护，仅限 ADB Shell 调用）脱离服务端与 iPhone 单独检验安卓数字音频底座：

```bash
# 1. 通过卡槽 0 (SIM 1) 拨打免费运营商客服电话：
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_DIAL \
  --es number 10086 --ei slot 0

# 2. 通话接通后录制 15 秒纯数字下行语音至 WAV，同时向上行注入测试音 WAV：
adb shell am broadcast -p com.cellbridge.agent -a com.cellbridge.agent.ACTION_PHASE0_AUDIO_PROBE \
  --es wav_out /data/local/tmp/downlink.wav \
  --es wav_in /data/local/tmp/test_tone.wav \
  --ei duration_sec 15

# 3. 拉取录制的下行 WAV 到电脑试听（应清晰录下客服声音、无房间环境音，且手机听筒不发声）：
adb pull /data/local/tmp/downlink.wav .
```

---

## 5. 通话无声或断音排查清单

当在某款新固件上遇到通话单通、无声或外放泄漏时，请按以下顺序逐段定位：

| 排查观察点 | 正常标准与异常判读 |
| :--- | :--- |
| **1. 安卓本机是否响回铃**<br>(`TelecomRingbackRoute` 与 `dumpsys media.metrics`) | 检查外呼时系统信令音轨的输出设备是否指向 `AUDIO_DEVICE_OUT_REMOTE_SUBMIX`。若仍指向物理扬声器，说明该 ROM 修改了系统回铃音的 UID 或 `AudioUsage` 属性。 |
| **2. 原始蜂窝下行是否有能量**<br>(`Connected raw RX signal`) | **接通后**该计数应持续增长。若一直收到帧（`gapMs` 较小且 `fill10ms` 不持续增加）而没有 `Connected raw RX signal`，说明录音线程在跑但读到的是全零静音（或尚处于接通前的合成回铃阶段），可在 iPhone「网关 → 通话音频」手动切换策略 B (`TYPE_TELEPHONY`) 或策略 C (`INCALL_REDIRECT_COMPAT`) 对照验证。 |
| **3. 安卓 WebRTC 注入与发包**<br>(`gapMs`、`fill10ms`、`RTP outbound`) | 检查下行捕获帧间隔、补静音块数、WebRTC 发包和字节数的变化。切勿仅凭 ICE `connected` 状态判断音频是否正常。 |
| **4. iPhone 收包与系统音频激活**<br>(`AirCallAudio inbound` 与 `didActivate`) | 核对 iOS 日志中 `didActivate(audioSession:)` 已触发、收包计数增长、`totalAudioEnergy > 0` 且 `concealedSamples` 未持续飙升。若安卓持续发包而 iPhone 收包停滞，检查服务端 `3479/udp` / `8443/tcp` 防火墙及双节点 `/ws/peer` 转发统计。 |
| **5. 挂断后现场是否干净** | 挂断后双卡均应回到空闲状态，`AudioManager.mode` 恢复 `MODE_NORMAL`，临时回铃路由释放，通话流解除静音，确认无旧通话残留在 `HOLDING` 状态。 |

相关自动化回归测试覆盖：
- [接听与取消](../android/app/src/test/java/com/cellbridge/agent/BridgeCallHistoryTest.kt)、[静音与恢复](../android/app/src/test/java/com/cellbridge/agent/HandsetMuteGuardTest.kt)、[上行路由切换](../android/app/src/test/java/com/cellbridge/agent/TelephonyTxGuardTest.kt)
- 安卓原始下行静音判定与恢复：[DownlinkHealthTest.kt](../android/app/src/test/java/com/cellbridge/agent/DownlinkHealthTest.kt)
- iOS 通话期断流检测看门狗：[InboundAudioWatchdogTests.swift](../ios/CoreTests/Tests/CellBridgeCoreTests/InboundAudioWatchdogTests.swift)
- 服务端双节点联邦双向媒体与挂断清理：[federation_test.go](../server/internal/signaling/federation_test.go)

## 6. 查看实时质量与历史趋势

在 iPhone 的 App 内通话页点右上角的折线图。挂断后，从「双卡拨号 → 最近通话」点该行的折线图。初期约每秒采样一次，约 20 次后降至每 2 秒一次，短通话可能来不及生成样本。图表从首个样本起算，可能包含回铃。长通话按时间段保留峰值，横线表示该指标缺少数据。

| 想排查的问题 | 优先对照的指标 |
| --- | --- |
| 听不到对方或听到断音 | iPhone 的接收丢包率、抖动、音频补偿和缓冲，配合「往 iPhone」的队列丢弃。 |
| 对方听我断续 | 安卓网关的接收统计、节点间「往安卓」的排队、安卓「往蜂窝」丢弃与写入异常。 |
| 延迟时高时低 | 分别看两端到各自接入中继的 WebRTC RTT、节点间 WebSocket ping RTT 和本地排队。实际口到耳延迟还包含编码、播放及运营商语音链路。 |

- 每端优先读取选中 ICE 候选对的 RTT，缺失时用 RTCP 报告。接收丢包率按丢包数除以收包与丢包总数计算。趋势用相邻有效采样的增量，收发换流分别重置。补偿比例与平均缓冲来自 WebRTC 采样增量。远端反馈丢包只代表发送端到相邻中继这一段。
- 安卓向中继发送可选的 `call.quality` 报文，断线不补发。中继仅转给通话所属的 iPhone。跨节点时两个中继还分别上报排队峰值、丢弃、写入与注入错误。两端的包数采样时刻不同，不宜直接相减推算丢包。
- iPhone 按通话 ID 保存在本机 SQLite，最多 72,000 条采样。清空本地记录会删除样本。采样内容不包含录音、号码、候选 IP、SDP 或凭据。挂断时中继日志中的 `Cross-node audio summary` 记录各方向的累计计数。`/healthz` 的 `peer_rtt_ms` 只在近期有匹配应答时显示，`peer_control_chunks` 表示对端是否支持控制消息分片。
- 安卓两个方向各保留最多两个待处理的 20 ms 音频帧，超过 60 ms 的旧帧不再写入。中继队列最多 6 包，等待达到 120 ms 即过期，拥塞时先丢旧包。干线断开也会计入丢弃。控制消息按序处理，双方支持时超过 8 KiB 的消息分片发送，片间可传语音。已经进入 TCP 的数据仍可能受网络拥塞和重传影响。
- 中继连接日志的 `media_protocol` 表示相应终端选用的 ICE 传输协议。跨节点汇总用 `dropped_full`、`dropped_expired`、`dropped_disconnected` 区分满队、过期与节点间断连，`peak_enqueued_10ms` 表示单个 10 ms 窗口内的峰值入队数。终端恢复后瞬间到达的大批旧包可能挤满队列，即使 `max_queue_ms` 取整为零。
- 本地排障时，带 Swift `DEBUG` 编译条件的 iOS 客户端可通过 Xcode 启动环境变量 `AIRCALL_DIAGNOSE_QUALITY=1`，仅向调试控制台打印最近两通各最多 600 条质量采样。通话标识替换为序号。默认关闭，正式构建不包含此入口。

## 7. 接通初期与专用网关模式

- Android 使用固定版本的 WebRTC Java ADM 接口。构建时校验 AAR 并替换两个 Java 端点，升级 SDK 时必须复核 JNI 签名和真机双向环回。输入与输出分别由 10 ms 单调时钟驱动，缺少数字下行时送零，错过的时钟不追发。PHB110 自动外呼先开独立下行，策略 A 的上行推迟到接通，直接路由 B 仍可预热。两端 WebRTC 启用快速追帧及 20 包抖动缓冲上限，实际播放时延取决于网络、解码与设备。
- iPhone 的通话质量页支持按阶段查看数据。各阶段第一条有效采样建立基线，跨阶段窗口仅计入全程。网关上报应用主动切换或重开次数及最长耗时、单次写入耗时峰值、下行帧最大间隔、累计补零块数（10 ms）和累计主动跳过的上行帧数（20 ms）。与蜂窝写入异常及排队丢弃分开观察。底层自动重建需对照 Android 的 `dumpsys media.metrics`。
- 在一加上选择「专用网关模式 → 开启」。在支持的 ColorOS 16 PHB110 上关闭整机接通和挂断振动。充电时保持唤醒由系统开发者选项管理，AirCall 不读取或修改。选「关闭并恢复」可恢复保存的原值。正常停止服务时尝试还原，重启服务会重新应用。强杀或断电时备份留在本机。卸载或清除应用数据前请先关闭该模式。
- PHB110 专用网关使用默认拨号器角色时，ColorOS Telecom 16.23.1 会在挂断前再次检查当前电话的提醒标记。AirCall 在普通蜂窝电话振铃、拨号时，通过 `Call.putExtras` 向这通电话写入 `EXTRA_IS_SUPPRESSED_BY_DO_NOT_DISTURB`，覆盖接听前取消、拒接、第二路来电和已接通场景。该标记可能令一加将未接原因记作勿扰，iPhone 仍以通话状态和断开原因判断未接。此行为依赖该固件，其他版本保留唤醒后的检查。不会打开系统勿扰，跳过紧急呼叫、远程账户和禁止记录的电话。
- PHB110 的 ColorOS Telecom 16.23.1 在普通接听请求和响铃直接转入通话时都可能唤醒屏幕。专用网关作为默认拨号器，仅在收到 iPhone 的明确接听请求、静音保护就绪且只有一路符合条件的蜂窝语音来电时使用后台接听。进入 `STATE_AUDIO_PROCESSING` 已经接起蜂窝电话，必须复核听筒和麦克风静音，再调用 `exitBackgroundAudioProcessing(false)`。仅在真正收到 `STATE_ACTIVE` 后才开始双向音频。此过渡期间系统可能短暂显示后台音频处理通知。
- 后台接听的两个系统接口必须同时可用。其他固件、非专用模式及不适用的通话沿用普通接听。后台接听提交后不会重复接起，同一通话仍处于处理状态时允许再请求一次转入通话。接听或转入通话超时会结束该次桥接。实际验收须对照 `dumpsys telecom` 的 `REQUEST_PICKUP_FOR_AUDIO_PROCESSING`、`SET_AUDIO_PROCESSING`、`SET_ACTIVE` 与 `dumpsys batterystats --history` 的屏幕事件，同时确认双向音频。
- 接听或断开前按本次通话提前启动限时检查，系统唤醒原因和活动时间须一致才会请求休眠。第二路来电被拒后，只在第一路仍为唯一远程通话时检查延迟唤醒。
- PHB110 收到 iPhone 接听请求并成功提交后核对当前唯一的网关通话。来电和外呼均以 Telecom 的 `onCallRemoved` 及电话空闲作为挂断依据。仅对锁屏且最近由 OPlus Telecom 触发的唤醒尝试恢复睡眠，执行前复核时间、通话归属和操作记录。唤醒后 200 ms 内系统可能追加活动记录，允许对同一次唤醒完整重查一次。证据不符、已解锁或新通话时跳过。没有强制关屏，也不修改亮度或电源键行为，仍可能短暂亮屏。
- 在专用网关模式中查看 AirCall 自身的 root 检查结果。即使电脑上的 ADB 已能使用 root，超级用户管理器仍需单独允许 AirCall。可用 `adb logcat -s AirCallDisplay` 查看检查结果、跳过原因和耗时。只有确认设备已熄屏，才能认定恢复成功。
- 挂断后检查 `Capture teardown`。活动录音会话、麦克风和系统通话下行 AppOps 分别记录，某些系统的操作记录可能延迟清理。未取得结果时会显示 null。
- PHB110 专用模式只管理机主用户默认系统短信应用 `com.android.mms` 的 `message_notification_channel_id_1`。系统保留短信原文和其他渠道。该设置跨服务重启保留，关闭模式时按备份恢复。用户手动重开的渠道保留其选择。用 `adb logcat -s AirCallSms AirCallHandset AirCallDisplay` 分别查看渠道、接收设备静音和熄屏验证。系统要求的前台服务通知保持静默，系统隐私提示仍保留。
- 一加系统短信 16.60.10 在系统收件箱之外还维护独立的未读数。网关收到中继的短信确认后，以本机接收时间、卡、发件人和内容唯一匹配收件箱。只有同一会话全部未读短信均匹配回执，且系统和「信息」的计数、最新时间一致时，才调用该版本原生的「标为已读」并复核。角标由「信息」更新。不清除历史短信，不更改 iPhone 已读状态。关闭模式只恢复提醒设置，不撤销已读。未确认的消息保留在转发队列中，重连和在线每分钟重试。未知应用版本、无权限、混有其他未读、匹配失败或断网时，可能保留本机角标。
- iOS 端单独记录拨号和短信的 SIM 订阅 ID。已保存的卡不可用时必须重选。显式指定的回复线路或草稿优先。打开会话、标为已读或删除时，仅清理相应短信 ID 的通知。

- iOS 通知扩展在本机解密后，按已授权的通讯录匹配发件人。通知使用头像和简短卡槽，未知号码补充归属地。未授权、无头像或系统不支持时保留可用信息。验证码保留在原文，长按可复制或用原卡回复。通信通知需要主 App 的 Communication Notifications 签名能力；发送给系统的交互意图不包含短信正文或验证码。

## 8. 离线号码归属地

iPhone 和通知扩展优先使用本机共享目录中的一加索引，再用包内 [libphonenumber](https://github.com/google/libphonenumber) 号段和国家地区元数据补缺。包内附来源和 Apache 2.0 许可。归属地仅表示号段分配区域，不能推断实际位置或携号转网后的运营商。短号和非数字发件人不猜测城市。

在 Mac 连接已授权调试的一加和装有开发版 AirCall 的 iPhone，运行以下命令可将 ColorOS 已更新的两张地理表转换为 iPhone 本地索引。源文件与目标文件均校验，不读取联系人、通话记录或短信。重新启动应用后生效。系统后续更新号段库时需再次同步。厂商原始数据和私人索引均不进入仓库或分发安装包。

```sh
python3 -B ios/tools/phone_regions.py sync --android "$ANDROID_SERIAL" --iphone "$IOS_DEVICE"
```

包内公共索引固定到已校验的上游版本。需要重新生成时运行 `python3 -B ios/tools/phone_regions.py public`。日常构建与号码查询不依赖网络。
