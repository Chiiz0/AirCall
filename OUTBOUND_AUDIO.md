# iPhone 呼出时的回铃与通话音频

一加 11（PHB110，Android 16）与 iPhone（CallKit）分别做了自动客服和普通电话实测。两种电话在这台手机的通话重定向模式下表现不同。最终普通通话使用蜂窝设备直连，iPhone 端可以听清对方。分室复测时对方确认没有回声，随后两部手机放在一起复测也正常。

## 一通电话经过哪些代码

| 阶段 | 处理逻辑 | 代码入口 |
| --- | --- | --- |
| 发起 | 选定 SIM，创建唯一的通话 ID，向系统申请呼出。系统确认启动后生成 WebRTC offer，复查通话仍有效再发送 `call.dial`。双击、取消后到达的回调和离线队列中的过期呼叫都要拦截。 | [BridgeAppState](ios/CellBridgeApp/Signaling/BridgeAppState.swift) · [CallUIManager](ios/CellBridgeApp/CallEngine/CallUIManager.swift) · [BridgeWebSocketClient](ios/CellBridgeApp/Signaling/BridgeWebSocketClient.swift) |
| 系统音频 | 启动时关闭 WebRTC 自动音频。只有当前 CallKit 或 LiveCommunicationKit 适配器的 `didActivate` 才能打开音频，`didDeactivate` 立即关闭。蜂窝侧的接通事件与这两个回调独立。 | [ManualAudioSessionController](ios/CellBridgeApp/RTC/ManualAudioSessionController.swift) |
| 中继 | Go 为两端分别协商 SDP 和 ICE，给 iPhone 返回 answer，给一加发送网关侧 offer。跨节点时，网关所在节点创建自己的 offer。Pion 从接收轨道读取 Opus RTP 并转发，无需等待蜂窝接通。 | [handleCallDial](server/internal/signaling/hub.go) · [handlePeerCallDial](server/internal/signaling/federation.go) · [pumpRTP](server/internal/media/bridge.go) |
| 拨号 | 网关检查已有通话和媒体配置，建立 WebRTC 会话，预先启动数字音频和系统提示音路由，最后才执行 `TelecomManager.placeCall`。指定 SIM 不可用时不改拨另一张卡。 | [BridgeForegroundService](android/app/src/main/java/com/cellbridge/agent/service/BridgeForegroundService.kt) · [DualSimTelecomController](android/app/src/main/java/com/cellbridge/agent/telecom/DualSimTelecomController.kt) |
| 等待接通 | Telecom 的 `STATE_DIALING` 映射为 `ALERTING`。有运营商早期媒体就转发原音。连续 20 帧约 400 ms 静音时，网关生成 450 Hz、响 1 秒停 4 秒的提示音，只送入 WebRTC。独立的安卓系统提示音进入不外放的虚拟设备。 | [AdaptiveCallAudioEngine](android/app/src/main/java/com/cellbridge/agent/audio/AdaptiveCallAudioEngine.kt) · [TelecomRingbackRoute](android/app/src/main/java/com/cellbridge/agent/audio/TelecomRingbackRoute.kt) |
| 接通 | `STATE_ACTIVE` 停止合成回铃、释放提示音路由并复核数字通话路由。用原始蜂窝下行帧判断有无信号。iOS 更新接通时间并保持当前静音状态。 | [CallRedirectAudioStrategy](android/app/src/main/java/com/cellbridge/agent/audio/CallRedirectAudioStrategy.kt) · [DownlinkHealth](android/app/src/main/java/com/cellbridge/agent/audio/DownlinkHealth.kt) |
| 挂断 | Telecom 回调和远程控制在同一队列执行。按通话 ID 结束对应的媒体、音频模式和唤醒锁。远程挂断早于 `onCallAdded` 时记录取消请求，待系统添加对应通话后执行。忽略无归属的旧通话恢复事件。 | [BridgeInCallService](android/app/src/main/java/com/cellbridge/agent/telecom/BridgeInCallService.kt) · [SignalingClient](android/app/src/main/java/com/cellbridge/agent/signaling/SignalingClient.kt) |

### 两个方向的媒体

