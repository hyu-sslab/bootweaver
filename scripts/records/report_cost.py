#!/usr/bin/env python3
"""report_cost.py - turn the recorded measurements into a run analysis."""
import argparse
import json
import os
import sys
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib", "run")]
from common import read_json, read_jsonl  # noqa: E402
from stop_conditions import execution_state  # noqa: E402

PHASE_ORDER = ["Start", "Analyze", "Build", "Repair", "Run", "Verify", "Export"]


def input_slots(workdir):
    """The INPUT.md slot table, so the report can name what was analysed."""
    path = os.path.join(workdir, "INPUT.md")
    slots = {}
    if not os.path.exists(path):
        return slots
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = [p.strip() for p in line.strip().strip("|").split("|")]
            if len(parts) == 2 and parts[0] and not parts[0].startswith("-"):
                slots.setdefault(parts[0], parts[1])
    return slots


def hms(seconds):
    if seconds is None:
        return "-"
    seconds = int(seconds)
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    if h:
        return f"{h}h {m}m {s}s"
    if m:
        return f"{m}m {s}s"
    return f"{s}s"


def pct(part, whole):
    if not whole:
        return "-"
    return f"{100.0 * part / whole:.1f}%"


def thousands(value):
    return "-" if value is None else f"{int(value):,}"


def cell(text, width=None):
    """Table-cell safe: a pipe inside a value would shift every later column."""
    text = "-" if text is None else str(text)
    text = text.replace("|", "\\|").replace("\n", " ")
    if width and len(text) > width:
        text = text[: width - 1] + "…"
    return text


def split_series(iterations):
    """Group iterations into execution series."""
    series, current, last = [], [], None
    for row in iterations:
        number = row.get("iteration")
        if last is not None and isinstance(number, int) and number <= last:
            series.append(current)
            current = []
        current.append(row)
        if isinstance(number, int):
            last = number
    if current:
        series.append(current)
    return series


NON_ITERATION_PHASES = ("Analyze", "Build", "Verify", "Export")


def stage_intervals(metrics):
    events = [m for m in metrics if isinstance(m.get("epoch"), int)]
    events.sort(key=lambda m: m["epoch"])
    spans, prev, last_total = [], None, None
    for row in events:
        here = row.get("tokens_total")
        tokens = 0
        if isinstance(here, int):
            tokens = here - last_total if isinstance(last_total, int) else here
            tokens = max(tokens, 0)
            last_total = here
        if prev is not None and row.get("phase") in NON_ITERATION_PHASES:
            spans.append({"start": prev["epoch"], "end": row["epoch"],
                          "phase": row.get("phase"), "tokens": tokens})
        prev = row
    return spans


def overlap(spans, start, end):
    """Seconds and tokens of stage work inside an iteration's window."""
    if not isinstance(start, int) or not isinstance(end, int) or end <= start:
        return 0, 0
    seconds = tokens = 0
    for span in spans:
        lo, hi = max(span["start"], start), min(span["end"], end)
        if hi <= lo:
            continue
        seconds += hi - lo
        width = span["end"] - span["start"]
        tokens += span["tokens"] * (hi - lo) / width if width else span["tokens"]
    return seconds, int(tokens)


