#!/usr/bin/env python3
"""verify.py - measure the unified-chain verification (stage 1 verdict)."""
import argparse
import glob
import json
import os
import re
import sys
import time
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib", "verify")]
import check_provenance as checks  # noqa: E402
from common import parse_int  # noqa: E402

BYPASS_FIELDS = {
    "Target": r"Target",
    "Reason": r"Reason",
    "Method": r"Method",
    "Side effects": r"(?:Known\s+)?[Ss]ide\s+effects?",
}


def newest(paths):
    files = [p for p in paths if os.path.isfile(p)]
    return max(files, key=os.path.getmtime) if files else None


def _numbered(workdir, stem, ext, rnd):
    """logs/<stem>_<N><ext> for iteration N; without an iteration, the highest N."""
    d = os.path.join(workdir, "logs")
    if rnd is not None:
        path = os.path.join(d, "%s_%s%s" % (stem, rnd, ext))
        return path if os.path.isfile(path) else None
    best, best_n = None, -1
    for path in glob.glob(os.path.join(d, "%s_*%s" % (stem, ext))):
        m = re.fullmatch(r"%s_(\d+)%s" % (re.escape(stem), re.escape(ext)),
                         os.path.basename(path))
        if m and int(m.group(1)) > best_n and os.path.isfile(path):
            best, best_n = path, int(m.group(1))
    if best:
        return best
    return newest(glob.glob(os.path.join(d, "%s_*%s" % (stem, ext))))


def find_console(workdir, rnd=None):
    return _numbered(workdir, "console", ".txt", rnd)


def find_memory_log(workdir, rnd=None):
    """The merged memory-dump kernel log (one `<kernel_seconds> <text>` per line)."""
    return _numbered(workdir, "kernel", ".log", rnd)


def find_trace(workdir, rnd=None):
    return _numbered(workdir, "run", ".log", rnd)


def find_normalized(workdir, rnd=None):
    """The normalized guest console prepare_evidence.py wrote, if it ran."""
    return _numbered(workdir, "guest_console", ".norm.txt", rnd) if rnd is not None else \
        newest(glob.glob(os.path.join(workdir, "logs", "guest_console_*.norm.txt")))


def emulator_sources(workdir):
    return checks.resolve_sources(workdir)


def find_bypass(workdir):
    src = os.path.join(workdir, "emulator")
    for name in ("bypass_records.md",):
        path = os.path.join(src, name)
        if os.path.isfile(path):
            return path
    return None


def read_bytes(path):
    if not path or not os.path.isfile(path):
        return b""
    with open(path, "rb") as fh:
        return fh.read()


def read_text(path):
    if not path or not os.path.isfile(path):
        return ""
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def check_bypass(workdir, strict=False, ledger=None):
    """Every bypass entry must carry all four fields."""
    path = ledger or find_bypass(workdir)
    if not path or not os.path.isfile(path):
        return False, "no bypass ledger (emulator/bypass_records.md)"
    text = read_text(path)
    counts = {}
    for label, pattern in BYPASS_FIELDS.items():
        rx = re.compile(rf"^[\s>\-*+]*\**\s*{pattern}\s*\**\s*[:：]", re.M)
        counts[label] = len(rx.findall(text))
    entries = counts["Target"]
    complete = entries > 0 and len(set(counts.values())) == 1
    if not complete:
        return False, f"{os.path.basename(path)}: the field counts disagree {counts}"
    if strict:
        built, _skipped = emulator_sources(workdir)
        issues = checks.ledger_issues(checks.parse_ledger(text), checks.scan_tags(built),
                                  hash_engine=checks.hash_engine_state(workdir))
        if issues:
            return False, (f"{os.path.basename(path)}: {entries} bypasses with all four fields, but the "
                           f"ledger has {len(issues)} problems: "
                           f"{[i['message'] for i in issues[:3]]}")
    return True, f"{os.path.basename(path)}: {entries} bypasses, all with the four fields"