- **对方到 iPhone**　蜂窝 RX → `VOICE_DOWNLINK` → 单声道 PCM16，每帧 20 ms → 必要时重采样到 48 kHz → 每帧拆成两个 10 ms 块，交给 Android WebRTC 的 JNI 录音入口 → Opus RTP → Go → iPhone 解码及系统听筒、扬声器或蓝牙输出。
- **iPhone 到对方**　iPhone 麦克风 → Opus RTP → Go → Android 的 `AudioTrackSink` → 混成单声道并适配采样率 → 拼成 20 ms 帧 → 独立线程写入蜂窝 TX。一加的默认 WebRTC 扬声器和麦克风保持静音，默认录音线程启动后再脱离实体麦克风。

对应实现见 [Android WebRtcBridgeEngine](android/app/src/main/java/com/cellbridge/agent/rtc/WebRtcBridgeEngine.kt) 和 [iOS WebRTCClient](ios/CellBridgeApp/RTC/WebRTCClient.swift)。

## 现场故障与修复依据

1. **一加响回铃。** 修复前有一次约 2.95 秒的 `START_RINGBACK` 到 `STOP_RINGBACK`，随后接通。系统 UID 1000 创建的 ToneGenerator 走 `STREAM_DTMF`，实际设备为物理扬声器。该机通话期间把音量写到 0 仍会回到最低档 1。新策略在拨号前只匹配系统 UID 和 `USAGE_VOICE_COMMUNICATION_SIGNALLING`，重定向到 `REMOTE_SUBMIX`，不改用户的 DTMF 音量。注册失败会记录警告，其他 ROM 仍需分别验证。
2. **接通后读到静音。** 原机曾出现 RX 路由正常、读取帧数增长、接通后没有有效信号。Telecom 也会在拨号时将模式改回 `MODE_IN_CALL`。修复了模式恢复任务等待同一工作线程回调的问题，并分别检查 RX 和 TX。只统计接通后的原始下行。实测该机在模式 5 下能收到 10000 的语音，普通通话却可连续输出全零。切回 Telecom 管理的 `MODE_IN_CALL` 并直连 `TYPE_TELEPHONY` 后，同一通电话的独立下行恢复。测试只能定位到这两种路由的差异，没有证据证明某种特定运营商编码是原因。
   - PHB110 自动模式下，若拨号等待期间连续 100 帧（约 2 秒）没有运营商音频，提前切到直连。若在切换前已快速接通，首次有效信号前连续 50 帧接近全零也会触发直连。每 500 ms 检查一次。切换前先静音物理话筒及通话输出，监听系统音量重设，挂断后释放自己施加的静音。
   - 其他型号默认保留重定向。接通后 75 帧持续静音先尝试按 16 kHz 重开独立下行，再过 75 帧尝试单独直绑 RX，仍连续静音 200 帧才尝试整条链路直连。有效语音后的正常停顿且路由有效时不切换。手动指定的策略不自动切到另一种策略。
   - 旧版曾在接通约 3.5 秒后尝试 `VOICE_CALL`。它会混入 iPhone 注入的上行，让本人的说话声被误判为下行恢复。实时桥接现已排除混合音源，仅独立 Phase 0 探测允许尝试。
3. **WebRTC 启动卡住。** 一次未到蜂窝拨号的尝试中，线程栈显示持有状态锁的线程在 `setEnabled` 等待 WebRTC，SDP 回调也在等状态锁。现在在锁内取得轨道引用，锁外执行 JNI 调用，轨道启停和销毁单独串行。
4. **接通后断流。** 修复过程中的两通手测，iPhone 收包数分别停在 47 和 46，第一通的丢包补偿样本从 960 增至 307927。一加原始下行和 JNI 注入仍在增长。缺少当时的中继逐跳统计，无法确定具体丢包点。现在通话期间暂停后台择优切换节点，重连优先原节点。iOS 每 2 秒采样，已收过包且处于播放状态时，若约 4 秒没有新包且补偿持续增加，尝试对原会话重协商 ICE。保持、协商未完成或 8 秒冷却期间不会重复触发。
5. **残留通话恢复出声。** 手测曾出现旧通话被保持，后一通挂断后旧通话重新激活，此时网关 `adm=false`、`jni10ms=0`。当前网关只有一套数字音频设备，已有活跃或保持通话时拒绝新呼出。延迟到达的旧状态、SDP、挂断和异步关闭操作都必须匹配当前会话。这个保护不会主动挂断用户在一加上独立发起的电话。