def annotate_iterations(iterations, metrics):
    """Attach duration, token cost, signature and effect-on-execution-state."""
    prior = None
    for row in metrics:
        if row.get("event") in ("build_end", "analyze_end", "session_start"):
            if isinstance(row.get("epoch"), int):
                prior = row
    baseline_epoch = prior.get("epoch") if prior else None
    baseline_tokens = prior.get("tokens_total") if prior else None
    spans = stage_intervals(metrics)

    series = split_series(iterations)
    multi = len(series) > 1
    series_of, position = {}, 0
    for number, block in enumerate(series, 1):
        for _ in block:
            series_of[position] = number
            position += 1

    signatures = [execution_state(r) for r in iterations]
    out = []
    for i, row in enumerate(iterations):
        prev_epoch = iterations[i - 1].get("epoch") if i else baseline_epoch
        prev_tokens = iterations[i - 1].get("tokens_total") if i else baseline_tokens
        epoch = row.get("epoch")
        tokens = row.get("tokens_total")

        raw_duration = (epoch - prev_epoch) if (isinstance(epoch, int)
                                                and isinstance(prev_epoch, int)) else None
        raw_cost = (tokens - prev_tokens) if (isinstance(tokens, int)
                                              and isinstance(prev_tokens, int)) else None
        stage_seconds, stage_tokens = overlap(spans, prev_epoch, epoch)
        duration = max(raw_duration - stage_seconds, 0) if raw_duration is not None else None
        cost = max(raw_cost - stage_tokens, 0) if raw_cost is not None else None
        moved = None
        if row.get("effect") == "applied" and i + 1 < len(iterations):
            moved = signatures[i + 1] != signatures[i]

        out.append({
            "index": i,
            "iteration": row.get("iteration"),
            "series": series_of.get(i, 1),
            "label": (f"{series_of.get(i, 1)}-{row.get('iteration')}" if multi
                      else str(row.get("iteration"))),
            "goal": row.get("goal"),
            "signature": signatures[i],
            "category": row.get("category"),
            "fixer": row.get("fixer"),
            "change_key": row.get("change_key"),
            "effect": row.get("effect"),
            "rationale": row.get("rationale"),
            "rationale_missing": row.get("rationale_missing"),
            "analyst_new_facts": row.get("analyst_new_facts"),
            "fixer_no_new_change": row.get("fixer_no_new_change"),
            "origin_esr": row.get("state_origin_esr"),
            "origin_far": row.get("state_origin_far"),
            "origin_elr": row.get("state_origin_elr"),
            "milestone": row.get("state_milestone"),
            "uniq": row.get("state_console_unique"),
            "bytes": row.get("state_console_bytes"),
            "exceptions": row.get("state_exceptions"),
            "epoch": epoch,
            "duration_s": duration,
            "tokens": cost,
            "raw_duration_s": raw_duration,
            "stage_seconds": stage_seconds,
            "stage_tokens": stage_tokens,
            "tokens_total": tokens,
            "moved_execution_state": moved,
            "ts": row.get("ts"),
        })
    return out


def phase_costs(metrics):
    """Attribute each interval between stage events to the stage that ended it."""
    events = [m for m in metrics if isinstance(m.get("epoch"), int)]
    events.sort(key=lambda m: m["epoch"])
    stats = {}
    prev = None
    last_total = None
    for row in events:
        phase = row.get("phase") or "other"
        entry = stats.setdefault(phase, {"seconds": 0, "tokens": 0, "events": 0})
        entry["events"] += 1
        if prev is not None:
            entry["seconds"] += row["epoch"] - prev["epoch"]
        here = row.get("tokens_total")
        if isinstance(here, int):
            if isinstance(last_total, int):
                if here >= last_total:
                    entry["tokens"] += here - last_total
            else:
                entry["tokens"] += here
            last_total = here
        prev = row
    return stats


def group_by_signature(annotated):
    """Iterations that shared one boot hang, with what the run spent on it."""
    groups = {}
    for row in annotated:
        key = row["signature"]
        entry = groups.setdefault(key, {
            "signature": key, "iterations": [], "seconds": 0, "tokens": 0,
            "categories": [], "changes": [], "fixers": [],
        })
        entry["iterations"].append(row["label"])
        entry["seconds"] += row["duration_s"] or 0
        entry["tokens"] += row["tokens"] or 0
        for field, bucket in (("category", "categories"),
                              ("change_key", "changes"), ("fixer", "fixers")):
            value = row.get(field)
            if value and value not in entry[bucket]:
                entry[bucket].append(value)
    return sorted(groups.values(), key=lambda g: (-g["seconds"], -len(g["iterations"])))


def stall_stretches(annotated, minimum=2):
    """Consecutive iterations with an identical boot hang, and what ended each."""
    stretches, start = [], 0
    for i in range(1, len(annotated) + 1):
        same = (i < len(annotated)
                and annotated[i]["signature"] == annotated[start]["signature"])
        if same:
            continue
        length = i - start
        if length >= minimum:
            block = annotated[start:i]
            stretches.append({
                "from_iteration": block[0]["label"],
                "to_iteration": block[-1]["label"],
                "iterations": length,
                "seconds": sum(r["duration_s"] or 0 for r in block),
                "tokens": sum(r["tokens"] or 0 for r in block),
                "signature": block[0]["signature"],
                "categories": sorted({r["category"] for r in block if r["category"]}),
                "changes": [r["change_key"] for r in block if r["change_key"]],
                "escaped_by": (annotated[i]["change_key"] if i < len(annotated) else None),
                "escaped_at_iteration": (annotated[i]["label"] if i < len(annotated) else None),
            })
        start = i
    return sorted(stretches, key=lambda s: -s["seconds"])


