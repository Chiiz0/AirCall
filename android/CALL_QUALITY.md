# Android 本地通话质量日志

网关在设备加密存储的 `noBackupFilesDir/call-quality/` 下写入 UTF-8 JSONL。主用户通常对应 `/data/user_de/0/com.cellbridge.agent/no_backup/call-quality/`。网关重启后可读取已写完的记录，应用卸载或清除数据会删除日志。应用不上传这些文件。

仅在已获授权且 ADB 可使用 root 的设备上，以下命令可在电脑上汇总主用户的记录。它只读取文件，要求电脑已安装 `jq`。

```sh
adb exec-out "su -c 'cat /data/user_de/0/com.cellbridge.agent/no_backup/call-quality/*.jsonl'" \
  | jq -Rsc 'split("\n") | map(fromjson?) | sort_by(.ts_ms)[]'
```

每条记录的 `ts_ms` 为 Unix 毫秒，`source` 为 `android`。`trace` 取原通话 ID 的 UTF-8 字节做 SHA-256，取摘要前 12 字节，以 24 个小写十六进制字符表示。可以用它对齐同一通话的服务端和客户端记录。文件中不写入原始 ID、电话号码、音频、短信、地址、候选详情、SDP 或凭证。时间和关联键仍属于敏感元数据。

| 事件 | 读法 |
| --- | --- |
| `call.start`、`sink.attached` | 建立媒体会话、关联远端音轨 |
| `ice.state`、`ice.restart` | ICE 连接状态及重启请求 |
| `call.quality` | 与原有质量上报对应的数值、阶段及白名单传输类型。缺失字段表示未观测到 |
| `tx.window` | 在常规统计采样时结算蜂窝上行窗口 |
| `call.active`、`call.held`、`call.end` | 接通或恢复、保持、结束时结算上一个窗口。极短通话也要看最后一条 |

`call.start.neteq_history_ms` 记录本次构建的 NetEq 到包历史窗口。默认 500 ms，保留自适应目标、原有包容量和快速加速。可在构建时加 `-PnetEqHistoryMs=2000` 恢复原窗口对照。该值不限制最大播放延迟。接通后的前 20 个样本保持约一秒一次，即使此前已长时间振铃。

当收包计数从 0 变为正数，`first_media_window=true` 标出首包所在窗口。此时及首包之前的静音播放可能已累计掩蔽，故不将该比例计为通话损伤。`concealed_samples_delta` 和 `total_samples_delta` 保留可计算的原始增量。开始收包之后，即使某个窗口没有新包，仍然统计掩蔽。

`phase` 表示事件发生时的状态。`stage` 按统计窗口起点区分接通前 `before_active`、接通或恢复后前 3 秒 `startup`、持续通话 `active` 和保持中 `held`。窗口可能跨过 3 秒边界。`window_ms` 是窗口长度，`active_ms` 是窗口结束时本次连续接通时长。

- `tx_underruns` 读取实际蜂窝 TX AudioTrack 的欠载次数，`tx_underrun_delta` 为窗口增量，无法确定时省略。接通前已播放的轨道以接通前读数为基线，新开的轨道从零计算。`tx_track_epoch` 随观测到的轨道替换递增，`tx_rate_hz` 取该轨道实际采样率。两次采样之间已退役的旧轨道末段可能漏计。
- `sink_gap_max_ms` 是远端有效 PCM 回调的最大相邻间隔，`tx_feed_gap_max_ms` 是提交完整 20 ms 帧的最大相邻间隔，`tx_write_gap_max_ms` 是成功写入完成的最大相邻间隔。对应次数见 `sink_callbacks`、`tx_frames` 和 `tx_writes`。没有相邻观测时省略间隔。跨普通采样窗口的间隔计入后一个窗口，保持再恢复会重新计时。
- `tx_no_tap_ms` 按有效回调的样本数计算已接通但没有可用 TX 时被拒收的 PCM 时长。供帧间隔、写入间隔及欠载次数均不能直接换算为用户听到的静音时长。
- 结算 TX 窗口时保留最近一次音频巡检决策。按 `route_decision_at_ms` 去重，同一时间的重复行只算一次。参考 `route_quiet_frames`（连续近零的 20 ms 帧数）、`route_telephony`（接通后是否验证了电话路由）和 `route_client_silenced`（系统是否将录音客户端静音，未知时省略）。`route_decision` 为 1 表示保留当前音轨等待首句，2 表示重开下行，3 表示只直绑下行，4–9 依次表示持续静音、读取错误、读取停顿、上行失败、早期媒体缺失、下行重开失败引发的整路恢复。结合 `tx_track_epoch` 确认上行音轨是否实际替换。一个窗口内有多次决策时只保留最后一次。

PHB110 自动来电在模式 5 下已确认电话路由、系统未明确静音时，首句前连续静音约 2 秒才尝试单独直绑下行，上行继续供帧。之后约 1 秒仍持续静音才切换整路。读写故障另行恢复。外呼、其他机型及手动选择保持原策略。

按 UTC 小时和 128 KiB 分片，保留最近 168 个小时桶，总计最多 8 MiB，先清除较旧分片。写入、启动和服务运行期间的每小时维护都会检查留存。进程停运期间的到期清理在下一次启动时补做。所有文件操作在独立串行线程上执行。最多排队 128 次操作，队满、存储失败或进程被终止时可能缺少记录。
