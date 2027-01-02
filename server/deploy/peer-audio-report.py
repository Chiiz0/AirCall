#!/usr/bin/env python3
"""Read one CellBridge node's structured logs. Never print raw log fields."""
import argparse
from collections import Counter
import json
import subprocess
import sys


DIRECTIONS = {"android_to_ios": "安卓 → iPhone", "ios_to_android": "iPhone → 安卓"}
# Fixed vocabulary only: network errors and new reasons may contain addresses.
REASONS = {
    "probe success": "探测成功",
    "probe timeout": "探测超时",
    "warming up": "预热",
    "QUIC unavailable": "QUIC 不可用",
    "QUIC loss": "QUIC 丢包",
    "QUIC disconnected": "QUIC 断开",
    "QUIC connection failed": "QUIC 连接失败",
    "QUIC listen failed": "QUIC 监听失败",
    "QUIC media session rejected": "QUIC 媒体会话被拒绝",
    "no compatible QUIC offer": "对端未协商 QUIC",
    "UDP bind failed": "UDP 端口绑定失败",
    "verified IPv4 WSS required": "缺少已验证的 IPv4 WSS 连接",
    "media certificate unavailable": "媒体证书不可用",
    "other": "其他或未记录",
}
INTERVAL = ("duration_ms", "quic_ready_ms", "fallbacks", "probe_sent", "probe_received",
            "rtt_samples", "rtt_sum_ms", "rtt_max_ms", "rtt_p95_ms",
            "quic_packets_sent", "quic_packets_lost")
AUDIO = ("queued", "sent", "received", "dropped", "inject_errors", "write_errors", "max_queue_ms")
QUIC = ("quic_sent", "quic_received")
SEQUENCE = ("lost", "reordered", "late", "duplicates")


def valid(row, fields):
    if not isinstance(row, dict):
        return False
    for key in fields:
        value = row.get(key)
        if type(value) not in (int, float) or not 0 <= value < 2**64:
            return False
        if not key.endswith("_ms") and type(value) is not int:
            return False
    return True


def add(totals, row, fields, peaks=()):
    for key in fields:
        if key in peaks:
            totals[key] = max(totals[key], row[key])
        else:
            totals[key] += row[key]


def reduce_windows(windows):
    w = dict(windows)
    w["windows"] = windows["windows"]
    w["ready_pct"] = (round(100 * windows["quic_ready_ms"] / windows["duration_ms"], 3)
                      if windows["duration_ms"] else None)
    w["mean_rtt_ms"] = (round(windows["rtt_sum_ms"] / windows["rtt_samples"], 3)
                        if windows["rtt_samples"] else None)
    w["max_window_p95_ms"] = w.pop("rtt_p95_ms", None)
    if not windows["rtt_samples"]:
        w["max_window_p95_ms"] = w["rtt_max_ms"] = None
    return w


def include_window(totals, row):
    totals["windows"] += 1
    add(totals, row, INTERVAL, ("rtt_max_ms", "rtt_p95_ms"))


def aggregate(lines):
    windows, active = Counter(), Counter()
    changes = {"quic": Counter(), "wss": Counter()}
    calls = {d: Counter() for d in DIRECTIONS}
    summaries = invalid = 0
    for line in lines:
        try:
            row = json.loads(line)
        except (ValueError, RecursionError):
            continue  # journal banners, unrelated output or truncated records
        if not isinstance(row, dict):
            continue
        msg = row.get("msg")
        if msg == "Peer audio interval":
            if (not valid(row, INTERVAL) or row["duration_ms"] <= 0
                    or row["quic_ready_ms"] > row["duration_ms"]):
                invalid += 1
                continue
            include_window(windows, row)
            if row.get("active") is True:
                include_window(active, row)
        elif msg == "Peer audio path changed":
            path = row.get("transport")
            if path not in ("quic", "wss"):
                invalid += 1
                continue
            reason = row.get("reason")
            if not isinstance(reason, str) or reason not in REASONS:
                reason = "other"
            changes[path][reason] += 1
        elif msg == "Cross-node audio summary":
            summaries += 1
            for d, totals in calls.items():
                leg = row.get(d)
                if not valid(leg, AUDIO):
                    invalid += 1
                    continue
                totals["summaries"] += 1
                add(totals, leg, AUDIO, ("max_queue_ms",))
                # Older releases logged WSS counters without QUIC or sequence data.
                if valid(leg, QUIC):
                    totals["quic_summaries"] += 1
                    add(totals, leg, QUIC)
                if valid(leg.get("sequence"), SEQUENCE):
                    totals["sequence_summaries"] += 1
                    add(totals, leg["sequence"], SEQUENCE)

    return {"intervals": reduce_windows(windows), "active_intervals": reduce_windows(active),
            "changes": changes, "call_summaries": summaries,
            "directions": calls, "invalid_records_or_legs": invalid}