def depth_jumps(annotated):
    """Iterations where the boot went measurably deeper."""
    jumps, best = [], 0
    for row in annotated:
        uniq = row.get("uniq") or 0
        if uniq > best:
            jumps.append({"iteration": row["label"], "uniq": uniq, "gain": uniq - best,
                          "change_key": row["change_key"], "category": row["category"]})
            best = uniq
    return sorted(jumps, key=lambda j: -j["gain"])


def finding(title, observation, cost, evidence, resolution="-"):
    return {"title": title, "observation": observation, "cost": cost,
            "resolution": resolution, "evidence": evidence}


def stall_findings(stretches, total_seconds):
    out = []
    for stretch in stretches[:3]:
        share = pct(stretch["seconds"], total_seconds)
        resolution = (f"the execution state changed at iteration {stretch['escaped_at_iteration']} "
                      f"with `{stretch['escaped_by']}`" if stretch["escaped_by"]
                      else "no record after this stretch")
        out.append(finding(
            f"{stretch['iterations']} consecutive iterations stalled on the same boot hang",
            (f"iterations {stretch['from_iteration']}–{stretch['to_iteration']} observed exactly the same "
             f"execution state. Categories: {', '.join(stretch['categories']) or 'none recorded'}"),
            f"{hms(stretch['seconds'])} ({share} of total), {thousands(stretch['tokens'])} tokens",
            f"iterations.jsonl — boot hang signature `{cell(stretch['signature'], 80)}`",
            resolution))
    return out


def iteration_findings(annotated, total_seconds):
    out = []
    futile = [r for r in annotated if r["moved_execution_state"] is False]
    if futile:
        seconds = sum(r["duration_s"] or 0 for r in futile)
        listed = ", ".join(f"{r['label']}({r['change_key']})" for r in futile[:8])
        out.append(finding(
            f"{len(futile)} changes that did not move the execution state",
            ("the change was applied and the emulator re-run, but the next iteration observed the same "
             f"execution state. Iterations: {listed}" + (" and more" if len(futile) > 8 else "")),
            f"{hms(seconds)} ({pct(seconds, total_seconds)} of total)",
            "iterations.jsonl — effect=applied with an unchanged signature on the next iteration"))
    unknown = [r for r in annotated if r["category"] in ("unknown", None)]
    if unknown:
        seconds = sum(r["duration_s"] or 0 for r in unknown)
        out.append(finding(
            f"{len(unknown)} iterations whose boot hang could not be named",
            (f"{pct(len(unknown), len(annotated))} of {len(annotated)} iterations were classified `unknown` "
             f"and went to re-analysis. Iterations: {', '.join(r['label'] for r in unknown[:10])}"),
            f"{hms(seconds)} ({pct(seconds, total_seconds)} of total)",
            "iterations.jsonl — category field"))
    dry = [r for r in annotated if r["analyst_new_facts"] == 0]
    if dry:
        out.append(finding(
            f"{len(dry)} re-analyses that found no new fact",
            ("the Firmware Analyzer ran again but the findings table gained no row. "
             f"Iterations: {', '.join(r['label'] for r in dry[:10])}"),
            (f"{hms(sum(r['duration_s'] or 0 for r in dry))} in those iterations "
             "(time spent on re-analysis alone is not recorded separately)"),
            "iterations.jsonl — analyst_new_facts=0 (counted by count_new_findings.py)"))
    starved = [r for r in annotated if r["category"] == "harness_input_starved"]
    if starved:
        out.append(finding(
            f"{len(starved)} iterations re-run because input never reached the gate",
            "the firmware polled the console but did not read the bytes the harness sent.",
            hms(sum(r["duration_s"] or 0 for r in starved)),
            "iterations.jsonl — category=harness_input_starved (not a firmware observation)"))
    return out


