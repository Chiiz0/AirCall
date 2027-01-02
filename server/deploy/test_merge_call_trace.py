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
