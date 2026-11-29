#!/usr/bin/env python3
"""stop_conditions.py - compute the stop conditions deterministically."""
import argparse
import json
import os
import sys
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib",)]
from common import read_jsonl  # noqa: E402

EXECUTION_STATE_KEYS = ("state_exceptions", "state_far", "state_elr", "state_milestone", "state_console_bytes")
ORIGIN_KEYS = ("state_origin_esr", "state_origin_far", "state_origin_elr")


def exc_bucket(value):
    """Order of magnitude of the exception count, not the count itself."""
    try:
        count = int(str(value).strip() or 0)
    except (TypeError, ValueError):
        return "?"
    if count <= 0:
        return "0"
    return f"1e{len(str(count)) - 1}"


def depth_bucket(value):
    """Order of magnitude (base 2) of the kernel's distinct-line count, or None."""
    try:
        count = int(float(str(value).strip()))
    except (TypeError, ValueError):
        return None
    return "k%d" % max(count, 0).bit_length()


def kernel_depth(row):
    """(last kernel time, distinct kernel lines) of an iteration, None where unmeasured."""
    def num(key):
        try:
            return float(row.get(key))
        except (TypeError, ValueError):
            return None
    return num("state_kernel_last"), num("state_kernel_unique")


def kernel_advances(rows, pct):
    """advances[i]: iteration i took the kernel log deeper than ANY earlier iteration by pct %."""
    best_t = best_u = None
    out = []
    factor = 1.0 + pct / 100.0
    for row in rows:
        t, u = kernel_depth(row)
        moved = False
        if t is not None and t > 0 and (best_t is None or t > best_t * factor):
            moved = True
        if u is not None and u > 0 and (best_u is None or u > best_u * factor):
            moved = True
        if t is not None:
            best_t = t if best_t is None else max(best_t, t)
        if u is not None:
            best_u = u if best_u is None else max(best_u, u)
        out.append(moved)
    return out


def execution_state(row):
    """The identity of a boot hang, built to be stable when nothing changed."""
    if any(row.get(k) is not None for k in ORIGIN_KEYS):
        parts = [str(row.get(k)) for k in ORIGIN_KEYS]
        parts.append(str(row.get("state_milestone")))
        parts.append(str(row.get("state_console_bytes")))
        parts.append(str(row.get("state_console_unique")))
        parts.append(exc_bucket(row.get("state_exceptions")))
        kdepth = depth_bucket(row.get("state_kernel_unique"))
        if kdepth is not None:
            parts.append(kdepth)
        return "|".join(parts)
    legacy = [str(row.get(k)) for k in EXECUTION_STATE_KEYS if k != "state_exceptions"]
    return "legacy|" + "|".join(legacy) + "|" + exc_bucket(row.get("state_exceptions"))


def trailing_stall(execution_states, advances=None):
    """How many times the newest execution_state repeats back-to-back (2 in a row -> 1)."""
    if not execution_states:
        return 0
    last = execution_states[-1]
    count = 0
    for idx in range(len(execution_states) - 2, -1, -1):
        if execution_states[idx] != last:
            break
        if advances and advances[idx + 1]:
            break
        count += 1
    return count


def is_oscillating(execution_states):
    """True when an A->B->A->B cycle repeats, i.e. fixes keep undoing each other."""
    if len(execution_states) < 4:
        return False
    a, b, c, d = execution_states[-4:]
    return a == c and b == d and a != b


def attempted_change(row):
    """Did this iteration try a change that may be judged by the next execution_state?"""
    return row.get("effect") in ("applied", "reverted")


def futile_changes(rows, execution_states, advances=None):
    """Trailing count of changes (see attempted_change) that left the execution_state untouched."""
    count = 0
    for i in range(len(rows) - 2, -1, -1):
        if not attempted_change(rows[i]):
            continue
        if execution_states[i + 1] == execution_states[i] and not (advances and advances[i + 1]):
            count += 1
        else:
            break                  # a change that moved the execution_state ends it
    return count