def rebuild_findings(annotated, stretches):
    out = []
    for row in annotated:
        if row["category"] != "build_layer":
            continue
        before = [s for s in stretches if s["escaped_at_iteration"] == row["label"]]
        cost = f"{hms(before[0]['seconds'])} ({before[0]['iterations']} iterations)" if before else "-"
        out.append(finding(
            f"emulator premise corrected at iteration {row['label']} (rebuild)",
            f"the cause was a premise no in-loop change could reach. Applied change: `{row['change_key']}`",
            f"time spent on the same boot hang before it: {cost}",
            "iterations.jsonl — category=build_layer",
            "the execution state changed after the rebuild"))
    return out


def blocker_findings(blockers, groups):
    out = [finding(f"hard blocker {blocker.get('code')}", str(blocker.get("detail", "")),
                   "the run stopped here", "blockers.jsonl") for blocker in blockers]
    if groups:
        widest = max(groups, key=lambda g: len(g["changes"]))
        if len(widest["changes"]) >= 3:
            out.append(finding(
                f"{len(widest['changes'])} different changes tried on one boot hang",
                "several repairs were tried in turn on the same execution state: "
                + ", ".join(f"`{c}`" for c in widest["changes"][:8]),
                f"{hms(widest['seconds'])}, {thousands(widest['tokens'])} tokens",
                f"iterations.jsonl — signature `{cell(widest['signature'], 80)}`"))
    return out


def attribute_cost(annotated, stretches, groups, blockers, total_seconds):
    """Why the run took as long as it did, with the figure behind each claim."""
    return (stall_findings(stretches, total_seconds)
            + iteration_findings(annotated, total_seconds)
            + rebuild_findings(annotated, stretches)
            + blocker_findings(blockers, groups))


def data_caveats(iterations, series, metrics, annotated):
    """What the records cannot support, stated rather than smoothed over."""
    notes = []
    if len(series) > 1:
        sizes = ", ".join(str(len(s)) for s in series)
        notes.append(
            f"**Iteration numbers restart at 1 {len(series)} times** (iterations per series: {sizes}). "
            "Re-invoking the orchestration resets the number, and per-iteration outputs "
            "(`logs/console_N.txt`, traces, source snapshots) are overwritten under the same name. "
            "This report counts in record order, so the totals are exact, but "
            "**a number alone does not locate the original log of an iteration.**")
    missing_tokens = sum(1 for r in annotated if r["tokens"] is None)
    if missing_tokens:
        notes.append(f"{missing_tokens} iterations have no token record and are left out of the cost total.")
    missing_time = sum(1 for r in annotated if r["duration_s"] is None)
    if missing_time:
        notes.append(f"{missing_time} iterations have no timestamp and are left out of the duration total.")
    if not metrics:
        notes.append("`metrics.jsonl` is missing, so per-phase duration and cost cannot be given.")
    if not iterations:
        notes.append("`iterations.jsonl` is missing, so there is no iteration analysis.")
    negative = sum(1 for r in annotated if (r["duration_s"] or 0) < 0)
    if negative:
        notes.append(f"{negative} iterations have a negative duration: record order and timestamps disagree, "
                     "so do not trust those values.")
    notes.append(
        "An iteration's duration is **the interval between iteration records**. QEMU run time "
        "(`elapsed_s` in `metrics.jsonl`) is part of it; the rest is analysis, judgement and build time.")
    return notes


MOVED_LABEL = {True: "changed", False: "unchanged", None: "-"}


