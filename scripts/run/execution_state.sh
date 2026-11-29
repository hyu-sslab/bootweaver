#!/usr/bin/env bash
# shellcheck disable=SC2034
# execution_state.sh - sourced by run_emulator.sh: first-exception origin, console depth and run-failure helpers.
STATE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

state_origin() {
    local log="$1" block="$2"
    STATE_ORIGIN_TYPE="none"; STATE_ORIGIN_ESR="none"
    STATE_ORIGIN_FAR="none";  STATE_ORIGIN_ELR="none"
    : > "$block"
    [ -s "$log" ] || return 0

    awk '
        /Taking exception/ { if (seen) exit; seen = 1 }
        seen { print; if (++n >= 12) exit }
    ' "$log" > "$block" 2>/dev/null || true
    [ -s "$block" ] || return 0

    STATE_ORIGIN_TYPE=$(sed -n 's/.*Taking exception [0-9]* \[\([^]]*\)\].*/\1/p' "$block" | head -1)
    [ -n "$STATE_ORIGIN_TYPE" ] || STATE_ORIGIN_TYPE="none"
    STATE_ORIGIN_ESR=$(grep -ohE "ESR 0x[0-9a-fA-Fx/]+" "$block" 2>/dev/null | head -1 | awk '{print $2}')
    STATE_ORIGIN_FAR=$(grep -ohE "FAR 0x[0-9a-fA-F]+"   "$block" 2>/dev/null | head -1 | awk '{print $2}')
    STATE_ORIGIN_ELR=$(grep -ohE "ELR 0x[0-9a-fA-F]+"   "$block" 2>/dev/null | head -1 | awk '{print $2}')
    STATE_ORIGIN_ESR="${STATE_ORIGIN_ESR:-none}"
    STATE_ORIGIN_FAR="${STATE_ORIGIN_FAR:-none}"
    STATE_ORIGIN_ELR="${STATE_ORIGIN_ELR:-none}"
    return 0
}

state_console_unique_lines() {
    local out="$1"
    if [ -s "$out" ]; then
        LC_ALL=C sort -u "$out" 2>/dev/null | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' '
    else
        echo 0
    fi
}

state_run_verdict() {
    local rc="$1" log="$2" csz="$3" errf="${4:-}"
    STATE_RUN_FAILED=0; STATE_RUN_ERROR=""; STATE_RUN_FAULT=0; STATE_RUN_FAULT_LINE=""
    case "$rc" in
        0|124|137) ;;
        *)
            STATE_RUN_ERROR="QEMU exit code ${rc}"
            if [ -n "$errf" ] && [ -s "$errf" ]; then
                STATE_RUN_ERROR="$STATE_RUN_ERROR: $(tr '\n' ' ' < "$errf" | tail -c 200)"
                STATE_RUN_FAULT_LINE="$(grep -m1 -E 'Assertion|assert|abort|SIGSEGV' "$errf" 2>/dev/null | tail -c 300)"
            fi
            if [ "${csz:-0}" -gt 0 ] || [ -s "$log" ]; then
                STATE_RUN_FAULT=1
                STATE_RUN_ERROR="$STATE_RUN_ERROR - it died after ${csz:-0} console bytes, so this is an emulator defect, not the environment"
            else
                STATE_RUN_FAILED=1
            fi
            return 0
            ;;
    esac
    if [ ! -s "$log" ] && [ "${csz:-0}" -eq 0 ]; then
        STATE_RUN_FAILED=1
        STATE_RUN_ERROR="trace and console are both 0 bytes - QEMU did not actually run (check the path and arguments)"
    fi
    return 0
}

state_kernel_metrics() {
    local klog="$1"
    STATE_KERNEL_LINES=null; STATE_KERNEL_UNIQUE=null; STATE_KERNEL_LAST=null
    [ -f "$klog" ] || return 0
    eval "$(python3 "$STATE_LIB_DIR/memory_log_observer.py" metrics --log "$klog" 2>/dev/null \
        | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
def n(v):
    return "null" if v is None else str(v)
print("STATE_KERNEL_LINES=%s STATE_KERNEL_UNIQUE=%s STATE_KERNEL_LAST=%s" % (n(d.get("lines")), n(d.get("uniq")), n(d.get("last_time"))))
' 2>/dev/null || true)"
    return 0
}

