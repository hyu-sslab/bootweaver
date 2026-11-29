#!/usr/bin/env python3
"""memory_log_observer.py - read the guest kernel log out of RAM (the `memory_log` channel)."""
import argparse
import collections
import glob
import json
import os
import re
import signal
import socket
import sys
import threading
import time

LINE = re.compile(rb"\[\s*(\d+\.\d+)\] ([\x20-\x7e]+)")
HEXDUMP = re.compile(r": \[0x[0-9a-f]+\] = ")
DEFAULT_TASK_REGEX = r"\[\s*\d+:([^\]\s]+)[^\]]*\]"
TASK_WINDOW = 64
ALIVE_MIN_LINES = int(os.environ.get("EARLY_KERNEL_MIN_LINES", "2"))
BANNER = "Linux version"

GAP_THRESHOLD_S = 1.5
PROMPT = b"(qemu) "

HOST_LINE = re.compile(rb"^(?:\d+(?:\.\d+)?\s+)?qemu-system-[\w-]+: ")

RESET_PATTERNS_ENV = "BOOTWEAVER_RESET_PATTERNS"
RESET_WINDOW_ENV = "BOOTWEAVER_RESET_WINDOW_S"
DEFAULT_RESET_WINDOW_S = 10.0


def log(msg):
    print(msg, file=sys.stderr)


_POSIX_CLASSES = {
    "alpha": "a-zA-Z", "digit": "0-9", "alnum": "a-zA-Z0-9", "upper": "A-Z",
    "lower": "a-z", "xdigit": "0-9A-Fa-f", "space": " \\t\\n\\r\\f\\v", "blank": " \\t",
    "punct": "!-/:-@\\[-`{-~", "cntrl": "\\x00-\\x1f\\x7f", "print": "\\x20-\\x7e",
    "graph": "\\x21-\\x7e",
}


def ere_to_python(pattern):
    """An extended regular expression as a Python pattern."""
    out, i, n, inside = [], 0, len(pattern), False
    while i < n:
        c = pattern[i]
        if c == "\\" and i + 1 < n:
            out.append(pattern[i:i + 2])
            i += 2
            continue
        if not inside:
            out.append(c)
            i += 1
            if c == "[":
                inside = True
                if i < n and pattern[i] == "^":
                    out.append("^")
                    i += 1
                if i < n and pattern[i] == "]":      # a ] first in the set is a literal
                    out.append("\\]")
                    i += 1
            continue
        if c == "[" and pattern.startswith("[:", i):
            end = pattern.find(":]", i + 2)
            if end > 0 and pattern[i + 2:end] in _POSIX_CLASSES:
                out.append(_POSIX_CLASSES[pattern[i + 2:end]])
                i = end + 2
                continue
        if c == "]":
            inside = False
        elif c == "[":
            out.append("\\[")                         # a literal [ in a set
            i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def compile_task_regex(text):
    """(compiled, "") or (None, why) for a task-line shape written as an ERE."""
    try:
        return re.compile(ere_to_python(text)), ""
    except re.error as exc:
        return None, "invalid regex: %s" % exc


MIN_TASK_LITERALS = 3
TASK_PROBES = ("", "boot start", "jump to 0x40080000", "ready 12 34 ok")


def min_literals(pattern):
    """Fewest fixed (non-blank) characters any match of a Python-syntax pattern carries."""
    n = len(pattern)
    pos = [0]

    def skip_set():
        pos[0] += 1                                   # the [
        if pos[0] < n and pattern[pos[0]] == "^":
            pos[0] += 1
        if pos[0] < n and pattern[pos[0]] == "]":
            pos[0] += 1
        while pos[0] < n and pattern[pos[0]] != "]":
            pos[0] += 2 if pattern[pos[0]] == "\\" else 1
        pos[0] += 1                                   # the ]

    def skip_to_close():
        while pos[0] < n and pattern[pos[0]] != ")":
            pos[0] += 2 if pattern[pos[0]] == "\\" else 1
        pos[0] += 1

    def group():
        """After `(`: the group's own prefix, then its body. 0 for a zero-width one."""
        if pos[0] < n and pattern[pos[0]] == "?":
            rest = pattern[pos[0] + 1:]
            if rest.startswith(":"):
                pos[0] += 2
            elif rest.startswith("P<"):
                pos[0] = pattern.find(">", pos[0]) + 1 or n
            elif rest.startswith(("=", "!", "<=", "<!")):
                pos[0] += 2 if rest[0] in "=!" else 3
                alt()
                pos[0] += 1
                return 0                              # a look-around matches no text
            else:
                m = re.match(r"\?[aiLmsux-]+(:)?", pattern[pos[0]:])
                if m and m.group(1):
                    pos[0] += m.end()
                else:
                    skip_to_close()
                    return 0                          # flags, a comment, a back-reference
        found = alt()
        if pos[0] < n and pattern[pos[0]] == ")":
            pos[0] += 1
        return found

    def atom():
        c = pattern[pos[0]]
        if c == "(":
            pos[0] += 1
            return group()
        if c == "[":
            skip_set()
            return 0
        if c == "\\":
            e = pattern[pos[0] + 1] if pos[0] + 1 < n else ""
            pos[0] += 2
            if e in "dDwWsSbBAZ" or e.isdigit() or e in "nrtfv":
                return 0
            if e == "x":
                pos[0] += 2
            elif e in "uU":
                pos[0] += 4 if e == "u" else 8
            return 1
        pos[0] += 1
        return 0 if c in ".^$" or c.isspace() else 1

    def quantified():
        count = atom()
        if pos[0] >= n:
            return count
        c, rep = pattern[pos[0]], None
        if c in "*?":
            rep, pos[0] = 0, pos[0] + 1
        elif c == "+":
            rep, pos[0] = 1, pos[0] + 1
        elif c == "{":
            m = re.match(r"\{(\d*)(,(\d*))?\}", pattern[pos[0]:])
            if m and (m.group(1) or m.group(2)):
                rep, pos[0] = int(m.group(1) or 0), pos[0] + m.end()
        if rep is None:
            return count
        if pos[0] < n and pattern[pos[0]] in "?+":
            pos[0] += 1                               # lazy / possessive
        return count * rep

    def seq():
        total = 0
        while pos[0] < n and pattern[pos[0]] not in "|)":
            total += quantified()
        return total

    def alt():
        best = seq()
        while pos[0] < n and pattern[pos[0]] == "|":
            pos[0] += 1
            best = min(best, seq())
        return best

    return alt()