def duration(ms):
    minutes, seconds = divmod(ms / 1000, 60)
    hours, minutes = divmod(int(minutes), 60)
    return f"{hours:d}时{minutes:02d}分{seconds:06.3f}秒"


def display_windows(title, w):
    print(title)
    if w["windows"]:
        print(f"观测窗口 {w['windows']} 个，覆盖 {duration(w['duration_ms'])}，"
              f"QUIC 就绪 {duration(w['quic_ready_ms'])}（{w['ready_pct']}%），回退 {w['fallbacks']} 次")
        print("探测发出 {probe_sent}，收到回复 {probe_received}。"
              "QUIC 发包 {quic_packets_sent}，报告丢包 {quic_packets_lost}".format(**w))
        if w["rtt_samples"]:
            print("RTT 样本 {rtt_samples} 个，均值 {mean_rtt_ms} ms，"
                  "各窗口 P95 最高 {max_window_p95_ms} ms，峰值 {rtt_max_ms} ms".format(**w))
        else:
            print("无有效 RTT 样本。")
        if w["windows"] < 3 or w["rtt_samples"] < 100:
            print("探测样本较少，暂不据此判断长期表现。")
    else:
        print("未找到完整观测窗口，无法判断 QUIC 可用时长或 RTT。")


def display(report):
    display_windows("跨节点音频 · 全部观测时段", report["intervals"])
    display_windows("跨节点音频 · 通话时段", report["active_intervals"])
    for path, counts in report["changes"].items():
        reasons = "，".join(f"{REASONS[k]} {n}" for k, n in counts.most_common())
        print(f"切至 {path.upper()} 的事件共 {sum(counts.values())} 次" + (f"（{reasons}）" if reasons else ""))
    count = report["call_summaries"]
    print(f"跨节点通话结束汇总 {count} 条。进行中的通话和缺失结尾的通话不计入。")
    if not count:
        print("没有结束汇总，不能据此认定没有通话或没有丢包。")
    elif count < 5:
        print("结束汇总较少，通话指标仅供参考。")
    for d, t in report["directions"].items():
        if not t["summaries"]:
            continue
        print(f"{DIRECTIONS[d]}（本机 {t['summaries']} 条）")
        print("  入队 {queued}，发送 {sent}，接收 {received}，本地丢弃 {dropped}，"
              "写入错误 {write_errors}，注入错误 {inject_errors}，最长排队 {max_queue_ms} ms".format(**t))
        if t["quic_summaries"]:
            print("  QUIC 发送 {quic_sent}，接收 {quic_received}（{quic_summaries} 条含此统计）".format(**t))
        if t["sequence_summaries"]:
            print("  序号缺口 {lost}，乱序补回 {reordered}，迟到 {late}，重复 {duplicates}"
                  "（{sequence_summaries} 条含此统计）".format(**t))
    if report["invalid_records_or_legs"]:
        print("跳过无效记录或方向统计 {} 条。".format(report["invalid_records_or_legs"]))


def main():
    parser = argparse.ArgumentParser(description="读取单台 CellBridge 服务器的跨节点音频统计")
    parser.add_argument("--stdin", action="store_true", help="读取标准输入中的逐行 JSON")
    parser.add_argument("--since", help="journalctl 起点，默认 7 days ago")
    parser.add_argument("--until", help="journalctl 终点，默认当前时间")
    parser.add_argument("--json", action="store_true", help="输出聚合 JSON")
    args = parser.parse_args()
    if args.stdin and (args.since is not None or args.until is not None):
        parser.error("--stdin 模式请在输入端筛选时间")
    if args.stdin:
        result = aggregate(sys.stdin.buffer)
    else:
        cmd = ["journalctl", "--no-pager", "-u", "cellbridge-server",
               "--since", args.since or "7 days ago", "-o", "cat"]
        if args.until:
            cmd.extend(["--until", args.until])
        try:
            with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
                result = aggregate(proc.stdout)
            if proc.returncode:
                raise OSError
        except OSError:
            print("无法读取系统日志，请检查 journalctl、时间参数及读取权限。", file=sys.stderr)
            return 1
    if args.json:
        print(json.dumps(result, sort_keys=True))
    else:
        display(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
