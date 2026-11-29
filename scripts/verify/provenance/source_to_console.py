"""Source-to-console check: no literal the emulator emits appears on the guest console."""
import collections
import json
import os
import re
import time

from .c_lexer import SCAN_BUDGET, ScanTimeout, check_deadline
from .guest_console import ConsoleView
from .source_analysis import analyze_files

_FMT = re.compile(rb"%[-+ #0-9.*hlLzjtq]*[a-zA-Z%]")
_NL = re.compile(rb"[\r\n]+")


def literal_pieces(value):
    """What a literal can look like once printed: [(text, mode)]."""
    out = []
    for ln in _NL.split(value):
        s = ln.strip()
        if not s:
            continue
        parts = _FMT.split(ln)
        if len(parts) == 1:
            out.append((s, "sub" if len(s) >= 6 else "line"))
        else:
            for p in parts:
                p = p.strip()
                if len(p) >= 6:
                    out.append((p, "sub"))
    return out


def find_leaks(facts_list, view, deadline=None):
    leaks, seen = [], set()
    for f in facts_list:
        for it in f.literals:
            check_deadline(deadline)
            for piece, mode in literal_pieces(it["value"]):
                key = (f.name, piece)
                if key in seen:
                    continue
                hit = (piece in view.blob) if mode == "sub" else (piece in view.lineset)
                if hit:
                    seen.add(key)
                    leaks.append({"file": f.name, "line": it["line"], "kind": it["kind"],
                                  "text": piece[:60].decode("latin-1"), "match": mode})
    return leaks


def parse_ranges(spec):
    """"0x48090000:0xe0000,0x50000000-0x50001000" -> [(base, size)]."""
    out = []
    for part in (spec or "").split(","):
        part = part.strip()
        if not part:
            continue
        if ":" in part:
            a, b = part.split(":", 1)
            base, size = int(a, 0), int(b, 0)
        elif "-" in part:
            a, b = part.split("-", 1)
            base = int(a, 0)
            size = int(b, 0) - base
        else:
            raise ValueError("a range is BASE:SIZE or BASE-END: %s" % part)
        out.append((base, size))
    return out


def plan_ranges(workdir):
    """The protected pstore region from the firmware-analyzer's memory_log_plan.json."""
    path = os.path.join(workdir, "memory_log_plan.json")
    try:
        with open(path, encoding="utf-8") as fh:
            plan = json.load(fh)
        base = int(str(plan["region_base"]), 0)
        size = int(str(plan["region_size"]), 0)
        return [(base, size)]
    except (OSError, ValueError, KeyError, TypeError):
        return []


_GUEST_WRITE = re.compile(
    r"^(?:address_space_(?:write\w*|rw|st\w*)|cpu_physical_memory_(?:write|rw)|dma_memory_(?:write|rw)|"
    r"(?:stb|stw|stl|stq)_phys|memory_region_get_ram_ptr)$")


def source_to_console(facts_list, console, protected=None, skipped=(), deadline=None):
    """Check 1 over already-analysed files. Returns the full result dict."""
    view = ConsoleView.of(console)
    leaks = find_leaks(facts_list, view, deadline)
    tx = [(f.name, ln, nm) for f in facts_list for (ln, nm) in f.tx_sites]
    stdout = [(f.name, ln, nm) for f in facts_list for (ln, nm) in f.stdout_writers]
    hits = []
    for (base, size) in (protected or []):
        for f in facts_list:
            for (v, ln) in f.int_consts:
                if base <= v < base + size:
                    hits.append({"file": f.name, "line": ln, "value": hex(v),
                                 "range": "%s+%s" % (hex(base), hex(size))})
    guest_writes = []
    if protected:
        for f in facts_list:
            for (name, ln, func) in f.calls:
                if _GUEST_WRITE.match(name):
                    guest_writes.append({"file": f.name, "line": ln, "call": name, "func": func})
    exempt = collections.Counter()
    for f in facts_list:
        exempt.update(f.exempt)
    return {
        "leaks": leaks,
        "guest_writes": guest_writes,
        "tx_paths": [{"file": a, "line": b, "call": c} for (a, b, c) in tx],
        "stdout_writers": [{"file": a, "line": b, "call": c} for (a, b, c) in stdout],
        "protected_hits": hits,
        "exempt": dict(exempt),
        "unbalanced": sum(f.unbalanced for f in facts_list),
        "skipped_stale": list(skipped),
        "files": [f.name for f in facts_list],
    }