def check_source_to_console(sources, console_bytes):
    """Does the emulator emit any string that shows up on the guest console?"""
    return checks.check_source_to_console(sources, console_bytes)


LINK_UP_PATTERNS = [
    r"scsi host\d+: ufshcd",
    r"ufs\w*[^\n]*: UFS link established",
]
K3_STAGES = {
    "partitions_up": [r"\bsda: sda\d", r"\bmmcblk\d+: p\d+"],
    "super_mounted": [r"supermount: SUCCESS",
                      r"erofs: \(device dm-\d+\): mounted"],
}
K3_PROGRESS = {
    "link_up": LINK_UP_PATTERNS,
    "power_mode": [r"Power mode change\(\d+\)"],
    "scsi_attach": [r"\[sda\] Attached SCSI disk"],
}


def any_match(patterns, haystack):
    return [p for p in patterns if re.search(p, haystack)]


def k3_stage_report(haystack, kind="ufs"):
    """Which storage milestone the run actually cleared."""
    cleared = [n for n, p in K3_PROGRESS.items() if any_match(p, haystack)]
    if any_match(K3_STAGES["partitions_up"], haystack):
        cleared.append("partitions_up")
    if any_match(K3_STAGES["super_mounted"], haystack):
        cleared.append("super_mounted")
    if "super_mounted" in cleared:
        stage = "final milestone (complete controller - super mounted)" if kind == "ufs" \
            else "final milestone (super mounted)"
    elif "partitions_up" in cleared:
        stage = "minimum complete (partitions enumerated)"
    elif kind == "ufs":
        stage = "incomplete (UFS controller incomplete)"
    else:
        stage = "not reached (no kernel partition enumeration)"
    return {"stage": stage, "cleared": cleared}


def storage_kind(haystack):
    """ufs | emmc | unknown, from what the kernel itself printed."""
    if re.search(r"ufshcd|\bsd[a-z]: sd[a-z]\d|\[sd[a-z]\] Attached SCSI", haystack):
        return "ufs"
    if re.search(r"\bmmcblk\d+\b", haystack):
        return "emmc"
    return "unknown"


def stage_pc(st):
    """The PC a stage is entered at."""
    pc = parse_int(st.get("entry_pc"))
    if pc is not None:
        return pc
    base = st.get("base")
    base = base.get("load_base") if isinstance(base, dict) else base
    off = st.get("entry_pc_file_offset")
    rng = st.get("file_range") or [None, None]
    if not isinstance(base, int) or isinstance(base, bool) or off is None or rng[0] is None:
        return None
    return base + (off - rng[0])


def stage_entries(workdir, boot_stages=None):
    """Per-stage entry PCs from the derived map, in chain order."""
    path = boot_stages or os.path.join(workdir, "boot_stages.json")
    if not os.path.exists(path):
        return []
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (json.JSONDecodeError, OSError):
        return []
    out = []
    for st in data.get("stages") or []:
        if st.get("state") != "exec":
            continue
        pc = stage_pc(st)
        if pc is None:
            continue
        out.append({"name": st.get("name") or f"stage{st.get('index')}",
                    "pc": pc, "arch": st.get("arch")})
    return out


def pc_pattern(pc, arch=None):
    vals = {pc}
    if arch == "aarch32":
        vals.add(pc & ~1)
    alts = "|".join("0x0*%x" % v for v in sorted(vals))
    return re.compile(r"(?<![0-9a-fx])(?:%s)(?![0-9a-f])" % alts, re.I)


FIXED_WORD = checks.FIXED_WORD
IMAGE_DIRS = checks.IMAGE_DIRS
IMAGE_MAX = checks.IMAGE_MAX
ORIGIN_MIN_RATIO = checks.ORIGIN_MIN_RATIO


def firmware_images(workdir, extra):
    return checks.reference_images(workdir, list(extra)).blobs


def check_firmware_strings(console, images):
    """Every fixed string on the console must exist inside a firmware image."""
    return checks.check_firmware_strings(console, images)


