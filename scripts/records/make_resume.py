#!/usr/bin/env python3
"""make_resume.py - write RESUME.md when a run stops."""
import argparse
import os
import sys
from datetime import datetime
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib", "run")]
from common import read_json, read_jsonl  # noqa: E402
from stop_conditions import execution_state  # noqa: E402


def esc(text):
    """Make a value safe inside a markdown table cell."""
    s = "" if text is None else str(text)
    return s.replace("|", "\\|").replace("\n", " ").strip()


def first_line(text, limit=90):
    s = (text or "").strip().splitlines()
    if not s:
        return ""
    head = s[0]
    more = " …" if (len(s) > 1 or len(head) > limit) else ""
    return esc(head[:limit]) + more


def moved(rows):
    """Per row: did the execution_state differ from the row before it?"""
    out = []
    prev = None
    for row in rows:
        sig = execution_state(row)
        out.append(None if prev is None else (sig != prev))
        prev = sig
    return out


def section_where(obs, milestone_list):
    lines = ["## 1. How far it got", ""]
    if not obs:
        lines += ["**No execution_record.json** - no iteration ever finished, or",
                  "the workspace is elsewhere. The items below cannot be judged.", ""]
        return lines
    reached = obs.get("milestones_reached") or []
    best = obs.get("best_progress") or {}
    milestones = []
    for milestone in (milestone_list or []):
        milestones.append(f"~~{milestone}~~" if milestone in reached else f"**{milestone}**")
    lines += [
        "| Item | Value |", "|---|---|",
        f"| Goal | {esc(obs.get('goal'))} |",
        f"| Milestone list | {' → '.join(milestones) if milestones else '(not given)'} |",
        f"| Milestones reached | {esc(', '.join(reached)) if reached else 'none'} |",
        f"| Best milestone | {esc(obs.get('best_milestone')) or 'none'} |",
        f"| Deepest boot | {esc(best.get('uniq'))} distinct console lines (iteration {esc(best.get('iteration'))}) |",
        f"| Last iteration | {esc(obs.get('iteration'))} |",
        f"| Stopped | {'yes' if obs.get('stop') else 'no'} - {esc(obs.get('stop_reason')) or 'no reason'} |",
        "",
    ]
    if obs.get("timeout_bound"):
        lines += ["> `timeout_bound=true` - running longer produced more console.",
                  "> The wall is **our run time**, not the firmware. Do not send a fixer.", ""]
    return lines


def channel_log_lines(obs):
    """Where the last iteration's kernel and host logs are, when it had them."""
    chan = obs.get("channels") or {}
    out = []
    if obs.get("kernel_log"):
        out.append(f"- Kernel log (memory-dump channel, guest evidence, {esc(chan.get('kernel_lines', '?'))} lines): "
                   f"`{esc(obs.get('kernel_log'))}`")
    if obs.get("host_log"):
        out.append("- Host log (what the emulator said, not guest evidence, "
                   f"{esc(chan.get('host_lines', '?'))} lines): "
                   f"`{esc(obs.get('host_log'))}`")
    shape = obs.get("task_regex")
    if isinstance(shape, dict):
        rejected = shape.get("rejected")
        if isinstance(rejected, dict) and rejected.get("pattern"):
            out.append(f"- Kernel task shape: the given `{esc(rejected.get('pattern'))}` was too loose and not used; "
                       f"judged by the default shape ({esc('; '.join(rejected.get('problems') or []))})")
        elif shape.get("custom"):
            out.append(f"- Kernel task shape: judged by the custom `{esc(shape.get('pattern'))}`"
                       + (" (it matches every ring line, so whether it separates bootloader lines from kernel lines "
                          "is not confirmed)"
                          if shape.get("discriminates") is False else ""))
    return out


