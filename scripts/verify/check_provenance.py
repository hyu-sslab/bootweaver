#!/usr/bin/env python3
"""Provenance checks CLI and import facade.

Usage:
  check_provenance.py ledger <workdir> [--ledger FILE] [--baseline FILE]   bypass-record check, exit 1 on issues
  check_provenance.py scan --console FILE SRC...                           source-to-console check
"""
import argparse
import json
import os
import sys
import time

from provenance.analysis_facts import (
    STATIC_NAME,
    address_window_tables,
    address_windows_report,
    hash_engine_reason,
    hash_engine_state,
    is_mixed_arch,
    parse_hash_engine_rows,
)
from provenance.bypass_records import (
    HASH_WORDS,
    VERIFY_WORDS,
    find_ledger,
    ledger_issues,
    parse_ledger,
    scan_tags,
)
from provenance.c_lexer import SCAN_BUDGET, ScanTimeout
from provenance.emulator_sources import resolve_sources
from provenance.firmware_strings import (
    FIXED_WORD,
    GUNZIP_CAP,
    IMAGE_DIRS,
    IMAGE_MAX,
    ORIGIN_MIN_RATIO,
    SHAPE_BUDGET,
    STORAGE_NAME,
    check_firmware_strings,
    firmware_strings,
    load_storage_kinds,
    reference_images,
)
from provenance.guest_console import ConsoleView, filter_host, read_guest_console
from provenance.receive_buffer import (
    check_receive_buffer,
    receive_buffer,
    receive_buffer_verdict,
    scan_monitor,
)
from provenance.report import (
    bypass_count_text,
    bypass_report,
    gpt_partitions,
    negative_result,
    read_status_tokens,
    verdict_label,
)
from provenance.source_analysis import analyze_files
from provenance.source_to_console import (
    check_source_to_console,
    parse_ranges,
    plan_ranges,
    source_to_console,
    source_to_console_verdict,
)

__all__ = [
    "FIXED_WORD", "GUNZIP_CAP", "HASH_WORDS", "IMAGE_DIRS", "IMAGE_MAX",
    "ORIGIN_MIN_RATIO", "SCAN_BUDGET", "SHAPE_BUDGET", "STATIC_NAME", "STORAGE_NAME", "VERIFY_WORDS",
    "ConsoleView", "ScanTimeout", "address_window_tables", "address_windows_report",
    "analyze_files", "bypass_count_text", "bypass_report", "check_firmware_strings",
    "check_receive_buffer", "check_source_to_console", "filter_host", "find_ledger",
    "firmware_strings", "gpt_partitions", "hash_engine_reason", "hash_engine_state",
    "is_mixed_arch", "ledger_issues", "load_storage_kinds", "negative_result",
    "parse_hash_engine_rows", "parse_ledger", "parse_ranges", "plan_ranges",
    "read_guest_console", "read_status_tokens", "receive_buffer", "receive_buffer_verdict",
    "reference_images", "resolve_sources", "scan_monitor", "scan_tags", "source_to_console",
    "source_to_console_verdict", "verdict_label",
]


def read_ledger(path: str) -> list:
    with open(path, encoding="utf-8", errors="replace") as handle:
        return parse_ledger(handle.read())


def command_ledger(args: argparse.Namespace) -> int:
    path = args.ledger or find_ledger(args.workdir)
    if not path:
        print(json.dumps({"ledger": None, "entries": 0, "issues": [], "ok": True}, ensure_ascii=False))
        return 0
    entries = read_ledger(path)
    baseline = read_ledger(args.baseline) if args.baseline and os.path.isfile(args.baseline) else None
    built, _skipped = resolve_sources(args.workdir)
    hash_state = hash_engine_state(args.workdir)
    issues = ledger_issues(entries, scan_tags(built), baseline, hash_engine=hash_state)
    print(json.dumps({"ledger": path, "entries": len(entries), "issues": issues, "ok": not issues,
                      "hash_engine": {"status": hash_state["status"], "line": hash_state["line"]}},
                     ensure_ascii=False))
    return 0 if not issues else 1


def command_scan(args: argparse.Namespace) -> int:
    console = read_guest_console(args.console, args.memory_log)
    deadline = time.monotonic() + SCAN_BUDGET
    try:
        facts = analyze_files(args.sources, deadline)
        result = source_to_console(facts, console, parse_ranges(args.protected_ranges), deadline=deadline)
    except ScanTimeout:
        print(json.dumps({"ok": False, "timeout": True}, ensure_ascii=False))
        return 1
    ok, evidence = source_to_console_verdict(result, len(args.sources))
    print(json.dumps({"ok": ok, "evidence": evidence, **result}, ensure_ascii=False, indent=2))
    return 0 if ok else 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd")
    ledger = sub.add_parser("ledger", help="check the bypass records of a workdir")
    ledger.add_argument("workdir")
    ledger.add_argument("--ledger", default=None)
    ledger.add_argument("--baseline", default=None,
                        help="the records before this iteration; only new or edited entries are checked")
    ledger.set_defaults(handler=command_ledger)
    scan = sub.add_parser("scan", help="run the source-to-console check")
    scan.add_argument("--console", required=True)
    scan.add_argument("--memory-log", default=None)
    scan.add_argument("--protected-ranges", default=None)
    scan.add_argument("sources", nargs="+")
    scan.set_defaults(handler=command_scan)
    args = parser.parse_args(argv)
    if not getattr(args, "handler", None):
        parser.print_help()
        return 2
    return args.handler(args)


if __name__ == "__main__":
    sys.exit(main())