def check_receive_buffer(sources):
    """The emulator must not fill its own UART receive buffer."""
    return checks.check_receive_buffer(sources)


def discover_harness(workdir, extra=()):
    here = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "run")
    cands = [os.path.join(here, n) for n in
             ("uart_harness.py", "run_emulator.sh", "run_iteration.sh", "memory_log_observer.py")]
    cands += sorted(glob.glob(os.path.join(workdir, "*.sh")))
    cands += sorted(glob.glob(os.path.join(workdir, "*.py")))
    cands += sorted(glob.glob(os.path.join(workdir, "harness", "*")))
    cands += list(extra or [])
    seen, out = set(), []
    for c in cands:
        real = os.path.realpath(c)
        if os.path.isfile(c) and real not in seen:
            seen.add(real)
            out.append(c)
    return out


def read_lines(path):
    """Guest lines of a console-like file (host diagnostics removed), or None."""
    if not path or not os.path.isfile(path):
        return None
    lines, _dropped = checks.filter_host(read_bytes(path))
    return lines or None


def milestone_token(workdir, name):
    path = os.path.join(workdir, "milestone_tokens.txt")
    for line in read_text(path).splitlines():
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 2 and parts[0].strip() == name:
            return parts[1], (parts[2].strip() if len(parts) > 2 and parts[2].strip() else "uart")
    return None, None


def _iteration_of(path):
    m = re.fullmatch(r"console_(\d+)\.txt", os.path.basename(path or ""))
    return m.group(1) if m else None


def resolve_inputs(workdir, args):
    """Paths of this iteration's console, memory dump, trace and emulator sources."""
    iteration = args.iteration
    console_path = args.console or find_console(workdir, iteration)
    effective = iteration if iteration is not None else _iteration_of(console_path)
    memory_log_path = args.memory_log or (find_memory_log(workdir, effective) if effective is not None else None)
    trace_path = args.trace or (find_trace(workdir, effective) if effective is not None else
                                find_trace(workdir) if not args.console else None)
    if args.emulator:
        sources, skipped = [args.emulator], []
    else:
        sources, skipped = emulator_sources(workdir)
    return console_path, effective, memory_log_path, trace_path, sources, skipped


def source_to_console_item(workdir, args, sources, skipped, guest):
    protected = checks.parse_ranges(args.protected_ranges) if args.protected_ranges else []
    for region in checks.plan_ranges(workdir):
        if region not in protected:
            protected.append(region)
    deadline = time.monotonic() + checks.SCAN_BUDGET
    facts, timed_out, result = [], False, {}
    try:
        facts = checks.analyze_files(sources, deadline)
        result = checks.source_to_console(facts, guest, protected, skipped, deadline)
    except checks.ScanTimeout:
        timed_out = True
    ok, evidence = checks.source_to_console_verdict(result, len(sources), timed_out)
    item = {"n": 1, "blocking": True, "name": "source negative (no output string in the emulator C)",
            "pass": ok, "evidence": evidence, "detail": result or {"timeout": True}}
    return item, facts, timed_out


def firmware_strings_item(workdir, args, guest, effective):
    normalized_path = args.console_normalized or (
        find_normalized(workdir, effective) if (effective is not None or not args.console) else None)
    normalized_lines = read_lines(normalized_path)
    console = guest
    if normalized_lines:
        console = {"lines": normalized_lines, "bytes": b"\n".join(normalized_lines) + b"\n"}
    blobs = checks.reference_images(workdir, [args.container, getattr(args, "kernel", None)],
                                    provenance=args.storage_provenance, manifest=args.storage_layout)
    try:
        result = checks.firmware_strings(console, blobs.blobs, blobs.names, args.shape_budget)
    finally:
        blobs.close()
    result["reference"]["excluded"] = blobs.excluded
    result["reference"]["console"] = os.path.basename(normalized_path) if normalized_lines else "raw guest console"
    item = {"n": 2, "blocking": True, "name": "output provenance (the console's fixed strings are in the firmware)",
            "pass": result["pass"], "evidence": result["evidence"],
            "detail": {k: v for k, v in result.items() if k not in ("pass", "evidence")}}
    return item, (normalized_path if normalized_lines else None)