def assess_task_regex(text, rx):
    problems = []
    fixed = min_literals(ere_to_python(text))
    if fixed < MIN_TASK_LITERALS:
        problems.append("every match holds only %d fixed characters (minimum %d) - cannot point at a task prefix"
                        % (fixed, MIN_TASK_LITERALS))
    for probe in TASK_PROBES:
        if rx.search(probe[:TASK_WINDOW]):
            problems.append("also matches a line with no task: %r" % probe)
            break
    return problems


def judge_task_regex(text):
    """(compiled, why_not_compiled, problems) for a task-line shape written as an ERE."""
    rx, why = compile_task_regex(text)
    return rx, why, (assess_task_regex(text, rx) if rx else [])


def _pick_task_regex():
    """(compiled, text, custom, rejected)."""
    raw = os.environ.get("KERNEL_TASK_REGEX")
    rejected = None
    if raw:
        rx, why, problems = judge_task_regex(raw)
        if rx and not problems:
            return rx, raw, True, None
        if rx:
            rejected = {"pattern": raw, "problems": problems}
            log("memory_log: KERNEL_TASK_REGEX is not used - %s - using the default shape" % "; ".join(problems))
        else:
            log("memory_log: KERNEL_TASK_REGEX %s - using the default shape" % why)
    return re.compile(DEFAULT_TASK_REGEX), DEFAULT_TASK_REGEX, False, rejected


TASK_RE, TASK_REGEX_TEXT, TASK_REGEX_CUSTOM, TASK_REGEX_REJECTED = _pick_task_regex()


def memparse(value):
    """int from 12, "0xe0000", "917504", "256K", "1M" (the kernel's memparse)."""
    if isinstance(value, bool):
        raise ValueError("bool")
    if isinstance(value, int):
        return value
    text = str(value).strip()
    mult = 1
    if text and text[-1] in "kKmMgG":
        mult = {"k": 1 << 10, "m": 1 << 20, "g": 1 << 30}[text[-1].lower()]
        text = text[:-1]
    return int(text, 0) * mult


def load_plan(path):
    """The memory_log plan normalised, or None when the channel is off."""
    plan, why = read_plan(path)
    return plan


def read_plan(path):
    if not path or not os.path.exists(path):
        return None, "no memory_log_plan.json"
    try:
        with open(path, encoding="utf-8") as fh:
            raw = json.load(fh)
    except (OSError, ValueError) as exc:
        return None, f"cannot read memory_log_plan.json: {exc}"
    if not isinstance(raw, dict):
        return None, "memory_log_plan.json is not an object"
    if raw.get("channel", "memory_log") != "memory_log":
        return None, f"channel={raw.get('channel')!r} (not memory_log)"
    try:
        base = memparse(raw["region_base"])
        size = memparse(raw["region_size"])
    except (KeyError, ValueError, TypeError):
        return None, "region_base / region_size missing or not a number"
    if size <= 0 or base < 0:
        return None, "region_size is 0 or less"
    try:
        console = memparse(raw.get("console_size") or 0)
    except (ValueError, TypeError):
        console = 0
    assumed = console <= 0 or console > size
    patterns = raw.get("reset_patterns") or []
    if not isinstance(patterns, list):
        patterns = []
    window = raw.get("reset_window_s")
    try:
        window = float(window) if window is not None else None
    except (TypeError, ValueError):
        window = None
    return {
        "base": base,
        "size": size,
        "console_size": console,
        "capacity": size if assumed else console,
        "capacity_assumed": assumed,
        "source": raw.get("source", ""),
        "evidence": raw.get("evidence", ""),
        "reset_patterns": [str(p) for p in patterns if str(p)],
        "reset_window_s": window,
    }, ""