def render_overview(add, data):
    slots, annotated = data["slots"], data["iterations"]
    total_seconds, total_tokens = data["total_seconds"], data["total_tokens"]
    add("## 1. Overview\n")
    add("| Item | Value |")
    add("|---|---|")
    for label, key in (("Model", "model"), ("Build", "build"), ("SoC", "soc"),
                       ("Bootloader", "bootloader"), ("Execution goal", "target")):
        if slots.get(key):
            add(f"| {label} | {cell(slots[key])} |")
    add(f"| Recorded iterations | {len(annotated)} |")
    add(f"| Series | {len(data['series'])} |")
    add(f"| Measured span | {cell(data['first_ts'])} ~ {cell(data['last_ts'])} |")
    add(f"| Total duration | {hms(total_seconds)} |")
    add(f"| Total tokens | {thousands(total_tokens)} |")
    add(f"| Mean duration per iteration | {hms(total_seconds / len(annotated)) if annotated else '-'} |")
    add(f"| Mean tokens per iteration | "
        f"{thousands(total_tokens / len(annotated)) if annotated and total_tokens else '-'} |")
    if data["verdict"]:
        add(f"| Script verdict | {data['verdict']['passes']}/{data['verdict']['total']} "
            f"({data['verdict']['verdict']}) |")
    if data["best_milestone"]:
        add(f"| Highest milestone reached | {cell(data['best_milestone'])} |")
    add(f"| Deepest boot | {thousands(data['best_uniq'])} distinct console lines |")
    if data.get("prompts"):
        add(f"| Recorded user instructions | {len(data['prompts'])} |")
    add("")


def render_phases(add, data):
    total_seconds, total_tokens = data["total_seconds"], data["total_tokens"]
    add("## 2. Duration and cost per phase\n")
    if data["phases"]:
        add("| Phase | Duration | Share | Tokens | Share | Events |")
        add("|---|---:|---:|---:|---:|---:|")
        ordered = sorted(data["phases"].items(),
                         key=lambda kv: PHASE_ORDER.index(kv[0]) if kv[0] in PHASE_ORDER else 99)
        for name, value in ordered:
            add(f"| {cell(name)} | {hms(value['seconds'])} | "
                f"{pct(value['seconds'], total_seconds)} | {thousands(value['tokens'])} | "
                f"{pct(value['tokens'], total_tokens)} | {value['events']} |")
        add("")
        add("- A phase's duration is the interval **from the previous recorded event to that phase's event**.")
        add("- `Run` is the QEMU run itself; `Repair` is judging its result, applying a change and rebuilding.")
    else:
        add("`metrics.jsonl` has no phase records.")
    add("")


def render_slow_iterations(add, data):
    annotated = data["iterations"]
    add(f"## 3. Longest iterations (top {data['top']})\n")
    if annotated:
        add("| Rank | Iteration | Category | Fixer | Applied change | Duration | Tokens | Execution state | "
            "Re-analysis / rebuild inside |")
        add("|---:|---:|---|---|---|---:|---:|---|---:|")
        ranked = sorted([r for r in annotated if r["duration_s"] is not None],
                        key=lambda r: -r["duration_s"])[:data["top"]]
        for rank, row in enumerate(ranked, 1):
            stage = hms(row["stage_seconds"]) if row["stage_seconds"] else "-"
            add(f"| {rank} | {row['label']} | {cell(row['category'], 28)} | "
                f"{cell(row['fixer'], 18)} | {cell(row['change_key'], 40)} | "
                f"{hms(row['duration_s'])} | {thousands(row['tokens'])} | "
                f"{MOVED_LABEL[row['moved_execution_state']]} | {stage} |")
        add("")
        add("- **Execution state** says whether the boot hang of the next iteration differed after the change. "
            "`unchanged` means the iteration's time did not change the diagnosis.")
        add("- Re-analysis and rebuild spans are subtracted from **Duration**: that work belongs to a phase, "
            "not an iteration. The subtracted amount is in the last column and in the phase totals of section 2.")
    add("")


def render_boot_hangs(add, data):
    total_seconds = data["total_seconds"]
    add("## 4. Boot hangs that held the run longest\n")
    add("Boot hangs are identified with the loop's own stall criterion "
        "(first exception ESR/FAR/ELR, milestone, console size, exception-count magnitude).\n")
    top_groups = data["groups"][:5]
    if not top_groups:
        add("No iteration records to aggregate.\n")
        return
    add("| Rank | Iterations | Duration | Share | Tokens | Category | Changes tried |")
    add("|---:|---:|---:|---:|---:|---|---:|")
    for rank, group in enumerate(top_groups, 1):
        add(f"| {rank} | {len(group['iterations'])} | {hms(group['seconds'])} | "
            f"{pct(group['seconds'], total_seconds)} | {thousands(group['tokens'])} | "
            f"{cell(', '.join(group['categories']), 40)} | {len(group['changes'])} |")
    add("")
    for rank, group in enumerate(top_groups, 1):
        add(f"### 4-{rank}. Iterations {', '.join(group['iterations'])}\n")
        add(f"- **Boot hang signature**: `{cell(group['signature'], 120)}`")
        add(f"- **Category**: {', '.join(group['categories']) or 'none recorded'}")
        add(f"- **Fixer**: {', '.join(group['fixers']) or 'none recorded'}")
        add(f"- **Duration / cost**: {hms(group['seconds'])} · {thousands(group['tokens'])} tokens")
        if group["changes"]:
            add("- **Changes tried**:")
            for change in group["changes"]:
                add(f"  - `{cell(change)}`")
        add("")