def best_progress(rows):
    """How far the firmware ever got, measured in distinct console lines."""
    best = {"uniq": 0, "iteration": None, "bytes": 0}
    for row in rows:
        try:
            uniq = int(row.get("state_console_unique") or 0)
        except (TypeError, ValueError):
            uniq = 0
        if uniq > best["uniq"]:
            best = {"uniq": uniq, "iteration": row.get("iteration"),
                    "bytes": row.get("state_console_bytes", 0)}
    deep = None
    for row in rows:
        t, u = kernel_depth(row)
        if t is None and u is None:
            continue
        if deep is None or (u or 0) > (deep["kernel_uniq"] or 0):
            deep = {"kernel_uniq": int(u) if u is not None else None,
                    "kernel_last_time": t, "kernel_iteration": row.get("iteration")}
    if deep is not None:
        best.update(deep)
    return best


def best_milestone(rows, milestone_list):
    reached = [r.get("state_milestone") for r in rows
               if r.get("state_milestone") and r.get("state_milestone") != "none"]
    if not reached:
        return None
    if not milestone_list:
        return reached[-1]
    ranked = [m for m in reached if m in milestone_list]
    return max(ranked, key=milestone_list.index) if ranked else reached[-1]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workdir")
    parser.add_argument("--stall-threshold", type=int, default=3,
                        help="consecutive identical execution_states before exhaustion is considered")
    parser.add_argument("--milestones", default="", help="comma separated milestone list")
    parser.add_argument("--dry-window", type=int, default=3,
                        help="how many trailing iterations must all be dry before exhaustion")
    parser.add_argument("--futile-threshold", type=int, default=2,
                        help="changes that moved nothing (applied, or rolled back by the change check) "
                             "before a layer review is due")
    parser.add_argument("--futile-exhaust", type=int, default=6,
                        help="changes that moved nothing (applied, or rolled back by the change check) "
                             "before they stop counting as moves")
    parser.add_argument("--kernel-advance-pct", type=float, default=10.0,
                        help="how much deeper than ever before the kernel log must get "
                             "(last time or distinct lines) to count as the boot moving")
    args = parser.parse_args()

    milestone_list = [s for s in args.milestones.split(",") if s]
    iterations = read_jsonl(os.path.join(args.workdir, "iterations.jsonl"))
    blockers = read_jsonl(os.path.join(args.workdir, "blockers.jsonl"))

    execution_states = [execution_state(r) for r in iterations]
    advances = kernel_advances(iterations, args.kernel_advance_pct)
    stall_count = trailing_stall(execution_states, advances)
    oscillating = is_oscillating(execution_states)

    window = iterations[-args.dry_window:] if iterations else []
    analyst_dry = bool(window) and all(
        r.get("analyst_new_facts") == 0 for r in window)
    fixers_dry = bool(window) and all(
        r.get("fixer_no_new_change") is True for r in window)

    futile = futile_changes(iterations, execution_states, advances)

    futile_spent = futile >= args.futile_exhaust
    stuck = stall_count >= args.stall_threshold or oscillating
    moves_exhausted = bool(stuck and analyst_dry and (fixers_dry or futile_spent))

    stop_reason = None
    if blockers:
        stop_reason = blockers[0].get("code", "BLOCKED_UNKNOWN")
    elif moves_exhausted:
        stop_reason = "EXHAUSTED"

    escalate_at = max(1, args.stall_threshold - 1)
    escalate = (stall_count >= escalate_at or oscillating) and not analyst_dry

    result = {
        "iterations": len(iterations),
        "execution_state": execution_states[-1] if execution_states else None,
        "stall_count": stall_count,
        "kernel_moving": bool(advances and advances[-1]),
        "oscillating": oscillating,
        "analyst_dry": analyst_dry,
        "fixers_dry": fixers_dry,
        "moves_exhausted": moves_exhausted,
        "blockers": blockers,
        "stop": stop_reason is not None,
        "stop_reason": stop_reason,
        "best_milestone": best_milestone(iterations, milestone_list),
        "best_progress": best_progress(iterations),
        "tried_changes": sorted({r["change_key"] for r in iterations if r.get("change_key")}),
        "escalate_to_analyst": bool(escalate),
        "suspect_prior_bypass": stall_count >= 2,
        "futile_changes": futile,
        "futile_spent": futile_spent,
        "needs_layer_review": futile >= args.futile_threshold,
        "dry_window": args.dry_window,
    }

    json.dump(result, sys.stdout, ensure_ascii=False, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