def parse_snapshot(data):
    """[(kernel_time, text, torn, raw_bytes)] for every log entry in one dump."""
    out = []
    for m in LINE.finditer(data):
        out.append((float(m.group(1)), m.group(2).decode("latin1"),
                    m.end() == len(data), m.end() - m.start() + 1))
    return out


def merge_parsed(parsed_snaps):
    """Union of snapshots as a time-sorted [(t, text)] list, deletion-only."""
    state = {}                              # (t, text) -> only ever seen torn?
    for snap in parsed_snaps:
        for t, text, torn, _ in snap:
            key = (t, text)
            state[key] = state.get(key, True) and torn
    by_time = collections.defaultdict(list)
    for (t, text) in state:
        by_time[t].append(text)
    kept = []
    for (t, text), torn_only in state.items():
        if HEXDUMP.search(text):
            continue                        # R4: hex dump lines
        if torn_only and any(o != text and o.startswith(text) for o in by_time[t]):
            continue                        # the wrap cut this line; a whole copy exists
        kept.append((t, text))
    kept.sort()
    return kept


def find_gaps(entries, threshold=GAP_THRESHOLD_S):
    """Consecutive entries further apart than `threshold` seconds = suspected loss."""
    gaps = []
    for (a, _), (b, _) in zip(entries, entries[1:], strict=False):
        if b - a > threshold:
            gaps.append((a, b, round(b - a, 6)))
    return gaps


def gap_report(entries, threshold=GAP_THRESHOLD_S):
    gaps = find_gaps(entries, threshold)
    span = (entries[-1][0] - entries[0][0]) if entries else 0.0
    return {
        "threshold_s": threshold,
        "count": len(gaps),
        "total_s": round(sum(g[2] for g in gaps), 6),
        "span_s": round(span, 6),
        "list": [list(g) for g in gaps[:50]],
    }


def write_log(entries, path):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="latin1") as fh:
        for t, text in entries:
            fh.write("%.6f %s\n" % (t, text))
    os.replace(tmp, path)


def read_log(path):
    """[(t, text)] from a merged kernel log; malformed lines are skipped."""
    entries = []
    try:
        with open(path, encoding="latin1") as fh:
            for line in fh:
                head, _, text = line.rstrip("\n").partition(" ")
                try:
                    entries.append((float(head), text))
                except ValueError:
                    continue
    except OSError:
        pass
    return entries


def kernel_metrics(entries):
    """The kernel-channel part of a execution_state."""
    if not entries:
        return {"lines": 0, "uniq": 0, "first_time": None, "last_time": None,
                "task_lines": 0}
    return {
        "lines": len(entries),
        "uniq": len({text for _, text in entries}),
        "first_time": entries[0][0],
        "last_time": entries[-1][0],
        "task_lines": sum(1 for _, text in entries if task_of(text)),
    }


def task_of(text):
    m = TASK_RE.search(text[:TASK_WINDOW])
    if not m:
        return None
    return m.group(1) if m.groups() else m.group(0)


class IntervalPlanner:
    """How long until the next dump so the ring cannot wrap unseen."""

    def __init__(self, capacity, floor=2.0, ceiling=12.0, initial=5.0,
                 safety=0.5, window=3):
        self.capacity = max(1, int(capacity))
        self.floor = float(floor)
        self.ceiling = max(float(ceiling), self.floor)
        self.initial = min(max(float(initial), self.floor), self.ceiling)
        self.safety = float(safety)
        self.rates = collections.deque(maxlen=window)
        self.seen_data = False
        self.interval = self.initial

    def update(self, new_bytes, dt, overrun=False):
        if new_bytes > 0:
            self.seen_data = True
        if overrun:
            new_bytes = max(new_bytes, self.capacity)
        if dt > 0:
            self.rates.append(new_bytes / dt)
        rate = max(self.rates) if self.rates else 0.0
        if rate <= 0:
            self.interval = self.ceiling if self.seen_data else self.initial
        else:
            want = self.safety * self.capacity / rate
            self.interval = min(max(want, self.floor), self.ceiling)
        return self.interval


class MonitorGone(Exception):
    """The monitor socket is not there (QEMU exited or never started)."""


def _read_until_prompt(sock, timeout):
    """Bytes up to and including the monitor prompt, or what arrived by `timeout`."""
    deadline = time.time() + timeout
    buf = b""
    while time.time() < deadline:
        sock.settimeout(max(0.05, deadline - time.time()))
        try:
            chunk = sock.recv(65536)
        except socket.timeout:
            break
        if not chunk:
            raise MonitorGone("monitor closed")
        buf += chunk
        at = buf.rfind(PROMPT)
        if at >= 0 and len(buf) - (at + len(PROMPT)) <= 16:
            return buf
    return buf