def source_to_console_verdict(res, n_sources, timed_out=False):
    """(ok, evidence) in the wording the check has always used."""
    if timed_out:
        return False, ("the source scan exceeded its time limit (%d s) - what was not "
                       "checked does not pass" % SCAN_BUDGET)
    if n_sources == 0:
        return False, ("no emulator source found (emulator/*.c) - "
                       "what was not checked does not pass")
    problems = []
    if res["leaks"]:
        shown = ["%s:%s" % (lk["file"], lk["text"][:40]) for lk in res["leaks"][:10]]
        problems.append("%d strings the emulator prints appear on the console: %s - "
                        "check whether the emulator made up the console" % (len(res["leaks"]), shown))
    if len(res["tx_paths"]) > 1:
        sites = ["%s:%d" % (t["file"], t["line"]) for t in res["tx_paths"][:6]]
        problems.append("the guest UART has %d output paths (there must be 1): %s"
                        % (len(res["tx_paths"]), sites))
    if res["stdout_writers"]:
        sites = ["%s:%d %s" % (t["file"], t["line"], t["call"]) for t in res["stdout_writers"][:6]]
        problems.append("the emulator writes to QEMU stdout (the harness writes all of stdout to "
                        "the console file, so this is a second output path): %s" % sites)
    if res["protected_hits"]:
        sites = ["%s:%d %s" % (h["file"], h["line"], h["value"]) for h in res["protected_hits"][:6]]
        problems.append("the emulator source references %d addresses in the protected region (pstore): %s - "
                        "the emulator must not write that region" % (len(res["protected_hits"]), sites))
    if problems:
        return False, " / ".join(problems)
    ex = res["exempt"]
    note = ("no output string of the %d emulator sources is on the console "
            "(comments, #include, host diagnostics and object names are not output and are excluded)" % n_sources)
    if len(res["tx_paths"]) == 1:
        note += " · 1 UART output path"
    elif not res["tx_paths"]:
        note += " · no UART output call"
    if ex:
        note += " · excluded host diagnostics %d, object names %d" % (ex.get("host_diag", 0),
                                                         ex.get("qemu_naming", 0))
    if res["skipped_stale"]:
        note += " · files excluded because they are not built: %s" % res["skipped_stale"]
    if res.get("guest_writes"):
        funcs = sorted({w["func"] or "(global)" for w in res["guest_writes"]})
        note += (" · %d calls write guest memory (functions %s) - a computed address cannot be "
                 "seen statically, so read the source to confirm these functions do not write the protected region "
                 "(pstore)"
                 % (len(res["guest_writes"]), ", ".join(funcs[:8])))
    if res["unbalanced"]:
        note += " · %d unbalanced brackets (checked conservatively, not skipped)" % res["unbalanced"]
    return True, note


def check_source_to_console(sources, console_bytes, protected=None, skipped=()):
    """(ok, evidence)."""
    if not sources:
        return source_to_console_verdict({}, 0)
    deadline = time.monotonic() + SCAN_BUDGET
    try:
        facts = analyze_files(sources, deadline)
        res = source_to_console(facts, ConsoleView.of(console_bytes), protected, skipped, deadline)
    except ScanTimeout:
        return source_to_console_verdict({}, len(sources), timed_out=True)
    res = dict(res, tx_paths=[], stdout_writers=[], protected_hits=[], guest_writes=[])
    return source_to_console_verdict(res, len(sources))


