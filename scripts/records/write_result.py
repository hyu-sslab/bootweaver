#!/usr/bin/env python3
"""write_result.py - write <workspace>/RESULT.md from the workflow's run summary and the workspace records."""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib", "verify")]
from common import read_json  # noqa: E402

try:
    from provenance.bypass_records import parse_ledger  # noqa: E402
except ImportError:
    parse_ledger = None

PATCH_KINDS = ("P", "I")
SUBSTITUTION_KINDS = ("M", "V", "H")
CATEGORY_ORDER = ("substitution", "patch", "bypass", "unclassified")


def cell(value: object) -> str:
    """A value made safe for one markdown table cell."""
    text = "" if value is None else str(value)
    return text.replace("|", "\\|").replace("\n", " ").strip() or "-"


def read_summary(source: str) -> dict:
    """The run summary JSON from a file path, or from stdin when source is '-'."""
    text = sys.stdin.read() if source == "-" else Path(source).read_text(encoding="utf-8")
    data = json.loads(text or "{}")
    if not isinstance(data, dict):
        raise ValueError("the run summary must be a JSON object")
    return data


def evidence_path(workspace: Path, milestone: str, summary: dict) -> str:
    """Where the evidence for a milestone lives, relative to the workspace."""
    iteration = summary.get("evidence_iteration")
    basis = summary.get("early_kernel_basis") or {}
    if milestone == "early_kernel":
        iteration = basis.get("iteration") or iteration
        if basis.get("channel") == "memory_log":
            relative = f"logs/kernel_{iteration}.log"
        else:
            relative = f"logs/console_{iteration}.txt"
    elif iteration:
        relative = f"logs/console_{iteration}.txt"
    else:
        return "-"
    missing = "" if (workspace / relative).exists() else " (missing)"
    return f"`{relative}`{missing}"


def early_kernel_note(summary: dict) -> str:
    """What the early_kernel milestone rests on, in words."""
    basis = summary.get("early_kernel_basis")
    if not basis:
        return ""
    banner = {
        "observed": "kernel banner observed",
        "not_observed": "kernel banner not observed (an alternate kernel line decided it)",
        "unverified": "kernel banner not verified (plain UART string match)",
    }.get(basis.get("banner"), "kernel banner unrecorded")
    return f"{basis.get('channel') or 'unrecorded'} channel, {banner}"


def classify(entry: dict) -> str:
    """substitution | patch | bypass | unclassified, from the entry's Meta line."""
    meta = entry.get("meta") or {}
    kind = meta.get("kind") or ""
    if "F" in (meta.get("mark") or []) or kind == "S":
        return "bypass"
    if kind in PATCH_KINDS:
        return "patch"
    if kind in SUBSTITUTION_KINDS:
        return "substitution"
    return "unclassified"


def ledger_entries(workspace: Path) -> list[dict] | None:
    """Parsed bypass records, or None when the ledger does not exist."""
    ledger = workspace / "emulator" / "bypass_records.md"
    if not ledger.is_file():
        return None
    text = ledger.read_text(encoding="utf-8", errors="replace")
    if parse_ledger is not None:
        return parse_ledger(text)
    return [{"heading": line.lstrip("#").strip(), "id": None, "fields": {}, "meta": {}}
            for line in text.splitlines() if line.startswith("#")]


def verdict_line(summary: dict) -> str:
    """The provenance verdict with its verification-bypass count."""
    verdict = summary.get("verdict")
    if not verdict:
        return "not measured (the run stopped before verification)"
    label = summary.get("verdict_label")
    count = summary.get("verification_bypasses") or 0
    if not label:
        passed = verdict == "VERIFIED"
        label = "VERIFIED (provenance checks passed)" if passed else "UNVERIFIED (provenance checks failed)"
        if count:
            label += f" · {count} verification bypass{'es' if count != 1 else ''} · verify_ok: reached_bypassed"
    return label


