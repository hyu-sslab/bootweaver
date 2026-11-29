"""Receive-buffer check: the emulator never fills its own UART receive path."""
import collections
import os
import re
import time

from .c_lexer import SCAN_BUDGET, ScanTimeout
from .source_analysis import analyze_files

_MONITOR_INJECT = re.compile(
    r"\b(sendkey|send-key|chardev[-_]send[-_]break|ringbuf[-_]write|"
    r"input[-_]send[-_]event|human[-_]monitor[-_]command|chardev[-_]add|chardev[-_]change)\b")
_MONITOR_CALLS = (
    re.compile(r"""\bmon\s+["']([^"'\n]+)["']"""),
    re.compile(r"""(?:echo|printf)\s+(?:-e\s+|-n\s+)?["']([^"'\n]+)["']\s*\|\s*"""
               r"""(?:\S+\s+)*?(?:socat|nc|ncat)\b"""),
    re.compile(r'''["']execute["']\s*:\s*["']([\w-]+)["']'''),
    re.compile(r'''["']command-line["']\s*:\s*["']([^"'\n]+)["']'''),
    re.compile(r"""\b(?:hmp\w*|qmp\w*|mon|\w*monitor_cmd\w*|\w*monitor_command\w*)\s*\("""
               r"""\s*(?:[^,()"'\n]+,\s*)?[rbf]?["']([A-Za-z][\w-]*[^"'\n]*)["']"""),
    re.compile(r"""\b\w*(?:mon|sock|qmp|hmp|conn)\w*\.(?:send|sendall|write)\(\s*b?["']"""
               r"""([A-Za-z][\w-]*[^"'\n]*)["']""", re.I),
)
ALLOWED_MONITOR = frozenset(("pmemsave",))


def scan_monitor(paths):
    findings, used = [], set()
    for p in paths:
        try:
            with open(p, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        name = os.path.basename(p)
        text = "\n".join("" if ln.lstrip().startswith("#") else ln for ln in text.split("\n"))
        cmds = []
        for rx in _MONITOR_CALLS:
            for m in rx.finditer(text):
                first = re.split(r"\\[nr]|\s", m.group(1).strip())[0]
                if first:
                    cmds.append((first, text.count("\n", 0, m.start()) + 1))
        for m in _MONITOR_INJECT.finditer(text):
            cmds.append((m.group(1), text.count("\n", 0, m.start()) + 1))
        reported = set()
        for cmd, line in cmds:
            used.add(cmd)
            if cmd not in ALLOWED_MONITOR and (line, cmd) not in reported:
                reported.add((line, cmd))
                findings.append({"file": name, "line": line, "kind": "monitor_command",
                                 "detail": "monitor command '%s' (other than pmemsave)" % cmd})
    return findings, sorted(used)


def receive_buffer(facts_list, harness_paths=(), input_token=None):
    """Check 3: the emulator must not feed its own receive path."""
    findings = []
    if input_token:
        tok = input_token.encode("utf-8")
        for f in facts_list:
            for it in f.literals:
                v = it["value"].strip()
                if v == tok or (tok.endswith(b":") and v.startswith(tok)):
                    findings.append({"file": f.name, "line": it["line"], "kind": "input_command",
                                     "detail": "the input command '%s' is a literal in the emulator source - "
                                               "the emulator would be supplying its own input (circular "
                                               "check)" % input_token})
    for f in facts_list:
        for (line, nm) in f.rx_seed:
            findings.append({"file": f.name, "line": line, "kind": "rx_seed",
                             "detail": "%s() - the emulator fills its own receive buffer" % nm})
        for (line, _caller) in f.be_writes:
            findings.append({"file": f.name, "line": line, "kind": "chr_be_write",
                             "detail": "qemu_chr_be_write - the emulator calls the input side of the chardev directly"})

    defined = {nm for f in facts_list for (nm, _s, _e) in f.funcs}
    registered = {fn for f in facts_list for (_p, fn, _l) in f.registered}
    read_cb = {fn for f in facts_list for (p, fn, _l) in f.registered if p == 2}
    callers = collections.defaultdict(set)
    edges = collections.defaultdict(set)
    for f in facts_list:
        for (callee, _line, caller) in f.calls:
            if callee in defined:
                callers[callee].add(caller or "<file>")
                if caller:
                    edges[caller].add(callee)
    bare = set()
    for f in facts_list:
        bare |= f.bare_ids
    allowed = set(registered)
    changed = True
    while changed:
        changed = False
        for fn in defined:
            if fn in allowed or fn in bare:
                continue
            cs = callers.get(fn)
            if cs and all(c in allowed for c in cs):
                allowed.add(fn)
                changed = True
    timer_cbs = {i for f in facts_list for i in f.timer_ids} & defined
    from_timer, work = set(timer_cbs), list(timer_cbs)
    while work:
        for nxt in edges.get(work.pop(), ()):
            if nxt not in from_timer:
                from_timer.add(nxt)
                work.append(nxt)

    macro_rx = {}
    for f in facts_list:
        macro_rx.update(f.macro_rx)
    for f in facts_list:
        writes = list(f.rx_writes)
        for (callee, line, caller) in f.calls:
            if callee in macro_rx:
                writes.append((line, caller, "%s()→%s" % (callee, macro_rx[callee][1])))
        for (line, caller, what) in writes:
            if caller in allowed:
                continue
            where = "in timer callback %s" % caller if caller in from_timer else \
                ("in %s()" % caller if caller else "outside any function (macro)")
            findings.append({"file": f.name, "line": line, "kind": "rx_write",
                             "detail": "writes the receive buffer %s (%s) - outside the chardev callback"
                                       % (where, what)})
        for (callee, line, caller) in f.calls:
            if callee in read_cb and caller not in allowed:
                findings.append({"file": f.name, "line": line, "kind": "callback_call",
                                 "detail": "%s() is the chardev receive callback and emulator code calls it "
                                           "directly (%s)" % (callee, caller or "outside any function")})
    mon_findings, used = scan_monitor(harness_paths)
    findings += mon_findings
    return {"findings": findings, "callbacks": sorted(registered),
            "monitor_commands": used, "harness": [os.path.basename(p) for p in harness_paths]}


def receive_buffer_verdict(res, n_sources):
    if n_sources == 0:
        return False, "no emulator source found, so the input path cannot be checked"
    if res["findings"]:
        shown = ["%s:%d %s" % (x["file"], x["line"], x["kind"]) for x in res["findings"][:8]]
        return False, ("the emulator feeds its own receive path (%d findings): %s - input must arrive "
                       "only through the chardev callback" % (len(res["findings"]), shown))
    note = "no receive-buffer self-injection in %d emulator sources" % n_sources
    if res["callbacks"]:
        note += " (receive callbacks: %s)" % ", ".join(res["callbacks"])
    if res["harness"]:
        note += " · the monitor commands of %d harnesses are pmemsave only" % len(res["harness"]) \
            if res["monitor_commands"] else " · no monitor command in %d harnesses" % len(res["harness"])
    return True, note


def check_receive_buffer(sources, harness_paths=(), input_token=None):
    """(ok, evidence) for a list of source paths."""
    if not sources:
        return receive_buffer_verdict({}, 0)
    deadline = time.monotonic() + SCAN_BUDGET
    try:
        res = receive_buffer(analyze_files(sources, deadline), harness_paths, input_token)
    except ScanTimeout:
        return False, "the source scan exceeded its time limit - what was not checked does not pass"
    return receive_buffer_verdict(res, len(sources))


