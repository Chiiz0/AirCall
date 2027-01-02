"""Offline CLI tests: python3 server/deploy/test_merge_call_trace.py"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("merge-call-trace.py")
TRACE = "ba7816bf8f01cfea414140de"
OTHER = "a" * 24
ANDROID = {"ts_ms": 99, "trace": TRACE, "source": "android", "event": "tx.window",
           "stage": "startup", "tx_underrun_delta": 0}
RELAY = {"ts_ms": 101, "trace": TRACE, "source": "relay", "region": "cn", "event": "peer_audio",
         "data": {"quic": True, "android_to_ios": {"sent": 123, "sequence": {"lost": 2}}}}


class MergeTests(unittest.TestCase):
    def merge(self, *exports, trace=TRACE):
        with tempfile.TemporaryDirectory() as directory:
            files = []
            for index, obj in enumerate(exports):
                path = Path(directory) / f"private-{index}"
                if isinstance(obj, dict):
                    path = path.with_suffix(".json")
                    path.write_text(json.dumps(obj, indent=2), encoding="utf-8")
                else:
                    path = path.with_suffix(".jsonl")
                    path.write_text(obj if isinstance(obj, str) else
                                    "\n".join(map(json.dumps, obj)), encoding="utf-8")
                files.append(path)
            return subprocess.run([sys.executable, SCRIPT, "--trace", trace, *files],
                                  capture_output=True, text=True, check=False)

    def test_four_inputs_filter_sort_and_preserve_leg(self):
        ios = {"trace": TRACE, "samples": [
            {"sampled_at_ms": 100, "source": "relay_ios", "transport": "udp"},
            {"sampled_at_ms": 100, "source": "ios", "transport": "host/udp->relay/udp",
             "phase": "active", "packets_lost": -1, "concealment_pct": 1.5}]}
        global_event = dict(RELAY, region="global", ts_ms=9, event="shutdown", data=None)
        run = self.merge([RELAY], [global_event, dict(RELAY, trace=OTHER)],
                         [dict(ANDROID, trace=OTHER), ANDROID], ios, dict(ios, trace=OTHER))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn(OTHER, run.stdout + run.stderr)
        rows = list(map(json.loads, run.stdout.splitlines()))
        self.assertEqual([r["ts_ms"] for r in rows], [9, 99, 100, 100, 101])
        self.assertEqual([r["source"] for r in rows], ["relay", "android", "ios", "ios", "relay"])
        self.assertEqual(rows[0], global_event)
        self.assertEqual(rows[-1], RELAY)
        self.assertEqual(rows[1]["data"], {"stage": "startup", "tx_underrun_delta": 0})
        self.assertEqual(rows[2]["data"]["source"], "relay_ios")
        self.assertEqual(rows[3]["data"]["packets_lost"], -1)
        self.assertEqual(rows[3]["event"], "call.quality")

    def test_local_route_and_capture_timing_preserve_simultaneous_events(self):
        route = {"source": "ios_audio", "sampled_at_ms": 104, "route_at_ms": 98,
                 "route_event": 5, "route_reason": 4, "speaker_active": False}
        stats = {"source": "ios", "sampled_at_ms": 102, "stats_at_ms": 102,
                 "capture_ms": 0, "main_delay_ms": 250}
        doc = {"trace": TRACE, "samples": [stats, route, dict(route, sampled_at_ms=105, route_event=6)]}
        relay = dict(RELAY, event="media_summary", data={"ios": {
            "max_rtp_lag": {"at_ms": 7000, "lag_ms": 340, "lag_after_1s_ms": -1},
            "max_rtp_lag_step": {"step_ms": 321, "in_order": True}}})
        run = self.merge(doc, [relay])
        self.assertEqual(run.returncode, 0, run.stderr)
        rows = list(map(json.loads, run.stdout.splitlines()))
        self.assertEqual([r["ts_ms"] for r in rows], [98, 98, 101, 102])
        self.assertEqual([r["event"] for r in rows[:2]], ["audio.route"] * 2)
        self.assertEqual([r["data"]["route_event"] for r in rows[:2]], [5, 6])
        self.assertIs(rows[0]["data"]["speaker_active"], False)
        self.assertEqual(rows[2], relay)
        self.assertEqual(rows[3]["data"]["capture_ms"], 0)

    def test_single_input(self):
        journal = [
            dict(RELAY, event="signal_peer", data={"role": "ios", "connected": False}),
            dict(RELAY, event="peer_path", data={"transport": "wss", "reason": "probe timeout"}),
            dict(RELAY, event="peer_interval", data={"state": "ready", "reason": "", "new_metric": 0}),
        ]
        self.assertEqual(list(map(json.loads, self.merge(journal).stdout.splitlines())), journal)
        self.assertEqual(json.loads(self.merge([ANDROID]).stdout)["trace"], TRACE)
        ios = {"trace": TRACE, "samples": [{"sampled_at_ms": 1, "source": "relay_android"}]}
        self.assertEqual(json.loads(self.merge(ios).stdout)["data"], {"source": "relay_android"})

    def test_fail_closed_no_echo_or_partial_output(self):
        invalid = [
            {"trace": TRACE, "samples": [{"source": "ios_audio", "sampled_at_ms": 11,
                                          "route_event": 5, "device_name": "private"}]},
            "private malformed line", '{"trace":"' + OTHER + '",' + json.dumps(ANDROID)[1:],
            [dict(ANDROID, ts_ms=True)], [dict(ANDROID, rtt_ms=float("nan"))],
            [dict(ANDROID, call_id="private")], [dict(ANDROID, transport="host/udp->192.0.2.1")],
            [dict(RELAY, data={"android": {"trace": OTHER}})], [dict(RELAY, event="private")],
            {"trace": TRACE, "samples": [{"source": "ios", "sampled_at_ms": 9, "trace": OTHER}]},
        ]
        for bad in invalid:
            with self.subTest(bad=bad):
                run = self.merge([RELAY], bad)
                self.assertNotEqual(run.returncode, 0)
                self.assertEqual(run.stdout, "")
                self.assertEqual(run.stderr, "Invalid or unreadable diagnostic export at input 2.\n")
        for trace in [TRACE.upper(), "private", TRACE[:-1], OTHER]:
            run = self.merge([RELAY], trace=trace)
            self.assertNotEqual(run.returncode, 0)
            self.assertEqual(run.stdout, "")
            self.assertNotIn(trace, run.stderr)


if __name__ == "__main__":
    unittest.main()