def receive_buffer_item(args, facts, harness, sources, timed_out):
    if timed_out:
        ok, evidence, result = False, ("the source scan exceeded its time limit - "
                                       "what was not checked does not pass"), {}
    else:
        token = args.input_token or ("getvar:" if args.surface == "fastboot" else None)
        result = checks.receive_buffer(facts, harness, token)
        ok, evidence = checks.receive_buffer_verdict(result, len(sources))
    return {"n": 3, "blocking": True, "name": "input provenance (the emulator does not fill its own receive buffer)",
            "pass": ok, "evidence": evidence, "detail": result}


def chain_trace_item(workdir, args, trace):
    stages = stage_entries(workdir, args.boot_stages)
    if not stages:
        ok, evidence = False, "no stage entry PC from boot_stages.json"
    else:
        seen, order_ok, last = [], True, -1
        for stage in stages:
            match = pc_pattern(stage["pc"], stage.get("arch")).search(trace)
            if not match:
                continue
            seen.append(stage["name"])
            if match.start() < last:
                order_ok = False
            last = match.start()
        ok = len(seen) == len(stages) and order_ok
        evidence = (f"stage entry PCs seen {len(seen)}/{len(stages)}"
                    + (f" (order {' → '.join(seen)})" if ok else ""))
    return {"n": 4, "blocking": False, "name": "chain PC trace (reference)", "pass": ok, "evidence": evidence}


def both_directions_item(args, haystack, negative_lines, report):
    ok_token = args.verify_ok_token or "verify"
    positive = bool(re.search(re.escape(ok_token), haystack, re.I)) and "fail" not in haystack.lower()[-4000:]
    if negative_lines is None:
        ok, evidence = False, ("not proven: the negative test was not run - run an iteration on a storage image with "
                               "one vbmeta byte corrupted by scripts/verify/make_negative_image.py and pass its "
                               "console as --negative-console to see whether verification really runs")
    else:
        rejected = report["negative_test"]["rejected"]
        ok = bool(positive and rejected)
        evidence = f"good image passed={positive}, corrupted image rejected={rejected}"
        if not rejected:
            evidence += " - no new failure line after the corruption (verification may be bypassed)"
    return {"n": 5, "blocking": False, "name": "verification both directions (reference)", "pass": ok,
            "evidence": evidence}


def storage_drive_item(haystack):
    boot_side = any_match([r"EFI PART", r"[Pp]artition", r"GPT", r"\[SCSI\] LU"], haystack)
    kernel_side = any_match(K3_STAGES["partitions_up"], haystack)
    return {"n": 6, "blocking": False, "name": "storage dual drive (reference)",
            "pass": bool(boot_side and kernel_side),
            "evidence": f"bootloader partition access={bool(boot_side)}, kernel enumeration={bool(kernel_side)}"}


def address_windows_item(windows):
    ok = windows["status"] == "present" and windows["windows"] > 0 and windows["security_effect_empty"] == 0
    if windows["status"] == "present":
        undetermined = windows.get("security_effect_undetermined")
        evidence = ("ANALYSIS.md Address windows table: %d window rows, %d empty security_effect rows%s, "
                    "%d rows that say true"
                    % (windows["windows"], windows["security_effect_empty"],
                       (" (%d of them written as undetermined or a guess)" % undetermined) if undetermined else "",
                       windows["security_effect_true"]))
    else:
        evidence = "ANALYSIS.md Address windows table: %s - %s" % (windows["status"], windows["note"])
    return {"n": 8, "blocking": False, "name": "Address windows table (reference)", "pass": ok,
            "evidence": evidence, "detail": windows}