def hmp(sock_path, command, banner_wait=5.0, reply_wait=15.0):
    """Run one HMP command on a fresh connection; returns the reply text."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(5.0)
    try:
        try:
            s.connect(sock_path)
        except (OSError, socket.timeout) as exc:
            raise MonitorGone(str(exc)) from exc
        _read_until_prompt(s, banner_wait)
        s.sendall(command.encode() + b"\n")
        reply = _read_until_prompt(s, reply_wait)
    finally:
        s.close()
    return reply.decode("latin1", "replace")


def take_snapshot(sock_path, plan, path, file_wait=3.0):
    """pmemsave the region into `path`. True only when the whole region landed."""
    part = path + ".part"
    try:
        os.unlink(part)
    except OSError:
        pass
    reply = hmp(sock_path, 'pmemsave %#x %d "%s"' % (plan["base"], plan["size"], part))
    ok = False
    for _ in range(int(file_wait / 0.05) + 1):
        try:
            ok = os.path.getsize(part) == plan["size"]
        except OSError:
            ok = False
        if ok:
            break
        time.sleep(0.05)
    if not ok:
        tail = reply.strip().splitlines()[-1] if reply.strip() else "no reply"
        log("memory_log: pmemsave failed - %s" % tail)
        return False
    os.replace(part, path)
    return True


class FileTail:
    """Follow a file another process appends to, keeping a bounded tail."""

    def __init__(self, path, keep=4096):
        self.path, self.keep, self.pos, self.tail = path, keep, 0, b""

    def has(self, token):
        try:
            size = os.path.getsize(self.path)
        except OSError:
            return False
        if size < self.pos:
            self.pos = 0
        data = b""
        if size > self.pos:
            with open(self.path, "rb") as fh:
                fh.seek(self.pos)
                data = fh.read(1 << 20)
            self.pos += len(data)
        buf = self.tail + data
        self.tail = buf[-max(self.keep, len(token) * 2):]
        return token in buf


def snapshot_files(snap_dir):
    def num(p):
        return int(re.search(r"ps_(\d+)\.bin$", p).group(1))
    return sorted(glob.glob(os.path.join(snap_dir, "ps_*.bin")), key=num)


def cmd_watch(args):
    plan = load_plan(args.plan)
    if not plan:
        log("memory_log: the plan is unusable, so the channel stays off (%s)" % read_plan(args.plan)[1])
        return 2
    stop = threading.Event()
    signalled = []

    def on_signal(*_):
        signalled.append(True)
        stop.set()

    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, on_signal)
    os.makedirs(args.snap_dir, exist_ok=True)

    t0 = time.time()
    deadline = t0 + args.deadline if args.deadline else None
    final_at = (deadline - args.final_margin) if deadline else None
    planner = IntervalPlanner(plan["capacity"], args.floor, args.ceiling,
                              args.initial, args.safety)

    ended = "deadline" if deadline else "signal"
    started = "immediate"
    wait_until = t0 + args.socket_wait
    while not os.path.exists(args.socket) and time.time() < wait_until and not stop.is_set():
        stop.wait(0.1)
    if not os.path.exists(args.socket):
        ended = "no_monitor"
        stop.set()

    if args.start_token and args.console and not stop.is_set():
        tail, tok = FileTail(args.console), args.start_token.encode()
        started = "kernel_handoff"
        while not tail.has(tok):
            if stop.is_set():
                break
            if final_at is not None and time.time() >= final_at:
                started = "deadline"      # never saw the jump; still look once at the end
                break
            stop.wait(0.2)

    parsed, seen = [], set()
    ok_n = fail_n = overruns = empties = 0
    prev_nonempty = False
    intervals = []
    last_wall = time.time()
    k = 0
    while not stop.is_set():
        k += 1
        path = os.path.join(args.snap_dir, "ps_%d.bin" % k)
        try:
            ok = take_snapshot(args.socket, plan, path)
        except MonitorGone:
            ended = "monitor_lost"
            break
        now = time.time()
        if not ok:
            fail_n += 1
            if fail_n >= 3 and ok_n == 0:
                ended = "snapshot_failed"
                break
        else:
            ok_n += 1
            with open(path[:-4] + ".time", "w") as fh:
                fh.write("%.6f\n" % now)
            with open(path, "rb") as fh:
                snap = parse_snapshot(fh.read())
            keys = [(t, text) for t, text, _, _ in snap]
            new_bytes = sum(b for t, text, _, b in snap if (t, text) not in seen)
            overrun = bool(prev_nonempty and keys and not any(key in seen for key in keys))
            if overrun:
                overruns += 1
            if not keys:
                empties += 1
            seen.update(keys)
            prev_nonempty = prev_nonempty or bool(keys)
            parsed.append(snap)
            planner.update(new_bytes, now - last_wall, overrun)
            last_wall = now
            intervals.append(planner.interval)
        if stop.is_set():
            break
        nxt = now + planner.interval
        if final_at is not None:
            if now >= final_at - 1e-6:
                break                       # that was the last one
            nxt = min(nxt, final_at)        # one more dump right before the run ends
        stop.wait(max(0.0, nxt - time.time()))

    if signalled and ended in ("deadline", "signal"):
        ended = "signal"                    # the run ended first and told us to stop
    entries = merge_parsed(parsed)
    write_log(entries, args.out)
    stats = {
        "enabled": True,
        "region": {"base": "%#x" % plan["base"], "size": plan["size"],
                   "console_size": plan["console_size"],
                   "capacity_assumed": plan["capacity_assumed"],
                   "source": plan["source"], "evidence": plan["evidence"]},
        "snapshots": ok_n,
        "snapshots_failed": fail_n,
        "snap_dir": args.snap_dir,
        "started": started,
        "start_token": args.start_token or "",
        "interval": {"floor": planner.floor, "ceiling": planner.ceiling,
                     "min_used": min(intervals) if intervals else None,
                     "max_used": max(intervals) if intervals else None},
        "overruns": overruns,
        "empty_snapshots": empties,
        "ended": ended,
        "log": args.out,
    }
    stats.update(kernel_metrics(entries))
    stats["gaps"] = gap_report(entries)
    if args.stats:
        with open(args.stats, "w", encoding="utf-8") as fh:
            json.dump(stats, fh, ensure_ascii=False, indent=2)
    g = stats["gaps"]
    log("memory_log: %d snapshots, %d kernel log lines (last %s s), %d suspected-loss gaps totalling %.1f s / %.0f s"
        % (ok_n, stats["lines"], stats["last_time"], g["count"], g["total_s"], g["span_s"]))
    return 0


def cmd_merge(args):
    files = snapshot_files(args.snap_dir)
    parsed = []
    for p in files:
        with open(p, "rb") as fh:
            parsed.append(parse_snapshot(fh.read()))
    entries = merge_parsed(parsed)
    write_log(entries, args.out)
    report = {"snapshots": len(files)}
    report.update(kernel_metrics(entries))
    report["gaps"] = gap_report(entries, args.gap_threshold)
    if args.stats:
        with open(args.stats, "w", encoding="utf-8") as fh:
            json.dump(report, fh, ensure_ascii=False, indent=2)
    print(json.dumps(report, ensure_ascii=False))
    return 0


HEXNUM = r"(0x[0-9a-fA-F]+|\d+)"
RING_NAME = re.compile(r"pstore|ramoops", re.I)
_ADDR = re.compile(r"(?:start|addr(?:ess)?|base)\w*\s*[:=]\s*" + HEXNUM, re.I)
_SIZE = re.compile(r"(?<![A-Za-z])(?:[A-Za-z]+_)?size\s*[:=]\s*" + HEXNUM, re.I)
_CONSOLE = re.compile(r"console_size\s*[:=]\s*" + HEXNUM, re.I)
_CMDLINE = {
    "base": re.compile(r"(?<![\w.])ramoops\.mem_address=(\S+)"),
    "size": re.compile(r"(?<![\w.])ramoops\.mem_size=(\S+)"),
    "console": re.compile(r"(?<![\w.])ramoops\.console_size=(\S+)"),
}


def _candidate(source, base, size, console, evidence):
    return {"source": source, "base": base, "size": size, "console": console,
            "evidence": evidence}


def derive_from_bootloader_log(text):
    """Candidates from lines of a bootloader UART log that name a pstore/ramoops ring."""
    out = []
    for raw in text.splitlines():
        if HOST_LINE.match(raw.strip().encode("utf-8", "replace")):
            continue
        line = re.sub(r"^\d+(?:\.\d+)?\s+", "", raw.strip())     # optional epoch stamp
        if not RING_NAME.search(line):
            continue
        a, s = _ADDR.search(line), _SIZE.search(line)
        if not (a and s):
            continue
        c = _CONSOLE.search(line)
        try:
            out.append(_candidate("lk_log", memparse(a.group(1)), memparse(s.group(1)),
                                  memparse(c.group(1)) if c else None, line[:300]))
        except ValueError:
            continue
    return out


def derive_from_cmdline(text):
    """Candidate from kernel command-line text: ramoops.mem_address / mem_size / console_size."""
    got = {}
    for key, rx in _CMDLINE.items():
        m = rx.search(text)
        if m:
            try:
                got[key] = memparse(m.group(1))
            except ValueError:
                pass
    if "base" not in got or "size" not in got:
        return []
    ev = " ".join(m.group(0) for m in (rx.search(text) for rx in _CMDLINE.values()) if m)
    return [_candidate("cmdline", got["base"], got["size"], got.get("console"), ev)]


def pick_region(candidates):
    """(plan_dict_or_None, reason). Agreeing candidates merge; conflicting ones do not."""
    if not candidates:
        return None, "no line names a pstore/ramoops region"
    regions = {(c["base"], c["size"]) for c in candidates}
    if len(regions) > 1:
        lines = "; ".join("%#x+%#x (%s)" % (c["base"], c["size"], c["source"])
                          for c in candidates)
        return None, "the sources disagree on the region - not guessing: " + lines
    base, size = next(iter(regions))
    order = {"cmdline": 0, "lk_log": 1, "dtb": 2}
    cands = sorted(candidates, key=lambda c: order.get(c["source"], 9))
    console = next((c["console"] for c in cands if c["console"]), None)
    evidence = " | ".join(dict.fromkeys(c["evidence"] for c in cands))
    return {
        "channel": "memory_log",
        "region_base": "%#x" % base,
        "region_size": size,
        "console_size": console if console else 0,
        "source": cands[0]["source"],
        "evidence": evidence,
    }, ""


def cmd_derive(args):
    cands = []
    for path in args.bootloader_log or []:
        with open(path, encoding="utf-8", errors="replace") as fh:
            cands += derive_from_bootloader_log(fh.read())
    cmdline = args.cmdline or ""
    if args.cmdline_file:
        with open(args.cmdline_file, encoding="utf-8", errors="replace") as fh:
            cmdline += " " + fh.read()
    if cmdline.strip():
        cands += derive_from_cmdline(cmdline)
    plan, why = pick_region(cands)
    if not plan:
        log("memory_log: could not derive the region - " + why)
        return 1
    if plan["console_size"] == 0:
        log("memory_log: could not derive console_size - assuming the whole region is the ring (longer intervals)")
    text = json.dumps(plan, ensure_ascii=False, indent=2)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as fh:
            fh.write(text + "\n")
    print(text)
    return 0


def cmd_check_plan(args):
    plan, why = read_plan(args.plan)
    if not plan:
        log("memory_log: " + why)
        return 1
    return 0


def cmd_region(args):
    """The plan's region as the emulator's guard wants it: <base>:<size>, 0x-prefixed hex."""
    plan, why = read_plan(args.plan)
    if not plan:
        log("memory_log: " + why)
        return 1
    if plan["base"] + plan["size"] >= 1 << 64:
        log("memory_log: the region exceeds the 64-bit address space")
        return 1
    print("0x%x:0x%x" % (plan["base"], plan["size"]))
    return 0


def read_task_regex_file(path):
    """(text, why): the first non-empty line, as written (only the line end is removed)."""
    try:
        with open(path, encoding="utf-8-sig", errors="replace") as fh:
            body = fh.read()
    except OSError as exc:
        return None, "cannot read %s: %s" % (path, exc)
    for line in body.split("\n"):
        line = line.rstrip("\r")
        if line.strip():
            return line, ""
    return None, "%s holds no regex (empty)" % path


def cmd_task_regex(args):
    if args.file is not None:
        text, why = read_task_regex_file(args.file)
        if text is None:
            log("memory_log: " + why)
            return 1
    else:
        text = args.value or ""
        if not text.strip():
            log("memory_log: the regex is empty")
            return 1
    rx, why, problems = judge_task_regex(text)
    if rx is None:
        log("memory_log: " + why)
        return 1
    sys.stdout.write(text)
    if problems:
        log("memory_log: task shape %s is not used for the verdict - %s" % (text, "; ".join(problems)))
        return 3
    return 0


def read_tokens(path):
    """[(milestone, token, channel)] from milestone_tokens.txt (C2: channel optional)."""
    rows = []
    try:
        fh = open(path, encoding="utf-8", errors="replace")
    except OSError:
        return rows
    with fh:
        for raw in fh:
            line = raw.rstrip("\n").rstrip("\r")
            if not line or "\t" not in line:
                continue
            parts = line.split("\t")
            ms, tok = parts[0], parts[1]
            ch = parts[2].strip() if len(parts) > 2 else ""
            rows.append((ms, tok, ch or "uart"))
    return rows


def _match_text(token, text):
    """The matched substring, or None. A token with a backslash is a regular expression."""
    if "\\" in token:
        try:
            m = re.search(token, text)
            return m.group(0) if m else None
        except re.error:
            pass
    return token if token in text else None


def task_shape_report(entries):
    """How the task-line shape that judged this ring behaved on it."""
    shape = {"pattern": TASK_REGEX_TEXT, "custom": TASK_REGEX_CUSTOM,
             "rejected": TASK_REGEX_REJECTED}
    if not TASK_REGEX_CUSTOM:
        return shape
    total = len(entries)
    seen = [(text, task_of(text)) for _, text in entries]
    own = [text for text, task in seen if task]
    default_rx = re.compile(DEFAULT_TASK_REGEX)
    only_custom = [text for text in own if not default_rx.search(text[:TASK_WINDOW])]
    shape.update({
        "total_lines": total,
        "task_lines": len(own),
        "default_task_lines": len(own) - len(only_custom),
        "discriminates": 0 < len(own) < total,
        "only_custom_examples": [text[:120] for text in only_custom[:3]],
    })
    return shape


def shape_note(shape):
    """The sentence early_kernel's evidence carries when a custom shape decided it."""
    if shape.get("rejected"):
        return "the given task shape %s is too loose and was not used - judged by the default [pid:comm] shape" % \
               shape["rejected"]["pattern"]
    if not shape.get("custom"):
        return ""
    note = "judged by the custom task shape %s (not the default [pid:comm] shape)" % shape["pattern"]
    if not shape.get("discriminates"):
        note += (" - it matches every line of the ring, so whether it separates bootloader lines from kernel "
                 "lines is not confirmed (shape unverified)")
    return note


