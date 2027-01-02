# 用一个诊断编号复查一通电话

从 iPhone 的「最近通话」长按一条记录，打开「通话质量」中的「通话诊断」。点击复制 24 位诊断编号（Trace）。没有质量样本时仍能复制编号，有样本时可选择「导出脱敏样本（JSON）」。导出包含本机已保存的全部阶段及来源，不受图表筛选影响。

各端按原始通话 ID 的 UTF-8 字节计算 SHA-256，取前 12 字节的小写十六进制作为 `trace`。原始 ID 的大小写、字节序列保持不变。这个编号只用于关联，不能用于认证。时间与编号仍是敏感元数据。诊断导出不含原始通话 ID、电话号码、音频、短信、令牌、地址或 SDP。不要用系统日志、数据库或配对文件代替脱敏导出。

## 查两台中继

在**每台实际参与通话的节点**以服务用户执行。下面使用 systemd 的默认路径。容器中可将 `--data-dir` 改为 `/data`。第一条列出最近 20 通的编号、首末事件时间与条数。第二条按编号只读导出单通 JSONL。请把示例编号换成目标编号，分别保存为 `cn.jsonl` 和 `global.jsonl`。

```sh
umask 077
TRACE=ba7816bf8f01cfea414140de
sudo -u cellbridge /usr/local/bin/cellbridge-server diagnostics --data-dir /opt/cellbridge/data
sudo -u cellbridge /usr/local/bin/cellbridge-server diagnostics --data-dir /opt/cellbridge/data \
  --trace "$TRACE" > cn.jsonl
```

同一节点内完成的通话可能只有一份中继记录。跨节点控制同步也会在对端产生记录。只有出现相应的本地 ICE、RTP 和跨节点发送或接收计数，才能据此还原真实媒体路径。没有新建 HTTP 查询接口。

## 对齐手机和中继

安卓通过已授权的本机 ADB 读取[应用私有质量日志](../android/CALL_QUALITY.md)。仅在网关已允许 ADB root 时执行。用 `jq` 先筛出该编号，随后在仓库根目录运行[离线合并脚本](../server/deploy/merge-call-trace.py)。只需传入手头已有的文件，iPhone 使用 `.json`，其余使用 `.jsonl`。

```sh
umask 077
adb -d exec-out "su -c 'cat /data/user_de/0/com.cellbridge.agent/no_backup/call-quality/*.jsonl'" \
  | jq -c --arg trace "$TRACE" 'select(.trace == $trace)' > android.jsonl
python3 server/deploy/merge-call-trace.py --trace "$TRACE" \
  cn.jsonl global.jsonl android.jsonl iphone.json > merged.jsonl
```

合并结果按 Unix 毫秒排序。iPhone 文件使用手机本地事件、采样或收到消息的时间，合并后顶层 `source=ios`，原始来源在 `data.source`。两台中继和两台手机可能有时钟偏差。不要直接相减估算单向延迟，也不要累加重复观测的计数。可用接通、保持、挂断等阶段及同端单调时间间隔对齐。缺失值表示未测到，实测零值单独保留。

### 排查免提切换后的延迟

1. 先找 iPhone 的 `ios_audio`，以 `route_at_ms` 为事件时间。`route_event` 的 1–4 分别表示请求、执行成功、无需重复执行、失败，5–9 分别表示路由变化、格式变化、激活、中断开始、中断结束。对照请求与实际扬声器状态、采样率和 I/O 缓冲时长。`route_apply_ms` 包含等待 WebRTC 配置锁和执行路由操作的耗时，不能据此确定静音时长。
2. 同端 `ios` 样本用 `stats_at_ms` 标记回调时间，`main_delay_ms` 记录主线程等待。比较 `capture_ms` 与 `stats_window_ms` 前先看静音状态，采集统计缺失时不要推断断流。
3. 中继 `media_summary` 中，`max_rtp_gap` 是最大到包间隔，`max_rtp_lag` 是相对滞后峰值，`max_rtp_lag_step` 是单次最大增量。分别看会话偏移 `at_ms`、`gap_ms`、`rtp_advance_ms` 和序号变化。后两项使用各自的基线，`lag_after_1s_ms` 是至少一秒后按同一基线复测的结果，-1 表示无可比样本。长期时钟漂移也会抬高峰值。
4. 再对齐安卓的目标缓冲、实际等待、掩蔽、丢弃和蜂窝写入情况。目标回落只反映自适应算法的变化，实际恢复要看输出样本。