def verify_full(workdir, args):
    """Measure the unified chain."""
    console_path, effective, memory_log_path, trace_path, sources, skipped = resolve_inputs(workdir, args)
    guest = checks.read_guest_console(console_path, memory_log_path)
    trace = read_text(trace_path)
    haystack = guest["bytes"].decode("utf-8", errors="replace") + "\n" + trace
    kernel_token, kernel_channel = milestone_token(workdir, "early_kernel")
    kernel_token = kernel_token or "Linux version"

    item1, facts, timed_out = source_to_console_item(workdir, args, sources, skipped, guest)
    item2, normalized_path = firmware_strings_item(workdir, args, guest, effective)
    harness = discover_harness(workdir, args.harness)
    items = [item1, item2, receive_buffer_item(args, facts, harness, sources, timed_out)]

    ledger = args.bypass_ledger or find_bypass(workdir)
    entries = checks.parse_ledger(read_text(ledger)) if ledger else []
    negative_path = args.negative_console or os.path.join(workdir, "logs", "avb_negative.txt")
    negative_lines = read_lines(negative_path)
    report = checks.bypass_report(workdir, entries, guest, negative_lines, storage_image=args.storage_image,
                                  provenance=args.storage_provenance, manifest=args.storage_layout,
                                  status_tokens=args.status_token or ())
    items.append(chain_trace_item(workdir, args, trace))
    items.append(both_directions_item(args, haystack, negative_lines, report))
    items.append(storage_drive_item(haystack))
    ok, detail = check_bypass(workdir, strict=True, ledger=ledger)
    items.append({"n": 7, "blocking": False, "name": "bypass ledger four fields (reference)",
                  "pass": ok, "evidence": detail})
    windows = checks.address_windows_report(workdir, sources)
    if windows["applicable"]:
        items.append(address_windows_item(windows))

    banner = re.search(re.escape(kernel_token.encode("utf-8")), guest["bytes"]) is not None
    extra = {
        "hay": haystack,
        "verify_bypass": report,
        "address_windows": windows,
        "guest_console": {
            "uart_lines": guest["uart_lines"], "memory_log_lines": guest["memory_log_lines"],
            "host_lines_dropped": guest["host_dropped"],
            "early_kernel_token": kernel_token, "early_kernel_channel": kernel_channel or "memory_log",
            "early_kernel_in_guest_console": banner},
        "inputs": {"memory_log": memory_log_path, "iteration": effective, "skipped_stale": skipped,
                   "harness": [os.path.basename(h) for h in harness],
                   "normalized_console": normalized_path,
                   "bypass_ledger": ledger},
    }
    return items, console_path, trace_path, sources, extra


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("workdir")
    parser.add_argument("--target", default=None, help="bootloader/early-kernel/rootfs (recorded in the verdict)")
    parser.add_argument("--container", default=None,
                        help="the bootloader container, loaded whole")
    parser.add_argument("--kernel", default=None,
                        help="kernel Image, so lines the kernel printed are matched too")
    parser.add_argument("--verify-ok-token", default=None,
                        help="console token that means the firmware's own verification passed")
    parser.add_argument("--emulator", default=None, help="emulator source (auto-discovered if omitted)")
    parser.add_argument("--console", default=None)
    parser.add_argument("--iteration", type=int, default=None,
                        help="which iteration's console_<N>.txt / kernel_<N>.log / run_<N>.log to read "
                             "(default: the highest N in logs)")
    parser.add_argument("--memory-log", default=None,
                        help="the merged memory-dump kernel log; the guest console is the UART "
                             "console plus this (default: logs/kernel_<N>.log)")
    parser.add_argument("--trace", default=None,
                        help="the filtered trace of the iteration. Only logs/run_<N>.log is looked "
                             "for otherwise; another run's trace is never picked up")
    parser.add_argument("--bypass-ledger", default=None,
                        help="the bypass record (default: emulator/bypass_records.md)")
    parser.add_argument("--negative-console", default=None,
                        help="console of an iteration run on a corrupted storage image (make_negative_image.py)")
    parser.add_argument("--boot-stages", default=None, help="boot_stages.json (default: in the workspace)")
    parser.add_argument("--console-normalized", default=None,
                        help="the normalized guest console prepare_evidence.py wrote; check 2 compares "
                             "this one (check 1 always reads the raw guest console)")
    parser.add_argument("--protected-ranges", default=None,
                        help="BASE:SIZE[,...] the emulator must never reference (the pstore region; "
                             "memory_log_plan.json is read too)")
    parser.add_argument("--storage-provenance", default=None, help="storage_provenance.json")
    parser.add_argument("--storage-layout", default=None, help="storage_layout.json")
    parser.add_argument("--storage-image", default=None, help="the storage image (default: storage/storage.img)")
    parser.add_argument("--harness", action="append", default=[],
                        help="extra harness/run script to scan for monitor commands")
    parser.add_argument("--status-token", action="append", default=[],
                        help="extra firmware status token to look for in the guest console")
    parser.add_argument("--shape-budget", type=float, default=checks.SHAPE_BUDGET,
                        help="seconds allowed for the check-2 line-shape comparison")
    parser.add_argument("--watch-list", action="store_true",
                        help="print the stage entry PCs (comma separated, lowercase 0x..) the trace "
                             "watch must look for - the same values item 4 verifies - and exit")
    parser.add_argument("--pc", action="append",
                        help="accepted and ignored: the entry PCs come from boot_stages.json "
                             "(--boot-stages), the one source the trace watch shares")
    parser.add_argument("--surface", default="shell", choices=("shell", "fastboot", "none"),
                        help="the bootloader's interactive surface; none = the bootloader has "
                             "no input surface (the receive-buffer checks then look for an emulator "
                             "that seeds its own receive buffer, with no command token)")
    parser.add_argument("--input-token", default=None,
                        help="the command the host injects; must not appear in the "
                             "emulator sources (fastboot default: getvar:)")
    args = parser.parse_args()

    if args.watch_list:
        print(",".join(hex(st["pc"]) for st in stage_entries(args.workdir, args.boot_stages)))
        return 0

    if not args.container:
        print("verify: --container (the bootloader container) is required", file=sys.stderr)
        return 1
    items, console, trace, sources, extra = verify_full(args.workdir, args)
    kind = storage_kind(extra["hay"])
    storage = k3_stage_report(extra["hay"], kind)

    passes = sum(1 for i in items if i["pass"])
    blocking_items = [i for i in items if i.get("blocking")]
    refs = [i for i in items if not i.get("blocking")]
    bypass = extra.get("verify_bypass") or {}
    checks_ok = all(i["pass"] for i in blocking_items)
    verdict = "VERIFIED" if checks_ok else "UNVERIFIED"
    label = checks.verdict_label(checks_ok, bypass.get("count", 0))
    inputs = {"console": console, "trace": trace, "sources": sources}
    inputs.update(extra.get("inputs") or {})
    result = {
        "flow": "unified",
        "target": args.target,
        "passes": passes,
        "total": len(items),
        "checks_passed": sum(1 for i in blocking_items if i["pass"]),
        "checks_total": len(blocking_items),
        "reference_passed": sum(1 for i in refs if i["pass"]),
        "reference_total": len(refs),
        "verdict": verdict,
        "verdict_label": label,
        "items": items,
        "inputs": inputs,
        "note": ("The three blocking checks only confirm that output and input came from the firmware. "
                 "The rest are reference metrics and do not block the verdict. "
                 "The verifier re-verifies as step 2."),
        "verify_bypass": bypass,
        "address_windows": extra["address_windows"],
        "guest_console": extra["guest_console"],
        "storage_controller": dict(storage, kind=kind),
    }
    if kind == "ufs":
        result["ufs_controller"] = storage

    with open(os.path.join(args.workdir, "provenance_report.json"), "w", encoding="utf-8") as fh:
        json.dump(result, fh, ensure_ascii=False, indent=2)

    json.dump(result, sys.stdout, ensure_ascii=False, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