def scan_memory_log(tokens, entries, src_texts=()):
    """Judge every memory-log-channel token against the merged kernel log."""
    shape = task_shape_report(entries)
    result = {"tokens": sum(1 for _, _, ch in tokens if ch == "memory_log"),
              "reached": [], "injected": False, "injected_token": "",
              "hits": {}, "alive_evidence": None, "banner_seen": False,
              "task_lines": sum(1 for _, x in entries if task_of(x)),
              "task_regex": shape}
    for _, text in entries:
        if BANNER in text and task_of(text):
            result["banner_seen"] = True
            break
    alive = []
    for ms, tok, ch in tokens:
        if ch != "memory_log":
            continue
        hit = None
        for t, text in entries:
            matched = _match_text(tok, text)
            if matched is None:
                continue
            task = task_of(text)
            if ms == "early_kernel" and not task:
                continue                      # a timestamp alone is not a running kernel
            hit = {"milestone": ms, "token": tok, "kernel_time": t, "task": task,
                   "text": text[:300], "matched": matched}
            break
        if not hit:
            continue
        if ms == "early_kernel":
            if result["task_lines"] < ALIVE_MIN_LINES:
                hit["rejected"] = "only %d kernel task lines (minimum %d)" % (
                    result["task_lines"], ALIVE_MIN_LINES)
                result["hits"].setdefault("early_kernel_rejected", []).append(hit)
                continue
            alive.append(hit)
        if any(hit["matched"] in src for src in src_texts) or any(tok in src for src in src_texts):
            result["injected"] = True
            result["injected_token"] = (result["injected_token"] + ", " if
                                        result["injected_token"] else "") + tok
        if ms not in result["reached"]:
            result["reached"].append(ms)
        result["hits"].setdefault(ms, hit)
    if alive:
        best = next((h for h in alive if BANNER in h["text"]), alive[0])
        via_banner = result["banner_seen"] and BANNER in best["text"]
        notes = [] if via_banner else [
            "banner not observed (%s) - judged by an alternate token (the ring may have wrapped)" % BANNER]
        if shape_note(shape):
            notes.append(shape_note(shape))
        result["alive_evidence"] = {
            "channel": "memory_log",
            "token": best["token"],
            "kernel_time": best["kernel_time"],
            "task": best["task"],
            "line": best["text"],
            "banner": result["banner_seen"],
            "via": "banner" if via_banner else "alternate",
            "task_shape": {k: shape.get(k) for k in
                           ("pattern", "custom", "rejected", "discriminates", "task_lines", "total_lines")
                           if k in shape},
            "note": " · ".join(notes),
        }
    return result


