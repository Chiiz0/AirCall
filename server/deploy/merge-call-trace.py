#!/usr/bin/env python3
"""Merge sanitized CellBridge JSONL journals and iPhone JSON exports by Unix ms."""
import argparse
import json
from pathlib import Path
import re
import sys


TRACE = re.compile(r"[0-9a-f]{24}")
RELAY = set("""
    inbound_start outbound_start media_setup dial_dispatch call_state dial_rejected shield_intercept shutdown
    leg_state ice_pair ice_restart ice_add_failed rtc_sdp media_summary signal_peer
    voip_route voip_push peer_control peer_path peer_interval peer_audio history_write_failed
    android_quality relay_android_quality relay_ios_quality
""".split())
ANDROID = set("""
    call.start call.active call.held call.end ice.state ice.restart sink.attached call.quality tx.window
""".split())
SOURCES = {"ios", "ios_audio", "android", "relay_ios", "relay_android"}
ENDPOINT = r"(?:(?:host|srflx|prflx|relay|unknown)/)?(?:udp|tcp|unknown)"
PATH = re.compile(rf"quic|wss|{ENDPOINT}(?:->{ENDPOINT})?")
# New numeric measurements may pass through. Only known enum text is safe to emit.
LABELS = set("""
    inbound outbound ios ios_audio android relay_ios relay_android host srflx prflx relay udp tcp unknown
    dialing ringing active held ended before_active startup new checking connecting connected
    completed failed disconnected closed ready degraded disabled unavailable negotiating
    unsupported warming lookup_failed no_target queued submitted
    SDP_TYPE_UNSPECIFIED SDP_TYPE_OFFER SDP_TYPE_PRANSWER SDP_TYPE_ANSWER SDP_TYPE_ROLLBACK
    CALL_STATE_UNSPECIFIED CALL_STATE_IDLE CALL_STATE_PARKING_FOR_IOS CALL_STATE_IOS_RINGING
    CALL_STATE_DIALING CALL_STATE_ALERTING CALL_STATE_ANSWERING CALL_STATE_ACTIVE
    CALL_STATE_HOLDING CALL_STATE_ENDED HANGUP_REASON_UNSPECIFIED HANGUP_REASON_NORMAL_CLEARING
    HANGUP_REASON_USER_BUSY HANGUP_REASON_REMOTE_CANCEL HANGUP_REASON_REMOTE_HANGUP
    HANGUP_REASON_IOS_REJECTED HANGUP_REASON_IOS_HANGUP HANGUP_REASON_PARKING_TIMEOUT
    HANGUP_REASON_MEDIA_FAILURE HANGUP_REASON_NO_CARRIER HANGUP_REASON_SPAM_INTERCEPTED
""".split()) | {
    "", "probe success", "probe timeout", "QUIC unavailable", "QUIC loss", "QUIC disconnected",
    "QUIC connection failed", "QUIC listen failed", "QUIC media session rejected",
    "no compatible QUIC offer", "UDP bind failed", "verified IPv4 WSS required",
    "media certificate unavailable",
}


def require(condition):
    if not condition:
        raise ValueError


def unique_object(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs))  # Especially important for duplicate trace keys.
    return obj


def validate_data(data, depth=0):
    require(isinstance(data, dict) and depth <= 4)
    for key, value in data.items():
        require(re.fullmatch("[a-z][a-z0-9_]{0,63}", key) and not TRACE.search(key))
        require(not set(key.split("_")) & {"trace", "id", "phone", "number", "ip", "token", "sdp", "address"})
        if isinstance(value, dict):
            validate_data(value, depth + 1)
        elif isinstance(value, str):
            require(PATH.fullmatch(value) if key == "transport" else value in LABELS)
        else:
            require(type(value) in (int, float, bool) and -(2**63) <= value < 2**64)


def event(ts, trace, source, name, data):
    require(type(ts) is int and 0 < ts < 253402300800000)
    if data is not None:
        validate_data(data)
    return {"ts_ms": ts, "trace": trace, "source": source, "event": name, "data": data}


def normalize(obj, trace):
    require(isinstance(obj, dict) and TRACE.fullmatch(obj["trace"]))
    if obj["trace"] != trace:
        return
    if "samples" in obj:
        require(set(obj) == {"trace", "samples"} and isinstance(obj["samples"], list))
        for sample in obj["samples"]:
            require(isinstance(sample, dict) and sample["source"] in SOURCES)
            # Use the iPhone clock. An audio event's storage key can move by
            # milliseconds to avoid a same-tick collision in its local journal.
            ts = sample.pop("sampled_at_ms")
            if sample["source"] == "ios_audio":
                require(type(ts) is int and 0 < ts < 253402300800000)
                require(type(sample.get("route_event")) is int and sample["route_event"] > 0)
                yield event(sample.get("route_at_ms", ts), trace, "ios", "audio.route", sample)
            else:
                yield event(ts, trace, "ios", "call.quality", sample)
    elif obj["source"] == "relay":
        require(set(obj) == {"ts_ms", "trace", "source", "event", "region", "data"})
        require(obj["event"] in RELAY and obj["region"] in ("global", "cn", "auto"))
        row = event(obj["ts_ms"], trace, "relay", obj["event"], obj["data"])
        row["region"] = obj["region"]
        yield row
    else:
        source, name = obj.pop("source"), obj.pop("event")
        require(source == "android" and name in ANDROID)
        ts = obj.pop("ts_ms")
        obj.pop("trace")
        yield event(ts, trace, source, name, obj)


def read(path, trace):
    require(path.is_file())
    with path.open(encoding="utf-8") as stream:
        if path.suffix.lower() == ".json":
            yield from normalize(json.load(stream, object_pairs_hook=unique_object), trace)
        else:
            for line in stream:
                if line.strip():
                    yield from normalize(json.loads(line, object_pairs_hook=unique_object), trace)


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid arguments. Use --help for the expected input format.\n")


def main():
    parser = Parser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--trace", required=True, help="24 lowercase hex characters")
    parser.add_argument("files", type=Path, nargs="+", help="relay/Android .jsonl or iPhone .json")
    args = parser.parse_args()
    if not TRACE.fullmatch(args.trace):
        sys.exit("Expected a 24-character lowercase hex trace.")
    rows = []
    for index, path in enumerate(args.files, 1):
        try:
            rows.extend(read(path, args.trace))
        except (OSError, ValueError, KeyError, TypeError, RecursionError):
            sys.exit(f"Invalid or unreadable diagnostic export at input {index}.")
    if not rows:
        sys.exit("No events for the requested trace.")
    # Validate everything before writing anything. Preserve input order on ties.
    rows.sort(key=lambda row: row["ts_ms"])
    for row in rows:
        print(json.dumps(row, separators=(",", ":"), allow_nan=False))


if __name__ == "__main__":
    main()