def section_why(obs):
    lines = ["## 2. Why it stopped there - last execution state", ""]
    if not obs:
        return lines + ["(no execution_record.json)", ""]
    lines += [
        "| Item | Value |", "|---|---|",
        f"| First exception type | {esc(obs.get('origin_type'))} |",
        f"| ESR | `{esc(obs.get('origin_esr'))}` |",
        f"| FAR (cause) | `{esc(obs.get('origin_far'))}` |",
        f"| ELR (cause) | `{esc(obs.get('origin_elr'))}` |",
        f"| Exceptions | {esc(obs.get('exceptions'))} |",
        f"| Stalled iterations | {esc(obs.get('stall_count'))} |",
        f"| A↔B oscillation | {'yes' if obs.get('oscillating') else 'no'} |",
        f"| Futile changes | {esc(obs.get('futile_changes'))} |",
        f"| Layer review needed | {'yes' if obs.get('needs_layer_review') else 'no'} |",
        "",
        "Evidence logs:", "",
        f"- First exception block: `{esc(obs.get('origin_block'))}`",
        f"- Console: `{esc(obs.get('console'))}`",
        f"- Trace: `{esc(obs.get('trace'))}`",
    ]
    lines += channel_log_lines(obs) + [""]
    if obs.get("far") not in (None, "none"):
        lines += ["> The last FAR/ELR (`%s` / `%s`) are **the position of the recursion, not the cause.**"
                  % (esc(obs.get("far")), esc(obs.get("elr"))),
                  "> Do not use them as diagnostic input - the origin above is the cause.", ""]
    return lines


def section_blockers(blockers, obs):
    lines = ["## 3. Hard blockers (detected as fact)", ""]
    rows = list(blockers)
    for code in (obs or {}).get("blockers") or []:
        if not any(b.get("code") == code for b in rows):
            rows.append({"code": code, "detail": "(recorded in the execution record only)"})
    if not rows:
        return lines + ["None. Nothing was judged structurally unreachable.", ""]
    lines += ["| Code | Detail | Time |", "|---|---|---|"]
    for b in rows:
        lines.append(f"| `{esc(b.get('code'))}` | {esc(b.get('detail'))} | {esc(b.get('ts'))} |")
    return lines + [""]


def section_tried(iterations):
    lines = ["## 4. Every change tried - did it move the execution state", ""]
    if not iterations:
        return lines + ["No `iterations.jsonl` - no iteration was recorded.", ""]
    mv = moved(iterations)
    lines += ["| # | Iteration | Boot hang | Fixer | Change | Effect | Execution state moved | Why that change |",
              "|---|---|---|---|---|---|---|---|"]
    for i, row in enumerate(iterations):
        n = row.get("iteration")
        m = mv[i]
        mark = "—" if m is None else ("**moved**" if m else "unchanged")
        why = row.get("rationale")
        why = esc(why) if why else ("⚠ **not recorded**" if row.get("fixer") else "—")
        lines.append(
            f"| {i + 1} | {esc(n)} | {esc(row.get('category'))} | {esc(row.get('fixer'))} "
            f"| `{esc(row.get('change_key'))}` | {esc(row.get('effect'))} | {mark} | {why} |")
    unexplained = sum(1 for r in iterations if r.get("fixer") and not r.get("rationale"))
    lines.append("")
    if unexplained:
        lines += [f"> ⚠ **{unexplained} iterations were recorded without a reason.** Nobody can trace why",
                  "> those changes were made. A fixer must always leave a `rationale`.", ""]
    return lines


def section_resolutions(res):
    lines = ["## 5. Boot hangs cleared", ""]
    if not res:
        return lines + ["No resolution recorded.", ""]
    lines += ["| Boot hang | Attempts | Resolution | Evidence | Iteration |", "|---|---|---|---|---|"]
    for r in res:
        lines.append(f"| `{esc(r.get('stop'))}` | {esc(r.get('tried'))} | {esc(r.get('fix'))} "
                     f"| {esc(r.get('evidence'))} | {esc(r.get('iterations'))} |")
    return lines + [""]