def cmd_scan(args):
    entries = read_log(args.log)
    srcs = []
    if args.src_dir:
        for p in sorted(glob.glob(os.path.join(args.src_dir, "*.c"))):
            try:
                with open(p, encoding="utf-8", errors="replace") as fh:
                    srcs.append(fh.read())
            except OSError:
                continue
    result = scan_memory_log(read_tokens(args.tokens), entries, srcs)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


def cmd_metrics(args):
    print(json.dumps(kernel_metrics(read_log(args.log)), ensure_ascii=False))
    return 0


def reset_patterns(plan_path=None, env=None):
    """Patterns for host lines that mean 'the guest touched its reset/watchdog block'."""
    env = os.environ if env is None else env
    pats = []
    plan = load_plan(plan_path) if plan_path else None
    if plan:
        pats += plan["reset_patterns"]
    raw = (env.get(RESET_PATTERNS_ENV) or "").strip()
    if raw:
        try:
            val = json.loads(raw)
            pats += [str(p) for p in val] if isinstance(val, list) else [raw]
        except ValueError:
            pats += [p for p in raw.splitlines() if p.strip()]
    return list(dict.fromkeys(p for p in pats if p))


def reset_window(plan_path=None, env=None):
    env = os.environ if env is None else env
    try:
        if env.get(RESET_WINDOW_ENV):
            return float(env[RESET_WINDOW_ENV])
    except ValueError:
        pass
    plan = load_plan(plan_path) if plan_path else None
    if plan and plan["reset_window_s"] is not None:
        return plan["reset_window_s"]
    return DEFAULT_RESET_WINDOW_S


