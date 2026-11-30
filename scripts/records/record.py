#!/usr/bin/env python3
"""Append run measurements to the workdir's JSONL streams, timestamped from the system clock.

Usage:
  record.py <workdir> start <timer>
  record.py <workdir> metric [k=v ...]
  record.py <workdir> iteration [k=v ...]          (an iteration naming a fixer needs rationale=)
  record.py <workdir> blocker code=<CODE> [k=v ...]
  record.py <workdir> prompt --stdin=text [k=v ...]  (or text="..."; stored verbatim)
  record.py <workdir> resolution stop=<name> fix="..." [k=v ...]
"""
import json
import os
import sys
import time
from datetime import datetime
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib",)]
from common import append_jsonl  # noqa: E402

STREAMS = {
    "metric": "metrics.jsonl",
    "iteration": "iterations.jsonl",
    "blocker": "blockers.jsonl",
    "prompt": "prompts.jsonl",
    "resolution": "resolutions.jsonl",
}

REQUIRED = {
    "blocker": ("code",),
    "prompt": ("text",),
    "resolution": ("stop", "fix"),
}


def state_dir(workdir):
    path = os.path.join(workdir, "notes", ".record")
    os.makedirs(path, exist_ok=True)
    return path


def coerce(text):
    """Convert a k=v value to its JSON type."""
    low = text.lower()
    if low == "true":
        return True
    if low == "false":
        return False
    if low in ("null", ""):
        return None
    if low.startswith("0x") or low.startswith("-0x"):
        return text
    try:
        return int(text, 10)
    except ValueError:
        pass
    try:
        return float(text)
    except ValueError:
        pass
    return text


VERBATIM = ("text", "fix", "rationale", "detail", "evidence", "note", "tried")


def parse_pairs(argv):
    fields = {}
    for arg in argv:
        if "=" not in arg:
            print(f"record: expected k=v, got: {arg}", file=sys.stderr)
            sys.exit(1)
        key, value = arg.split("=", 1)
        key = key.strip()
        fields[key] = value if key in VERBATIM else coerce(value)
    return fields


def stamp():
    now = datetime.now().astimezone()
    return now.strftime("%Y-%m-%dT%H:%M:%S%z"), int(time.time())


def start_timer(workdir, name):
    with open(os.path.join(state_dir(workdir), f"timer_{name}.epoch"), "w") as fh:
        fh.write(str(int(time.time())))
    print(f"record: timer '{name}' started")


def elapsed_for(workdir, name):
    path = os.path.join(state_dir(workdir), f"timer_{name}.epoch")
    if not os.path.exists(path):
        return None
    try:
        with open(path) as fh:
            return int(time.time()) - int(fh.read().strip())
    except (ValueError, OSError):
        return None


def append(workdir, stream, fields):
    ts, epoch = stamp()
    record = {"ts": ts, "epoch": epoch}

    timer = fields.get("timer")
    if isinstance(timer, str):
        seconds = elapsed_for(workdir, timer)
        if seconds is not None:
            record["elapsed_s"] = seconds

    record.update(fields)

    os.makedirs(workdir, exist_ok=True)
    path = os.path.join(workdir, STREAMS[stream])
    append_jsonl(path, record)
    print(f"record: {STREAMS[stream]} <- {json.dumps(record, ensure_ascii=False)}")


def main() -> int:
    if any(a in ("-h", "--help") for a in sys.argv[1:3]):
        print(__doc__)
        return 0
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 1
    workdir, op, rest = sys.argv[1], sys.argv[2], sys.argv[3:]
    if op == "start":
        if not rest:
            print("record: start needs a timer name", file=sys.stderr)
            return 1
        start_timer(workdir, rest[0])
        return 0
    if op not in STREAMS:
        print(f"record: unknown op '{op}'", file=sys.stderr)
        print(__doc__, file=sys.stderr)
        return 1
    stdin_field = None
    pairs = []
    for arg in rest:
        if arg.startswith("--stdin="):
            stdin_field = arg.split("=", 1)[1].strip()
        else:
            pairs.append(arg)
    fields = parse_pairs(pairs)
    if stdin_field:
        fields[stdin_field] = sys.stdin.read()
    missing = [k for k in REQUIRED.get(op, ()) if k not in fields or fields[k] in (None, "")]
    if missing:
        print(f"record: {op} requires {', '.join(k + '=' for k in missing)}", file=sys.stderr)
        return 1
    if op == "iteration" and fields.get("fixer") and not fields.get("rationale"):
        print("record: iteration names a fixer without rationale= - recorded as rationale_missing",
              file=sys.stderr)
        fields["rationale_missing"] = True
    append(workdir, op, fields)
    return 0


if __name__ == "__main__":
    sys.exit(main())
