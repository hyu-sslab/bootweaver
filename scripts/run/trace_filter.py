#!/usr/bin/env python3
"""trace_filter.py - keep the part of a QEMU trace we actually read."""
import argparse
import collections
import json
import re
import sys
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib",)]
from common import parse_hex  # noqa: E402

EXC = re.compile(r"Taking exception")
KEEP = re.compile(r"Taking exception|FAR |ELR |ESR |UPLOAD|E_SYNC|panic|abort|smc",
                  re.I)


def stage_watch(path):
    """[{name, pc, from}] - the entry PC of every runnable stage in a stage map."""
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return []
    out = []
    for st in data.get("stages") or []:
        if st.get("state") != "exec":
            continue
        pc, how = parse_hex(st.get("entry_pc")), "entry_pc"
        if pc is None:
            base = st.get("base")
            load = base.get("load_base") if isinstance(base, dict) else base
            load = parse_hex(load) if load is not None else None
            off = st.get("entry_pc_file_offset")
            rng = st.get("file_range") or [None, None]
            if load is not None and off is not None and rng and rng[0] is not None:
                pc, how = load + (off - rng[0]), "base+entry_offset"
        if pc is None:
            continue
        out.append({"name": st.get("name") or "stage%s" % st.get("index"),
                    "pc": hex(pc), "from": how})
    return out


def pc_pattern(pc):
    """Regex for a PC as the trace prints it: any zero padding, never a longer number."""
    value = parse_hex(pc)
    if value is None:
        return None, None
    digits = format(value, "x")
    return digits, re.compile(r"0x0*%s(?![0-9a-f])" % digits)


def exec_pattern(digits):
    """The same PC as the first thing on an in_asm instruction line: `0x<pc>:`."""
    return re.compile(r"^\s*0x0*%s\s*:" % digits)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", required=True, help="filtered log to write")
    ap.add_argument("--stats", default=None, help="JSON with the counts")
    ap.add_argument("--watch", default="",
                    help="comma-separated PCs to keep every first sighting of")
    ap.add_argument("--boot-stages", default=None,
                    help="boot_stages.json: also watch every runnable stage's entry PC")
    ap.add_argument("--max-exceptions", type=int, default=0,
                    help="touch --stop-file once this many exceptions were seen (0 = never)")
    ap.add_argument("--stop-file", default=None,
                    help="file to create when --max-exceptions is exceeded; the harness "
                         "ends the run when it appears")
    ap.add_argument("--head-blocks", type=int, default=40,
                    help="exception blocks kept verbatim from the start")
    ap.add_argument("--block-lines", type=int, default=12,
                    help="lines kept per exception block")
    ap.add_argument("--tail-lines", type=int, default=400,
                    help="matching lines kept from the end")
    args = ap.parse_args()

    watch = []
    for w in args.watch.split(","):
        w = w.strip().lower()
        if w:
            watch.append(w if w.startswith("0x") else "0x" + w)
    watch_stages = stage_watch(args.boot_stages) if args.boot_stages else []
    for st in watch_stages:
        if st["pc"] not in watch:
            watch.append(st["pc"])
    pending_watch = {}
    pending_exec = {}
    for pc in watch:
        digits, rx = pc_pattern(pc)
        if rx is not None:
            pending_watch[pc] = (digits, rx)
            pending_exec[pc] = (digits, exec_pattern(digits))

    early_exit = None
    pending_markers = []            # sightings made inside an exception block
    head = []                       # verbatim start of the trace
    tail = collections.deque(maxlen=args.tail_lines)
    seen_pc = {}                    # pc -> line number of first sighting
    exec_pc = {}                    # pc -> line number of first sighting AS EXECUTED code
    exc_total = 0
    lines_total = 0
    bytes_total = 0
    blocks_kept = 0
    in_block = 0

    for raw in sys.stdin:
        lines_total += 1
        bytes_total += len(raw)
        line = raw.rstrip("\n")

        if EXC.search(line):
            exc_total += 1
            if blocks_kept < args.head_blocks:
                blocks_kept += 1
                in_block = args.block_lines
            if args.max_exceptions and exc_total > args.max_exceptions and early_exit is None:
                early_exit = {"reason": "exception_threshold",
                              "limit": args.max_exceptions, "at_line": lines_total}
                if args.stop_file:
                    try:
                        open(args.stop_file, "w").close()
                    except OSError:
                        pass
        if pending_watch:
            low = line.lower()
            found = None
            for pc, (digits, rx) in pending_watch.items():
                if digits in low and rx.search(low):
                    found = (found or []) + [pc]
            for pc in found or ():
                seen_pc[pc] = lines_total
                del pending_watch[pc]
                marker = f"[stage-entry {pc} @line {lines_total}] {line[:200]}"
                (pending_markers if in_block > 0 else head).append(marker)
        if pending_exec:
            low = line.lower()
            for pc in [p for p, (d, rx) in pending_exec.items() if d in low and rx.match(low)]:
                exec_pc[pc] = lines_total
                del pending_exec[pc]

        if in_block > 0:
            head.append(line)
            in_block -= 1
            if in_block == 0 and pending_markers:
                head.extend(pending_markers)
                pending_markers = []
            continue

        if KEEP.search(line):
            tail.append(line)

    head.extend(pending_markers)    # the trace ended inside a block

    if lines_total == 0:
        open(args.out, "w").close()
        if args.stats:
            with open(args.stats, "w", encoding="utf-8") as fh:
                json.dump({"exceptions": 0, "lines_in": 0, "bytes_in": 0,
                           "lines_kept": 0, "stage_entries_seen": [],
                           "stage_entries_executed": [],
                           "watch": watch, "watch_stages": watch_stages,
                           "early_exit": None},
                          fh, ensure_ascii=False, indent=2)
        return 0

    with open(args.out, "w", encoding="utf-8", errors="replace") as fh:
        for line in head:
            fh.write(line + "\n")
        fh.write(f"\n=== middle omitted: kept the first {len(head):,} and last {len(tail):,} lines "
                 f"of {lines_total:,} lines / {bytes_total:,} B "
                 f"({exc_total:,} exceptions) ===\n\n")
        for line in tail:
            fh.write(line + "\n")

    if args.stats:
        with open(args.stats, "w", encoding="utf-8") as fh:
            json.dump({
                "exceptions": exc_total,
                "lines_in": lines_total,
                "bytes_in": bytes_total,
                "lines_kept": len(head) + len(tail),
                "stage_entries_seen": [
                    {"pc": pc, "line": n}
                    for pc, n in sorted(seen_pc.items(), key=lambda kv: kv[1])
                ],
                "stage_entries_executed": [
                    {"pc": pc, "line": n}
                    for pc, n in sorted(exec_pc.items(), key=lambda kv: kv[1])
                ],
                "watch": watch,
                "watch_stages": watch_stages,
                "early_exit": early_exit,
            }, fh, ensure_ascii=False, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