def _pattern_hits(pattern, text):
    try:
        return re.search(pattern, text) is not None
    except re.error:
        return pattern in text


def guest_reset(host_lines, kernel_handoff_epoch, patterns, window_s):
    """Did a reset/watchdog host line appear within `window_s` of kernel_handoff?"""
    out = {"signal": False, "patterns": len(patterns), "window_s": window_s,
           "kernel_handoff_epoch": kernel_handoff_epoch, "pattern": "", "line": "",
           "delta_s": None, "basis": ""}
    if not patterns:
        out["basis"] = "no pattern set"
        return out
    if kernel_handoff_epoch is None:
        out["basis"] = "kernel_handoff time not observed - cannot judge"
        return out
    for epoch, text in host_lines:
        if epoch is None:
            continue
        delta = epoch - kernel_handoff_epoch
        if delta < 0 or delta > window_s:
            continue
        for pat in patterns:
            if _pattern_hits(pat, text):
                out.update(signal=True, pattern=pat, line=text[:300],
                           delta_s=round(delta, 3),
                           basis="host line matched %.2f s after kernel_handoff" % delta)
                return out
    out["basis"] = "no matching host line inside the window"
    return out


def read_host_log(path):
    """[(epoch|None, text)] from a host log; '<epoch> <line>' or a bare line."""
    out = []
    try:
        fh = open(path, encoding="utf-8", errors="replace")
    except OSError:
        return out
    with fh:
        for raw in fh:
            line = raw.rstrip("\n")
            m = re.match(r"^(\d+(?:\.\d+)?)\s+(.*)$", line)
            if m and "qemu-system" in m.group(2)[:40]:
                out.append((float(m.group(1)), m.group(2)))
            else:
                out.append((None, line))
    return out