state_previous_stuck() {
    local prev="$1" csz="$2" kuniq="${3:-}"
    [ -f "$prev" ] || { echo no; return 0; }
    python3 - "$prev" "$csz" "$kuniq" <<'PY' 2>/dev/null || echo no
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("no"); raise SystemExit
same = int(d.get("console_bytes", -1)) == int(sys.argv[2])
try:
    before = (d.get("kernel") or {}).get("uniq")
    now = int(sys.argv[3]) if sys.argv[3] not in ("", "null") else None
    if same and before is not None and now is not None and now > int(before) * 1.1:
        same = False
except (TypeError, ValueError):
    pass
print("yes" if same else "no")
PY
}

state_add_channels() {
    python3 - "$@" <<'PY' 2>/dev/null || true
import json, sys

def load(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return {}

state_path, kstat_p, scan_p, host_lines, reset_p, trace_p, insum_p = sys.argv[1:8]
probe_uniq = sys.argv[8] if len(sys.argv) > 8 else ""
plan_on = (sys.argv[9] if len(sys.argv) > 9 else "0") == "1"
host_moved = int(sys.argv[10]) if len(sys.argv) > 10 and sys.argv[10].isdigit() else 0
state = load(state_path)
if not state:
    sys.exit(0)
kstat, scan, reset = load(kstat_p), load(scan_p), load(reset_p)
trace, insum = load(trace_p), load(insum_p)
state["channels"] = {
    "uart_bytes": state.get("console_bytes", 0),
    "kernel_lines": kstat.get("lines", 0) if kstat else 0,
    "host_lines": int(host_lines or 0),
    "host_lines_moved": host_moved,
}
state["kernel"] = {
    "plan": plan_on,                      # a plan existed; enabled=false then means the observer produced nothing
    "enabled": bool(kstat),
    "lines": kstat.get("lines") if kstat else None,
    "uniq": kstat.get("uniq") if kstat else None,
    "first_time": kstat.get("first_time") if kstat else None,
    "last_time": kstat.get("last_time") if kstat else None,
    "snapshots": kstat.get("snapshots") if kstat else None,
    "overruns": kstat.get("overruns") if kstat else None,
    "gaps": kstat.get("gaps") if kstat else None,
    "started": kstat.get("started") if kstat else None,
    "ended": kstat.get("ended") if kstat else None,
    "region": kstat.get("region") if kstat else None,
    "banner_seen": scan.get("banner_seen") if scan else None,
    "alive_evidence": (scan.get("alive_evidence") if scan
                       and "early_kernel" in (state.get("milestones_reached") or []) else None),
    "alive_withheld": bool(scan and scan.get("alive_evidence")
                           and "early_kernel" not in (state.get("milestones_reached") or [])),
    "alive_rejected": (scan.get("hits") or {}).get("early_kernel_rejected") if scan else None,
    "task_regex": scan.get("task_regex") if scan else None,
    "probe_uniq": int(probe_uniq) if probe_uniq not in ("", "null") else None,
    "stats": kstat_p if kstat else "",
    "scan": scan_p if scan else "",
}
state["guest_reset_signal"] = bool(reset.get("signal"))
state["guest_reset"] = reset or None
state["early_exit"] = trace.get("early_exit") or (
    {"reason": insum.get("early_exit")} if insum.get("early_exit") else None)
with open(state_path, "w", encoding="utf-8") as fh:
    json.dump(state, fh, ensure_ascii=False, indent=2)
PY
}

state_add_host() {
    python3 - "$@" <<'PY' 2>/dev/null || true
import json, sys

state_path = sys.argv[1]
host_lines = int(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2].isdigit() else 0
host_moved = int(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3].isdigit() else 0
try:
    with open(state_path, encoding="utf-8") as fh:
        state = json.load(fh)
except Exception:
    sys.exit(0)
state["channels"] = {
    "uart_bytes": state.get("console_bytes", 0),
    "kernel_lines": 0,
    "host_lines": host_lines,
    "host_lines_moved": host_moved,
}
with open(state_path, "w", encoding="utf-8") as fh:
    json.dump(state, fh, ensure_ascii=False, indent=2)
PY
}

state_json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r\t'
}