def render_stalls(add, data):
    total_seconds = data["total_seconds"]
    add("## 5. Stall stretches (consecutive identical execution states)\n")
    if data["stretches"]:
        add("| Stretch | Iterations | Duration | Share | Tokens | Category | What ended it |")
        add("|---|---:|---:|---:|---:|---|---|")
        for stretch in data["stretches"]:
            add(f"| {stretch['from_iteration']}–{stretch['to_iteration']} | {stretch['iterations']} | "
                f"{hms(stretch['seconds'])} | {pct(stretch['seconds'], total_seconds)} | "
                f"{thousands(stretch['tokens'])} | {cell(', '.join(stretch['categories']), 30)} | "
                f"{cell(stretch['escaped_by'], 44)} |")
        add("")
        add("- Iterations kept running while the execution state did not change: a direct measurement that "
            "**the diagnosis missed the boot hang, or the problem lived in a layer the loop cannot reach**.")
    else:
        add("No stretch repeated the same execution state twice or more.")
    add("")


def render_distribution(add, data):
    add("## 6. Categories and fixers\n")
    add("| Category | Iterations | Total duration | Total tokens |")
    add("|---|---:|---:|---:|")
    for name, value in data["by_category"]:
        add(f"| {cell(name)} | {value['count']} | {hms(value['seconds'])} | {thousands(value['tokens'])} |")
    add("")
    add("| Fixer | Iterations | Moved the execution state | Success rate |")
    add("|---|---:|---:|---:|")
    for name, value in data["by_fixer"]:
        add(f"| {cell(name)} | {value['count']} | {value['moved']} | "
            f"{pct(value['moved'], value['judged']) if value['judged'] else '-'} |")
    add("")
    add("- **Success rate** is the share of a fixer's changes after which the next iteration's execution state "
        "changed. A changed execution state means the boot hang moved, not that the goal came closer; "
        "progress is in the next section.")
    add("")


def render_depth(add, data):
    add("## 7. Boot depth progress\n")
    add("On a single-milestone goal the milestone stays `none`, "
        "so distinct console lines are the only progress signal.\n")
    if data["jumps"]:
        add("| Iteration | Distinct lines | Gain | Change in that iteration | Category |")
        add("|---:|---:|---:|---|---|")
        for jump in data["jumps"][:data["top"]]:
            add(f"| {jump['iteration']} | {thousands(jump['uniq'])} | +{thousands(jump['gain'])} | "
                f"{cell(jump['change_key'], 40)} | {cell(jump['category'], 28)} |")
        add("")
        add("- Iterations with a large gain are **the changes that actually advanced the boot**; "
            "the others moved the boot hang without adding depth.")
    else:
        add("No iteration increased the depth.")
    add("")


def render_events(add, data):
    add("## 8. Re-analysis, premise review and withdrawals\n")
    add("| Event | Iteration | Detail |")
    add("|---|---:|---|")
    empty = True
    for row in data["iterations"]:
        if row["analyst_new_facts"] is not None and row["analyst_new_facts"] >= 0:
            empty = False
            add(f"| Re-analysis | {row['label']} | {row['analyst_new_facts']} rows added to the findings table |")
        if row["category"] in ("build_layer", "bypass_revert"):
            empty = False
            label = "Emulator rebuild" if row["category"] == "build_layer" else "Bypass withdrawn"
            add(f"| {label} | {row['label']} | `{cell(row['change_key'], 60)}` |")
    if empty:
        add("| - | - | no such event recorded |")
    add("")