def cmd_reset_signal(args):
    pats = reset_patterns(args.plan)
    window = args.window if args.window is not None else reset_window(args.plan)
    epoch = None
    if args.summary:
        try:
            with open(args.summary, encoding="utf-8") as fh:
                mark = (json.load(fh).get("marks") or {}).get(args.mark) or {}
            epoch = mark.get("epoch")
        except (OSError, ValueError):
            pass
    res = guest_reset(read_host_log(args.host_log), epoch, pats, window)
    print(json.dumps(res, ensure_ascii=False))
    return 0


def split_host_lines(console_path, host_path):
    """Move QEMU host diagnostic lines out of the console file. Returns how many moved."""
    try:
        with open(console_path, "rb") as fh:
            data = fh.read()
    except OSError:
        return 0
    guest, host = [], []
    for line in data.splitlines(keepends=True):
        (host if HOST_LINE.match(line) else guest).append(line)
    if host:
        with open(host_path, "ab") as fh:
            for line in host:
                fh.write(line if line.endswith(b"\n") else line + b"\n")
        with open(console_path, "wb") as fh:
            fh.write(b"".join(guest))
    return len(host)


def cmd_split_host(args):
    print(split_host_lines(args.console, args.host))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    w = sub.add_parser("watch", help="dump the region through the monitor, then merge")
    w.add_argument("--plan", required=True)
    w.add_argument("--socket", required=True, help="QEMU monitor unix socket")
    w.add_argument("--snap-dir", required=True, help="where the raw snapshots are kept")
    w.add_argument("--out", required=True, help="merged kernel log")
    w.add_argument("--stats", default=None)
    w.add_argument("--console", default=None, help="console file to follow for --start-token")
    w.add_argument("--start-token", default=None,
                   help="begin dumping once the console shows this (the jump to the kernel)")
    w.add_argument("--deadline", type=float, default=0.0,
                   help="seconds after start at which the run ends; a last dump is taken "
                        "--final-margin before it")
    w.add_argument("--final-margin", type=float, default=1.5)
    w.add_argument("--floor", type=float, default=2.0, help="shortest interval (s)")
    w.add_argument("--ceiling", type=float, default=12.0, help="longest interval (s)")
    w.add_argument("--initial", type=float, default=5.0, help="interval before any data is seen")
    w.add_argument("--safety", type=float, default=0.5,
                   help="fraction of the ring's fill time allowed between dumps")
    w.add_argument("--socket-wait", type=float, default=30.0)
    w.set_defaults(fn=cmd_watch)

    m = sub.add_parser("merge", help="snapshot directory -> merged kernel log")
    m.add_argument("--snap-dir", required=True)
    m.add_argument("--out", required=True)
    m.add_argument("--stats", default=None)
    m.add_argument("--gap-threshold", type=float, default=GAP_THRESHOLD_S)
    m.set_defaults(fn=cmd_merge)

    d = sub.add_parser("derive", help="region from a bootloader log / kernel command line")
    d.add_argument("--bootloader-log", action="append")
    d.add_argument("--cmdline", default=None)
    d.add_argument("--cmdline-file", default=None)
    d.add_argument("--out", default=None, help="write memory_log_plan.json here")
    d.set_defaults(fn=cmd_derive)

    c = sub.add_parser("check-plan")
    c.add_argument("plan")
    c.set_defaults(fn=cmd_check_plan)

    r = sub.add_parser("region", help="the plan's region as <base>:<size> for the emulator's guard")
    r.add_argument("plan")
    r.set_defaults(fn=cmd_region)

    t = sub.add_parser("task-regex", help="check the kernel-task line shape and print it")
    tg = t.add_mutually_exclusive_group(required=True)
    tg.add_argument("--file", default=None, help="its first non-empty line is the regex")
    tg.add_argument("--value", default=None, help="the regex itself")
    t.set_defaults(fn=cmd_task_regex)

    s = sub.add_parser("scan", help="memory-log-channel tokens against the kernel log")
    s.add_argument("--tokens", required=True)
    s.add_argument("--log", required=True)
    s.add_argument("--src-dir", default=None)
    s.set_defaults(fn=cmd_scan)

    k = sub.add_parser("metrics")
    k.add_argument("--log", required=True)
    k.set_defaults(fn=cmd_metrics)

    r = sub.add_parser("reset-signal")
    r.add_argument("--host-log", required=True)
    r.add_argument("--summary", default=None, help="input_summary.json carrying the marks")
    r.add_argument("--mark", default="kernel_handoff")
    r.add_argument("--plan", default=None)
    r.add_argument("--window", type=float, default=None)
    r.set_defaults(fn=cmd_reset_signal)

    h = sub.add_parser("split-host")
    h.add_argument("--console", required=True)
    h.add_argument("--host", required=True)
    h.set_defaults(fn=cmd_split_host)

    args = ap.parse_args()
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