## 2027-01-01 真机复测

### 自动客服验证（提前切换改动前）

时间按一加日志。iPhone 同一进程通过中国电信 SIM 2 连续拨打 10000，测试期间 iPhone 麦克风静音。第一通结束后，电脑确认双卡空闲且音频模式恢复才允许第二通。

| 指标 | 第一通 | 第二通 |
| --- | ---: | ---: |
| 接通 → 挂断 | 10:46:43.269 → 10:46:53.459 | 10:47:07.579 → 10:47:18.241 |
| 接通时长 | 10.190 秒 | 10.662 秒 |
| iPhone 最后一次采样的接收包数 | 352 | 307 |
| iPhone 累计解码能量 | 0.981 | 1.281 |
| 补偿样本数，初期后未再增长 | 960 | 1280 |
| 系统提示音轨 → 输出线程 → 目标 | 442 → 285 → 虚拟设备 438 | 472 → 301 → 虚拟设备 468 |

两次均有 `didActivate`、ICE 连接、持续的原始下行和发包，以及挂断后的 `didDeactivate`。用户确认两次 iPhone 均有客服声音，一加没响。日志只取聚合指标，接收包数是最后一次周期采样的下限。

10000 直接接通，未触发长时间的系统回铃。在不拨号的独立测试中，临时包只把匹配 UID 改为测试进程自身，使用系统 `TONE_SUP_RINGTONE`。输出线程 309 指向虚拟设备，读到 92160 帧、峰值 148，证明提示音信号进入了该设备。测试后已恢复常规包。以下另列普通通话的实际回铃与真人验证。未测试蓝牙和其他机型。

### 普通电话的对照验证

- 10:50 的普通电话有 7.322 秒真实回铃。系统 ToneGenerator 音轨 525 实际进入 `STATE_ACTIVE`，输出线程 325 对应 `AUDIO_DEVICE_OUT_REMOTE_SUBMIX`，没有走物理扬声器。接通后 48 kHz 独立下行静音，换成混合源后，用户只听到了自己的回声，对方能听到用户。
- 10:53 的同类电话取消混合源并取消模式 5 下的重复音量静音。接通后的 48 kHz、16 kHz 及单独直绑 RX 都未恢复声音。10:54:00.560 释放模式 5，10:54:00.829 同时直绑蜂窝 RX 和 TX，10:54:01.268 收到首个有效下行帧。iPhone 的解码能量从 0.024 升至 0.324，用户确认后半段双向正常且无回声。用户也报告一加短暂出声。记录显示系统模式恢复早于静音约 230 ms，因此后续修复把静音提前到释放模式之前。

- 10:56 安装提前切换版后，10:56:38.172 先对通话输出执行静音，10:56:39.212 释放模式 5，10:56:39.428 完成直连。系统实际回铃从 10:56:39.203 到 10:56:43.190，音轨 659 经线程 373 进入虚拟设备 640。10:56:43.261 接通，10:56:44.532 观测到独立下行的首个有效帧，约 1.27 秒。采样期内 iPhone 收到至少 527 个 RTP 包，累计解码能量从约 0.017 增至 0.580，期间一加保持 `VOICE_DOWNLINK`。接通前路由切换有短暂收包间隙，接通后补偿计数保持不变。该通持续 36.784 秒，用户明确确认 iPhone 侧声音清晰。
- 对方报告开头能听到回声，稍后消失。这个现象与此前 iPhone 端的数字混音回声方向相反。iPhone 在接通前已使用免提，一加在 10:56:43.282 被 Telecom 恢复通话音量，10:56:43.687 才重新静音。该时间差不等同于实际播放了 405 ms 的声音。为了缩小风险窗口，接通时先检查物理输出和麦克风静音，再释放临时回铃策略，并在接通后的约 600 ms 内每 20 ms 复核。校验限定在当前音频设备实例，停止后不能重新打开保护。