def overview(workspace: Path, summary: dict) -> list[str]:
    stop = summary.get("stop_reason")
    bypasses = summary.get("verification_bypasses")
    negative = summary.get("negative_test") or {}
    negative_text = ("run" if negative.get("performed") else f"not run ({negative.get('reason')})") \
        if negative else "not run"
    return [
        f"# Result: {workspace.name}",
        "",
        "| Item | Value |",
        "|---|---|",
        f"| Execution goal | {cell(summary.get('goal'))} |",
        f"| Outcome | {cell('stopped: ' + stop if stop else 'completed')} |",
        f"| Provenance verdict | {cell(verdict_line(summary))} |",
        f"| Verification bypasses | {cell('not assessed' if bypasses is None else bypasses)} |",
        f"| Negative-image test | {cell(negative_text)} |",
        f"| Iterations | {cell(summary.get('iterations_run'))} |",
        "",
    ]


def milestones(workspace: Path, summary: dict) -> list[str]:
    states = summary.get("milestone_states") or {}
    lines = ["## Milestones", "", "| Milestone | State | Evidence |", "|---|---|---|"]
    for milestone in summary.get("goals") or list(states):
        state = states.get(milestone, "not_reached")
        evidence = evidence_path(workspace, milestone, summary) if state != "not_reached" else "-"
        if milestone == "early_kernel" and state != "not_reached" and early_kernel_note(summary):
            evidence += f" - {early_kernel_note(summary)}"
        lines.append(f"| `{milestone}` | {state} | {evidence} |")
    return lines + [""]


def applied_changes(workspace: Path) -> list[str]:
    entries = ledger_entries(workspace)
    lines = ["## Applied changes", ""]
    if entries is None:
        return lines + ["No bypass records (`emulator/bypass_records.md` does not exist).", ""]
    counts = {name: 0 for name in CATEGORY_ORDER}
    rows = []
    for entry in entries:
        category = classify(entry)
        counts[category] += 1
        meta = entry.get("meta") or {}
        target = " ".join((entry.get("fields") or {}).get("Target") or [])
        rows.append(f"| {cell(entry.get('id'))} | {category} | {cell(meta.get('kind'))} | "
                    f"{cell(','.join(meta.get('mark') or []))} | {cell(target or entry.get('heading'))} |")
    lines.append(", ".join(f"{counts[name]} {name}" for name in CATEGORY_ORDER) +
                 ". Full records: [emulator/bypass_records.md](emulator/bypass_records.md).")
    lines += ["", "| Id | Category | Kind | Mark | Target |", "|---|---|---|---|---|"] + rows
    return lines + [""]


def reproduce(workspace: Path, summary: dict) -> list[str]:
    goal = summary.get("goal") or "early-kernel"
    lines = ["## Reproduce", "",
             f"- Resume or rerun from the project directory: `/bootweaver:start {goal}`",
             f"- Assemble the reproduction artifact: `/bootweaver:export {workspace.name}`"]
    if (workspace / "artifact" / "run.sh").is_file():
        lines.append(f"- Run the exported emulator: `cd {workspace}/artifact && bash run.sh`")
    if summary.get("stop_reason"):
        lines.append("- What was tried and what is left: [RESUME.md](RESUME.md)")
    return lines + [""]


def render(workspace: Path, summary: dict) -> str:
    report = read_json(workspace / "provenance_report.json", {}) or {}
    if not summary.get("verdict_label") and isinstance(report, dict) and summary.get("verdict"):
        summary = {**summary, "verdict_label": report.get("verdict_label")}
    parts = overview(workspace, summary) + milestones(workspace, summary) + \
        applied_changes(workspace) + reproduce(workspace, summary)
    return "\n".join(parts)


def main() -> int:
    parser = argparse.ArgumentParser(description="Write <workspace>/RESULT.md from the run summary.")
    parser.add_argument("workspace", type=Path, help="workspace directory")
    parser.add_argument("--summary", default="-", help="run summary JSON file, or - for stdin (default)")
    args = parser.parse_args()
    if not args.workspace.is_dir():
        print(f"write_result.py: workspace not found: {args.workspace}", file=sys.stderr)
        return 2
    try:
        summary = read_summary(args.summary)
    except (OSError, ValueError) as error:
        print(f"write_result.py: unreadable run summary: {error}", file=sys.stderr)
        return 2
    out = args.workspace / "RESULT.md"
    out.write_text(render(args.workspace, summary), encoding="utf-8")
    print(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
