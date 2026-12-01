#!/usr/bin/env bash
# run_iteration.sh - run one iteration and emit a single execution_record.json (execution state, stop conditions, logs).
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"

set -u
case "${1:-}" in
    -h|--help) echo "usage: run_iteration.sh <workdir> <machine> <run_n> [goal] [milestones] [container] [cmd] [surface]"; exit 0 ;;
esac

WD="${1:?workdir required}"
MACHINE="${2:?machine required}"
RUN_N="${3:?run number required}"
GOAL="${4:-}"
MILESTONES="${5:-}"
CONTAINER="${6:-}"      # bootloader container, loaded whole
CMD="${7:-help}"
SURFACE="${8:-shell}"   # the bootloader's interactive surface

HERE="$(cd "$(dirname "$0")" && pwd)"

bash "$HERE/../records/journal.sh" "$WD" try-start "$RUN_N" "goal $GOAL" >/dev/null 2>&1 || true
bash "$HERE/../repair/check_repair.sh" "$WD" snapshot "$RUN_N" >/dev/null 2>&1 || true

RUN_RC=0
bash "$HERE/run_emulator.sh" "$WD" "$MACHINE" "$CONTAINER" "$CMD" "$RUN_N" "$SURFACE" "$MILESTONES" >/dev/null || RUN_RC=$?

STOP_TMP="$(mktemp)"
python3 "$HERE/stop_conditions.py" "$WD" --milestones "$MILESTONES" > "$STOP_TMP" 2>/dev/null || echo '{}' > "$STOP_TMP"

python3 - "$WD" "$GOAL" "$STOP_TMP" "$RUN_N" "$RUN_RC" <<'PY'
import json, os, sys

wd, goal, stop_path, run_n, run_rc = sys.argv[1:6]

def load(path, default):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return default

def path_or_none(value):
    """A log path the execution state named, only while the file is there: a path to a file
    that does not exist would send the reader to nothing and read as "the channel was silent"."""
    return value if isinstance(value, str) and value and os.path.isfile(value) else None

state = load(os.path.join(wd, "execution_state.json"), {})
stop = load(stop_path, {})

source_check = state.get("source_check") or {}
origin = state.get("origin") or {}
inp = state.get("input") or {}
chan = state.get("channels") or {}
kern = state.get("kernel") or {}

alive_evidence = kern.get("alive_evidence")
if alive_evidence is None and "early_kernel" in (state.get("milestones_reached") or []):
    alive_evidence = {"channel": "uart",
                      "note": "UART console token match - kernel time and task prefix not verified"}
execution_record = {
    "iteration": int(run_n),
    "goal": goal,
    "run_exit_code": int(run_rc),
    "run_ok": bool(state) and not state.get("run_failed", False),
    "run_error": state.get("run_error", ""),
    "run_fault": bool(state.get("run_fault", False)),
    "run_fault_line": state.get("run_fault_line", ""),

    "milestone": state.get("milestone", "none"),
    "milestones_reached": state.get("milestones_reached", []),
    "injected": bool(source_check.get("injected", False)),
    "injected_token": source_check.get("token", ""),
    "exceptions": state.get("exceptions", 0),
    "console_bytes": state.get("console_bytes", 0),
    "console_uniq": state.get("console_uniq", 0),
    "origin_type": origin.get("type", "none"),
    "origin_esr": origin.get("esr", "none"),
    "origin_far": origin.get("far", "none"),
    "origin_elr": origin.get("elr", "none"),
    "origin_block": origin.get("block", ""),
    "far": state.get("far", "none"),
    "elr": state.get("elr", "none"),
    "input_offered": bool(inp.get("offered", False)),
    "prompt_seen": bool(inp.get("prompt_seen", False)),
    "command_sent": bool(inp.get("command_sent", False)),
    "input_starved": bool(inp.get("starved", False)),
    "rx_reported": bool(inp.get("rx_reported", False)),
    "rx_served": inp.get("rx_served"),
    "rx_polls": inp.get("rx_polls"),
    "waiting_for_input": inp.get("waiting_for_input"),
    "input_summary": inp.get("summary", ""),
    "input_log": inp.get("log", ""),
    "storage_partition_table": (state.get("storage") or {}).get("partition_table", "unknown"),
    "storage_token": (state.get("storage") or {}).get("token", ""),
    "timeout_bound": state.get("timeout_bound"),
    "probe_console_bytes": state.get("probe_console_bytes", -1),
    "console": state.get("console", ""),
    "summary": state.get("summary", ""),
    "trace": state.get("trace", ""),
    "wsl_distro": os.environ.get("WSL_DISTRO_NAME") if os.environ.get("BOOTWEAVER_BRIDGED") else None,

    "channels": {
        "uart_bytes": chan.get("uart_bytes", state.get("console_bytes", 0)),
        "kernel_lines": chan.get("kernel_lines", 0),
        "host_lines": chan.get("host_lines", 0),
    },
    "early_kernel_evidence": alive_evidence,
    "task_regex": kern.get("task_regex"),
    "kernel_log": path_or_none(state.get("kernel_log")),
    "host_log": path_or_none(state.get("host_log")),
    "guest_reset_signal": bool(state.get("guest_reset_signal", False)),
    "guest_reset": state.get("guest_reset"),
    "kernel_last_time": kern.get("last_time"),
    "kernel_uniq": kern.get("uniq"),
    "kernel": kern or None,
    "early_exit": state.get("early_exit"),

    "stop": bool(stop.get("stop", False)),
    "stop_reason": stop.get("stop_reason"),
    "stall_count": stop.get("stall_count", 0),
    "oscillating": bool(stop.get("oscillating", False)),
    "moves_exhausted": bool(stop.get("moves_exhausted", False)),
    "escalate_to_analyst": bool(stop.get("escalate_to_analyst", False)),
    "suspect_prior_bypass": bool(stop.get("suspect_prior_bypass", False)),
    "best_milestone": stop.get("best_milestone"),
    "best_progress": stop.get("best_progress", {}),
    "kernel_moving": bool(stop.get("kernel_moving", False)),
    "tried_changes": stop.get("tried_changes", []),
    "futile_changes": stop.get("futile_changes", 0),
    "needs_layer_review": bool(stop.get("needs_layer_review", False)),
    "blockers": stop.get("blockers", []),
}

if not state:
    execution_record["note"] = ("execution_state.json was not written - "
                           "the QEMU run itself failed")
elif state.get("run_failed"):
    execution_record["note"] = ("the run failed - " + str(state.get("run_error", "")) +
                           " · a harness or environment problem, not a firmware boot hang")
elif state.get("run_fault"):
    execution_record["note"] = ("QEMU exited abnormally after the guest had already printed - "
                           "an emulator source defect, not the environment (qemu_abort). "
                           + str(state.get("run_fault_line", "")))

out = os.path.join(wd, "execution_record.json")
with open(out, "w", encoding="utf-8") as fh:
    json.dump(execution_record, fh, ensure_ascii=False, indent=2)
print(json.dumps(execution_record, ensure_ascii=False, indent=2))
PY

rm -f "$STOP_TMP"