- 10:59 最终版先于 10:59:42.636 静音，再于 10:59:43.805 建立直连，比接通早约 5.1 秒。10:59:45.248 至 10:59:48.833 系统实际回铃，音轨 704 指向虚拟设备 683。10:59:48.920 接通，系统于 10:59:48.944 恢复通话音量，网关于 10:59:49.180 请求重新静音，系统于 10:59:49.238 完成。首个有效独立下行帧出现在 10:59:50.002。10:59:59.773 挂断，双卡均空闲，音频模式恢复为 `MODE_NORMAL`，临时策略已释放，通话音量已解除静音。
- **听感与边界**　接通静音保护版先在不同房间复测，随后用户在一加旁边再次通话，均反馈正常、没有回声。同室测试表明正常通话无需把两台手机分开。仅凭这些测试无法将此前的短暂回声归因于物理距离。最后的静音保护改动后未再自动拨打 10000。

## 真机验证版之后的可靠性改动

上述听感反馈对应 `a606151`。下列改动通过自动化及本机环回验证，未重新拨打真实电话，也未更新线上中继。

- **呼叫归属**　单节点和双节点都在分配媒体前登记呼叫，校验双向音频协商。中继在进程内保留 120 秒结束记录，安卓在服务内保留最近 128 个结束 ID。拨号、接听、保持、按键、挂断和迟到的系统回调按 ID 匹配。进程重启后不保留这些记录。
- **弱网恢复**　iOS 在尚未收到应答时先等待约 4 秒，再以 8、16、32 秒的间隔重发当前 SDP，间隔上限为 32 秒。收到有效应答、切换协商或结束通话后停止重发旧版本。重发只使用 `rtc.sdp`，不会重新请求蜂窝拨号。离线队列按会话保留最新协商，挂断和拒接优先。
- **音频连续性**　独立下行遇到失效的录音器、连续 50 次读取失败或约 2.5 秒没有完整帧时，重开直连 RX，保留 TX 和物理静音保护。全零的完整帧仍代表接口正常工作。通话或音频设备更换后丢弃旧的半帧和排队写入，JNI 注入也检查原始录音实例。
- **上行降采样**　48 kHz 直通不加滤波。送往 32、16、8 kHz 蜂窝上行时连续低通滤波，滤波器延迟最多 1.5 ms。合成信号测试要求 1 kHz 和 3 kHz 的幅度误差分别不超过 1% 和 2%，每档选取一个超过目标奈奎斯特频率的测试音，残余幅度小于输入的 1%。这些数值只描述滤波器。
- **固定中继**　本机使用两个环回地址和独立测试凭据。固定主、备用两组各冷启动一次并强制断开两次。每组仅选中节点有 3 次 WebSocket 连接，另一个节点无连接，两组均无健康探测。自动模式对照共 4 次健康探测。未覆盖真机跨网或公网 TLS 链路。

## 再次出现无声时的检查顺序

| 观察点 | 判读 |
| --- | --- |
| 一加的 `TelecomRingbackRoute` 和系统 `media.metrics` | 对照信令音轨的线程和实际输出设备，检查是否仍指向物理扬声器。 |
| `Connected raw RX signal` | 接通后应增长。只有 `Bridge rx20ms` 增长可能仍是静音或接通前的合成回铃。 |
| `adm=true`、`jni10ms` 和 `RTP outbound` | 依次核对录音入口、注入数量、实际编码发包。只看 ICE 连接状态无法判断音频。 |
| iOS 的 `AirCallAudio inbound` | 对照收包、`concealedSamples`、`totalAudioEnergy` 和 `didActivate` 的输出设备。若一加持续发包且 iPhone 收包停滞，继续比较中继两条链路及跨节点转发计数。 |
| 挂断后 | 两张卡应为空闲，音频模式恢复，临时路由消失。确认没有旧通话进入 `HOLDING` 后又恢复。 |

自动化回归覆盖 [原始音频静音恢复](android/app/src/test/java/com/cellbridge/agent/DownlinkHealthTest.kt)、[iOS 断流检测](ios/CoreTests/Tests/CellBridgeCoreTests/InboundAudioWatchdogTests.swift) 和 [双节点接通前后双向转发、挂断清理](server/internal/signaling/federation_test.go)。本地中继测试使用独立的环回端口，未改变线上服务。