def section_left(workdir, iterations, resolutions):
    lines = ["## 6. Means not yet tried", ""]
    solved = {r.get("stop") for r in resolutions}
    NOT_A_STOP = {"reached", "unknown", "none", None, ""}
    seen, open_stops = set(), []
    for row in iterations:
        cat = row.get("category")
        if cat and cat not in seen:
            seen.add(cat)
            if cat not in solved and cat not in NOT_A_STOP:
                open_stops.append(cat)
    if open_stops:
        lines += ["**Open boot hangs** (categories with no resolution recorded):", ""]
        lines += [f"- `{esc(c)}`" for c in open_stops] + [""]
    else:
        lines += ["No category is left open.", ""]

    return lines


def section_prompts(prompts):
    lines = ["## 7. User instructions", ""]
    if not prompts:
        return lines + ["No user input recorded (autonomous runs only, or not wired yet).", ""]
    lines += ["| Time | phase | iteration | Input (first line) |", "|---|---|---|---|"]
    for p in prompts:
        lines.append(f"| {esc(p.get('ts'))} | {esc(p.get('phase'))} | {esc(p.get('iteration'))} "
                     f"| {first_line(p.get('text'))} |")
    return lines + ["", "> The full text is in `prompts.jsonl` and the `[PROMPT]` blocks of `JOURNAL.md`.", ""]


def section_resume(workdir, obs, command):
    lines = ["## 8. Resume", ""]
    stop_reason = (obs or {}).get("stop_reason")
    if stop_reason:
        lines += [f"Stop code: `{esc(stop_reason)}`", ""]
        if str(stop_reason).startswith("BLOCKED_"):
            lines += ["> This code means **structurally unreachable**. Resuming with the same goal stops",
                      "> at the same place. Lower the goal, or overturn the blocker with a derivation.", ""]
        elif stop_reason == "EXHAUSTED":
            lines += ["> Attempts are exhausted. **Resuming without a new fact gives the same result**.",
                      "> Without a firmware-analyzer re-analysis or a new fixer it only spends iterations.", ""]
        else:
            lines += ["> A runtime limit - not unreachable. Resuming as is continues the run.", ""]
    lines += ["```bash", f"{command}", "```", ""]
    lines += ["Before resuming, read the `Execution state moved = unchanged` rows of §4. Those changes give",
              "**the same result if tried again**, and the workflow rejects an identical `change_key`.", ""]
    return lines


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("workdir")
    ap.add_argument("--milestones", default="", help="comma-separated milestone list")
    ap.add_argument("--command", default="/bootweaver:start",
                    help="one-line command to resume with")
    args = ap.parse_args()
    wd = args.workdir

    obs = read_json(os.path.join(wd, "execution_record.json"))
    iterations = read_jsonl(os.path.join(wd, "iterations.jsonl"))
    blockers = read_jsonl(os.path.join(wd, "blockers.jsonl"))
    resolutions = read_jsonl(os.path.join(wd, "resolutions.jsonl"))
    prompts = read_jsonl(os.path.join(wd, "prompts.jsonl"))
    milestone_list = [x.strip() for x in args.milestones.split(",") if x.strip()]

    now = datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
    out = [
        f"# RESUME — {os.path.basename(os.path.abspath(wd))}",
        "",
        "> **Generated automatically** on a stop. Do not edit it by hand - the next stop overwrites it.",
        "> A stop is a handover, not an abort. Below is everything the handover needs.",
        f"> Generated: {now}",
        "",
    ]
    out += section_where(obs, milestone_list)
    out += section_why(obs)
    out += section_blockers(blockers, obs)
    out += section_tried(iterations)
    out += section_resolutions(resolutions)
    out += section_left(wd, iterations, resolutions)
    out += section_prompts(prompts)
    out += section_resume(wd, obs, args.command)

    path = os.path.join(wd, "RESUME.md")
    os.makedirs(wd, exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(out).rstrip() + "\n")
    print(f"make_resume: {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