def render_blockers(add, data):
    add("## 9. Hard blockers\n")
    if data["blockers"]:
        add("| Code | Detail | Time |")
        add("|---|---|---|")
        for blocker in data["blockers"]:
            add(f"| {cell(blocker.get('code'))} | {cell(blocker.get('detail'), 90)} | {cell(blocker.get('ts'))} |")
    else:
        add("No hard blocker was detected as a fact.")
    add("")


def render_findings(add, data):
    add("## 10. Where the time went\n")
    add("Each item reads **observation → cost → evidence**. Cost is the duration of the iterations behind "
        "the event, and **items can overlap**: a stall stretch and the futile changes inside it count the "
        "same iterations, so shares may add up to more than 100%.\n")
    if not data["findings"]:
        add("No event in the record to attribute time to.\n")
        return
    for i, item in enumerate(data["findings"], 1):
        add(f"### 10-{i}. {item['title']}\n")
        add(f"- **Observation**: {item['observation']}")
        add(f"- **Cost**: {item['cost']}")
        if item.get("resolution") and item["resolution"] != "-":
            add(f"- **Resolved by**: {item['resolution']}")
        add(f"- **Evidence**: {item['evidence']}")
        add("")


def render_resolutions(add, data):
    annotated = data["iterations"]
    add("## 11. Resolution timeline\n")
    add("What was tried on each boot hang and what worked. Inputs are `resolutions.jsonl` and the "
        "`rationale` of `iterations.jsonl`; **an unrecorded resolution does not exist**, so an empty "
        "section is expected when both are empty.\n")
    add("### 11.1 Resolved boot hangs\n")
    if data["resolutions"]:
        add("| Boot hang | Tried | Fix | Evidence | Iterations |")
        add("|---|---|---|---|---|")
        for r in data["resolutions"]:
            add(f"| {cell(r.get('stop'), 28)} | {cell(r.get('tried'), 40)} | {cell(r.get('fix'), 50)} | "
                f"{cell(r.get('evidence'), 30)} | {cell(r.get('iterations'), 12)} |")
    else:
        add("`resolutions.jsonl` is empty. Even if a boot hang was resolved, **no account of it remains** "
            "for the next firmware.")
    add("")
    named = [r for r in annotated if r["fixer"] and r["fixer"] != "none"]
    explained = [r for r in named if r.get("rationale")]
    add("### 11.2 Rationale coverage\n")
    add("| Item | Value |")
    add("|---|---|")
    add(f"| Iterations that named a fixer | {len(named)} |")
    add(f"| Of those, with a recorded rationale | {len(explained)} ({pct(len(explained), len(named))}) |")
    add("")
    if named and len(explained) < len(named):
        add(f"> **{len(named) - len(explained)} iterations have no change rationale.** What was changed and "
            "why cannot be traced, so the same boot hang has to be judged from scratch next time.")
        add("")
    add("### 11.3 Iterations with a rationale\n")
    if explained:
        add("| Iteration | Boot hang | Applied change | Execution state | Rationale |")
        add("|---|---|---|---|---|")
        for row in sorted(explained, key=lambda r: (r["moved_execution_state"] is not True,)):
            add(f"| {row['label']} | {cell(row['category'], 26)} | {cell(row['change_key'], 38)} | "
                f"{MOVED_LABEL[row['moved_execution_state']]} | {cell(row.get('rationale'), 60)} |")
        add("")
        add("- **Rows whose execution state `changed` are the repairs that worked**; start there when the same "
            "boot hang appears on the next firmware.")
        add("- A plausible rationale with `unchanged` records that the rationale was wrong. Keep it.")
    else:
        add("No iteration has a recorded rationale.")
    add("")


def render_limits(add, data):
    add("## 12. Limits of the record\n")
    for note in data["caveats"]:
        add(f"- {note}")
    add("")


SECTIONS = (render_overview, render_phases, render_slow_iterations, render_boot_hangs, render_stalls,
            render_distribution, render_depth, render_events, render_blockers, render_findings,
            render_resolutions, render_limits)


