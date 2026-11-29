#!/usr/bin/env python3
"""Print a family's SoC profile (boot-hang tables and runbook) from its profile as JSON.

Usage: soc_profile.py <family name | profile path>
Exit codes: 0 read, 1 usage error, 2 profile unreadable.
"""
import argparse
import json
import os
import re
import sys
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib",)]
from common import PLUGIN_ROOT, profile_list, profile_path, profile_scalar  # noqa: E402

ROOT = str(PLUGIN_ROOT)
FAMILY_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")
RE_BOOT_HANGS = re.compile(r"^boot_hangs:[ \t]*\[(.*?)\][ \t]*(?:#.*)?$", re.M)
RE_RUNBOOK = re.compile(r"^runbook:[ \t]*(.*?)[ \t]*$", re.M)
RE_NAME = re.compile(r"^name:[ \t]*(.*?)[ \t]*$", re.M)


def parse_profile(text: str) -> tuple[str, list[str], str]:
    """(name, boot-hang tables, runbook) from a profile; missing keys are empty."""
    text = text.replace("\r\n", "\n")
    match = RE_BOOT_HANGS.search(text)
    knowledge = profile_list(match.group(1)) if match else []
    match = RE_RUNBOOK.search(text)
    runbook = profile_scalar(match.group(1)) if match else ""
    match = RE_NAME.search(text)
    name = profile_scalar(match.group(1)) if match else ""
    return name, knowledge, runbook


def is_path(arg: str) -> bool:
    return "/" in arg or "\\" in arg or os.sep in arg or arg.lower().endswith((".yaml", ".yml"))


def display_path(path: str) -> str:
    """Plugin files relative to the plugin root, others absolute."""
    full = os.path.abspath(path)
    try:
        relative = os.path.relpath(full, ROOT)
    except ValueError:
        return full
    return full if relative.startswith("..") else relative.replace(os.sep, "/")


def soc_profile_for(arg: str) -> tuple[dict, int]:
    """(result, exit code); the result keeps the same shape on failure."""
    note = None
    if is_path(arg):
        path = arg
        family = os.path.splitext(os.path.basename(path))[0]
    else:
        family = arg
        path = str(profile_path(arg))
        if not FAMILY_NAME.match(arg) or not os.path.isfile(path):
            note = f"no profile for family '{arg}' (profiles/{arg}.yaml); using generic"
            family = "generic"
            path = str(profile_path("generic"))
    result = {"family": family, "profile": display_path(path), "boot_hangs": [], "runbook": ""}
    if note:
        result["note"] = note
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except (OSError, UnicodeDecodeError) as exc:
        result["error"] = f"cannot read profile: {path} ({exc.__class__.__name__}: {exc})"
        return result, 2
    name, knowledge, runbook = parse_profile(text)
    if is_path(arg) and name:
        result["family"] = name
    result["boot_hangs"] = knowledge
    result["runbook"] = runbook
    missing = [p for p in knowledge + ([runbook] if runbook else []) if not os.path.isfile(os.path.join(ROOT, p))]
    if missing:
        result["missing"] = missing
    return result, 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("family", nargs="?", help="family name (profiles/<name>.yaml) or a profile path")
    args = parser.parse_args()
    if not args.family:
        parser.print_usage(sys.stderr)
        return 1
    result, code = soc_profile_for(args.family)
    print(json.dumps(result, ensure_ascii=False))
    if code:
        sys.stderr.write(f"[bootweaver] profile: {result.get('error', '')}\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