| 待排查的问题 | 优先检查 |
| --- | --- |
| 来电、外呼或挂断异常 | `inbound_start`、`outbound_start`、`media_setup`、`dial_dispatch`、`signal_peer`、`call_state` 和 `dial_rejected`。队列接收拨号指令后仍要看实际通话状态。来电另看 `voip_route`、`voip_push`，submitted 只表示推送调用返回成功。 |
| 手机到本地中继 | `leg_state`、`rtc_sdp`、`ice_restart`、`ice_pair`、`media_summary`。服务端所见 `remote_type=relay` 是客户端经 TURN 的证据，另看手机实际选中路径。首末包为会话内偏移，-1 表示未收包。未选路或占位端的写入单计，写成功不能证明终端已播放。 |
| 国内与香港之间 | `peer_control`、`peer_path`、`peer_interval` 及 `peer_audio` 的两个方向。结合 QUIC 实发实收、序号缺口、乱序、过期和断线丢弃。手机的 udp 标签不能单独确认 QUIC。最后的 `quic` 布尔值仅表示结算时可用性。短通话可能没有完整探测窗口。长期趋势见[周期评估](peer-audio-report.md)。 |
| 安卓上行短缺或接听方卡顿 | 对齐中继 `android_quality`、`relay_android_quality`、`relay_ios_quality`，iPhone 的丢包、隐藏率与缓冲，以及安卓的 `tx.window`、阶段切换和 `call.end`。对比回调、供帧、写入最大间隔和真实蜂窝 AudioTrack 欠载增量。不能从欠载次数或单次间隔直接推断对方听到的静音时长。 |

### 区分音频设备停顿和媒体时钟停顿

iPhone 在系统激活且通话需要音频时使用 VoiceProcessingIO，硬件与 WebRTC 之间有两个有界队列。媒体线程按 48 kHz 单声道、每 10 ms 480 个样本收发。听筒转免提时，若检测到近期人声，最多等 160 ms 寻找停顿。关闭免提不等待。整机中断、保持和挂断时停用此通路。音频队列只驻留内存，诊断仅保留下列数字。

- **麦克风**。切换时缺少的硬件样本用静音补齐，不能恢复原声。此时 `capture_ms` 包括送进 WebRTC 的静音。用 `mic_samples` 看真实输入，`mic_fill_samples` 看补零，`mic_discard_samples` 看过期或过量输入，`mic_gap_ms` 看相邻硬件回调的最大间隔。主动静音时不把禁麦时间算作硬件短缺。
- **播放**。WebRTC 接收等待之外还需看 `speaker_queue_peak_samples` 和 `speaker_gap_ms`。恢复时优先缩短静音，语音用波形匹配和重叠相加逐步追帧。`speaker_compressed_samples` 计追帧，`speaker_starved_samples` 计播放缺数，`speaker_discard_samples` 计长时间阻塞溢出。不要只凭 NetEq 低等待判断声音已播出。
- **时钟**。查看 `audio_tick_gap_ms`、`audio_io_errors`、`audio_io_status` 和 `audio_io_restarts`。样本计数除以 48 得毫秒。间隔和排队取本窗口峰值，其余计数自上次读取后结算。首个窗口可能包含设备启动。首次启动、路由变化的硬件缺口和本机线程调度延迟要分别判断。
- **中继**。每个媒体方向的 `long_rtp_gaps` 统计同一流中连续、顺序到达、序号加一且间隔至少 120 ms 的包。到包间隔减媒体推进量的绝对值不超过 40 ms 记入 `aligned_count`，差值至少 100 ms 记入 `lag_count`，其余计入 `other_count`。保留首次和最近两次位置。间隔可能来自静音省包或网络变化，必须结合手机样本。中继保持原始 RTP 时间戳。

在仓库根目录用以下命令复现合成波形和音频时钟测试，无需访问麦克风、设备或中继。

```sh
build_dir=$(mktemp -d)
for test in SpeechCatchUp AudioTimeline; do
  clang++ -O2 -std=c++17 -pthread "ios/tools/${test}Tests.cpp" -o "$build_dir/$test" && "$build_dir/$test"
done
```

## 保留与失效边界

- 每台中继在数据目录的 `diagnostics/calls.sqlite` 单独存储，目录 0700，文件 0600。默认 7 天、每台最多 72,000 条事件，启动及每小时清理过期行，写入时控制总量。通过 `--diagnostic-days` 或 `CELLBRIDGE_DIAGNOSTIC_DAYS` 设置 1–365 天，0 会停止采集和定时清理，已有记录不会因此删除。系统日志保留周期由主机另外配置。
- 安卓保留最近 168 个 UTC 小时桶，合计上限 8 MiB。iPhone 沿用本机最多 72,000 个质量样本的窗口，淘汰通话历史时也会清理相应样本。各端不会自动汇集诊断文件，已有通话质量消息仍沿原信令路径传递。新事件无法追补，导出的副本需单独管理。
- 写入异步进行。容量上限、系统杀进程、磁盘故障或队列拥塞都可能造成缺口。中继的 `/healthz` 暴露 `call_diagnostics_enabled`，开启后还提供进程启动以来的 `call_diagnostics_dropped` 与 `call_diagnostics_errors`。存储不可用时通话继续，不能把日志空白当作链路无异常。