def render(data):
    out = []
    add = out.append
    add("# Run analysis — duration and cost, with evidence\n")
    add("Built only from the measurements in `iterations.jsonl`, `metrics.jsonl` and `blockers.jsonl`. "
        "Every figure is a recorded value or arithmetic on recorded values; missing records are not filled "
        "in and are listed in the last section.\n")
    for section in SECTIONS:
        section(add, data)
    add("---\n")
    add("Generated by `scripts/records/report_cost.py` from `iterations.jsonl`, `metrics.jsonl`, "
        "`blockers.jsonl`, `INPUT.md`, `provenance_report.json`")
    return "\n".join(out) + "\n"


def tally_categories(annotated):
    by_category = {}
    for row in annotated:
        entry = by_category.setdefault(row["category"] or "none recorded", {"count": 0, "seconds": 0, "tokens": 0})
        entry["count"] += 1
        entry["seconds"] += row["duration_s"] or 0
        entry["tokens"] += row["tokens"] or 0
    return sorted(by_category.items(), key=lambda kv: -kv[1]["seconds"])


def tally_fixers(annotated):
    by_fixer = {}
    for row in annotated:
        entry = by_fixer.setdefault(row["fixer"] or "none", {"count": 0, "moved": 0, "judged": 0})
        entry["count"] += 1
        if row["moved_execution_state"] is not None:
            entry["judged"] += 1
            entry["moved"] += 1 if row["moved_execution_state"] else 0
    return sorted(by_fixer.items(), key=lambda kv: -kv[1]["count"])


def collect(workdir, top):
    records = {name: read_jsonl(os.path.join(workdir, f"{name}.jsonl"))
               for name in ("iterations", "metrics", "blockers", "resolutions", "prompts")}
    iterations, metrics = records["iterations"], records["metrics"]
    series = split_series(iterations)
    annotated = annotate_iterations(iterations, metrics)
    phases = phase_costs(metrics)
    total_seconds = sum(v["seconds"] for v in phases.values()) or sum(r["duration_s"] or 0 for r in annotated)
    totals = [r.get("tokens_total") for r in metrics + iterations if isinstance(r.get("tokens_total"), int)]
    total_tokens = max(totals) if totals else 0
    groups = group_by_signature(annotated)
    stretches = stall_stretches(annotated)
    milestones = [r["milestone"] for r in annotated if r["milestone"] and r["milestone"] != "none"]
    stamps = sorted(r.get("ts") for r in metrics + iterations if r.get("ts"))
    data = {
        "slots": input_slots(workdir),
        "iterations": annotated,
        "series": series,
        "phases": phases,
        "groups": groups,
        "stretches": stretches,
        "jumps": depth_jumps(annotated),
        "by_category": tally_categories(annotated),
        "by_fixer": tally_fixers(annotated),
        "blockers": records["blockers"],
        "resolutions": records["resolutions"],
        "prompts": records["prompts"],
        "verdict": read_json(os.path.join(workdir, "provenance_report.json")),
        "total_seconds": total_seconds,
        "total_tokens": total_tokens,
        "best_milestone": milestones[-1] if milestones else None,
        "best_uniq": max([r["uniq"] or 0 for r in annotated], default=0),
        "first_ts": stamps[0] if stamps else None,
        "last_ts": stamps[-1] if stamps else None,
        "top": top,
    }
    data["findings"] = attribute_cost(annotated, stretches, groups, records["blockers"], total_seconds)
    data["caveats"] = data_caveats(iterations, series, metrics, annotated)
    return data


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workdir")
    parser.add_argument("--top", type=int, default=10, help="how many entries the ranked tables show")
    args = parser.parse_args()
    data = collect(args.workdir, args.top)
    report_path = os.path.join(args.workdir, "COST.md")
    json_path = os.path.join(args.workdir, "analysis.json")
    with open(report_path, "w", encoding="utf-8") as handle:
        handle.write(render(data))
    with open(json_path, "w", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False, indent=2)
    print(json.dumps({
        "analysis_md": report_path,
        "analysis_json": json_path,
        "iterations": len(data["iterations"]),
        "series": len(data["series"]),
        "total_seconds": data["total_seconds"],
        "total_tokens": data["total_tokens"],
        "stall_stretches": len(data["stretches"]),
        "findings": len(data["findings"]),
    }, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
