#!/usr/bin/env bash
# run_emulator.sh - run QEMU once on the whole bootloader container and write console, trace and execution_state.json.
BOOTWEAVER_FORWARD="STORAGE_IMAGE STORAGE_WRITABLE TIMEOUT_PROBE QEMU MEM PROBE_MULT MEMORY_LOG_FLOOR MEMORY_LOG_CEILING"
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"
# shellcheck source=scripts/run/execution_state.sh
. "$(dirname "$0")/execution_state.sh"

set -u
case "${1:-}" in
    -h|--help) echo "usage: run_emulator.sh <workdir> <machine_name> <container_path> [cmd] [run_n] [surface] [milestones]"; exit 0 ;;
esac

WORKDIR="${1:-}"
MACHINE="${2:-}"
CONTAINER="${3:-}"        # the bootloader container, loaded whole
CMD="${4:-help}"
RUN_N="${5:-1}"
SURFACE="${6:-shell}"      # shell (UART console) | fastboot (USB dispatch)
MILESTONES="${7:-}"

HERE="$(cd "$(dirname "$0")" && pwd)"
QEMU="${QEMU:-$HOME/qemu-build/qemu-10.2.2/build/qemu-system-aarch64}"
TIMEOUT="${TIMEOUT:-200}"
TIMEOUT_PROBE="${TIMEOUT_PROBE:-1}"
PROBE_MULT="${PROBE_MULT:-4}"

if [[ -z "$WORKDIR" || -z "$MACHINE" || -z "$CONTAINER" ]]; then
    echo "Usage: $0 <workdir> <machine_name> <container_path> <cmd> <run_n> [surface]" >&2
    exit 1
fi

STORAGE_IMAGE="${STORAGE_IMAGE:-$WORKDIR/storage/storage.img}"
STORAGE_ARGS=()
if [ -s "$STORAGE_IMAGE" ]; then
    if [ "${STORAGE_WRITABLE:-0}" = "1" ]; then
        STORAGE_ARGS=(-drive "file=$STORAGE_IMAGE,if=none,format=raw,id=storage")
        echo "run_emulator: opening the storage writable - this iteration is not idempotent" >&2
    else
        STORAGE_ARGS=(-drive "file=$STORAGE_IMAGE,if=none,format=raw,id=storage,snapshot=on")
    fi
else
    echo "run_emulator: no boot storage ($STORAGE_IMAGE) - milestones that read the storage cannot be reached this iteration" >&2
fi

MEM="${MEM:-2G}"
if [[ ! -x "$QEMU" ]]; then
    echo "ERROR: QEMU binary not found: $QEMU" >&2
    exit 2
fi

mkdir -p "$WORKDIR/logs"
TRACE_DIR="${TRACE_DIR:-$HOME/.bootweaver/traces}"; mkdir -p "$TRACE_DIR"
OUT="$WORKDIR/logs/console_${RUN_N}.txt"
SUM="$WORKDIR/logs/run_${RUN_N}.summary.txt"
ORIGIN="$WORKDIR/logs/origin_${RUN_N}.txt"
INLOG="$WORKDIR/logs/input_${RUN_N}.txt"
ERRF="$WORKDIR/logs/qemu_${RUN_N}.stderr.txt"
LOG="$TRACE_DIR/run_${RUN_N}.log"
TRACE_STATS="$WORKDIR/logs/trace_${RUN_N}.json"

FREE_MB=$(df -Pm "$TRACE_DIR" 2>/dev/null | awk 'NR==2{print $4}')
MIN_FREE_MB="${MIN_FREE_MB:-4096}"
if [ -n "$FREE_MB" ] && [ "$FREE_MB" -lt "$MIN_FREE_MB" ]; then
    echo "run_emulator: only ${FREE_MB} MB of disk free (minimum ${MIN_FREE_MB} MB) - not starting the iteration" >&2
    echo "run_failed=1"
    exit 3
fi

TRACE_KEEP="${TRACE_KEEP:-10}"
# shellcheck disable=SC2012
ls -1t "$TRACE_DIR"/run_*.log 2>/dev/null | tail -n +$((TRACE_KEEP + 1)) | xargs -r rm -f 2>/dev/null || true
# shellcheck disable=SC2012
ls -1dt "$TRACE_DIR"/memory_log_* 2>/dev/null | tail -n +$((TRACE_KEEP + 1)) | while IFS= read -r _old; do
    case "$_old" in "$TRACE_DIR"/memory_log_*) [ -d "$_old" ] && rm -rf -- "$_old" ;; esac
done
INSUM="$WORKDIR/input_summary.json"
rm -f "$OUT" "$SUM" "$LOG" "$ORIGIN" "$ERRF" "$INLOG" "$INSUM"

MEMORY_LOG_PLAN="$WORKDIR/memory_log_plan.json"
KLOG="$WORKDIR/logs/kernel_${RUN_N}.log"
HOSTF="$WORKDIR/logs/host_${RUN_N}.txt"
KSTAT="$WORKDIR/logs/memory_log_${RUN_N}.json"
SNAP_DIR="$TRACE_DIR/memory_log_${RUN_N}"
STOPF="$WORKDIR/logs/stop_${RUN_N}.flag"
rm -f "$KLOG" "$HOSTF" "$KSTAT" "$STOPF" "$WORKDIR/logs/memory_log_scan_${RUN_N}.json"
rm -rf "$SNAP_DIR"
MEMORY_LOG=0
MEMORY_LOG_REGION=""
if [ -s "$MEMORY_LOG_PLAN" ]; then
    if MEMORY_LOG_REGION=$(python3 "$HERE/memory_log_observer.py" region "$MEMORY_LOG_PLAN" 2>/dev/null) \
       && [ -n "$MEMORY_LOG_REGION" ]; then
        MEMORY_LOG=1
    else
        MEMORY_LOG_REGION=""
        echo "run_emulator: memory_log_plan.json is unusable, so the memory-dump channel stays off - observing UART only" >&2
    fi
fi
if [ "$MEMORY_LOG" = "1" ]; then
    export BOOTWEAVER_MEMORY_LOG_REGION="$MEMORY_LOG_REGION"
    echo "run_emulator: emulator write-protected region BOOTWEAVER_MEMORY_LOG_REGION=$MEMORY_LOG_REGION (the region the host reads)" >&2
else
    if [ -n "${BOOTWEAVER_MEMORY_LOG_REGION:-}" ]; then
        echo "run_emulator: no memory_log_plan.json, so BOOTWEAVER_MEMORY_LOG_REGION from the environment is ignored" >&2
    fi
    unset BOOTWEAVER_MEMORY_LOG_REGION
fi
if [ "$MEMORY_LOG" = "1" ]; then
    TASK_RX_FILE="$WORKDIR/kernel_task_regex.txt"
    TASK_RX_ERR="$(mktemp -u "${TMPDIR:-/tmp}/bootweaver_taskrx.XXXXXX")"
    if [ -n "${KERNEL_TASK_REGEX:-}" ]; then
        python3 "$HERE/memory_log_observer.py" task-regex --value "$KERNEL_TASK_REGEX" >/dev/null 2>"$TASK_RX_ERR"
        case $? in
            0) echo "run_emulator: kernel task prefix shape: KERNEL_TASK_REGEX from the environment" >&2 ;;
            3) echo "run_emulator: KERNEL_TASK_REGEX from the environment is too loose and is not used - judging by the default shape (\"[pid:comm]\"): $(tr '\n' ' ' < "$TASK_RX_ERR")" >&2 ;;
            *) echo "run_emulator: KERNEL_TASK_REGEX from the environment is not a valid regex and is not used" >&2
               unset KERNEL_TASK_REGEX ;;
        esac
    fi
    if [ -z "${KERNEL_TASK_REGEX:-}" ] && [ -s "$TASK_RX_FILE" ]; then
        TASK_RX=$(python3 "$HERE/memory_log_observer.py" task-regex --file "$TASK_RX_FILE" 2>"$TASK_RX_ERR")
        case $? in
            0) export KERNEL_TASK_REGEX="$TASK_RX"
               echo "run_emulator: kernel task prefix shape: kernel_task_regex.txt ($TASK_RX)" >&2 ;;
            3) export KERNEL_TASK_REGEX="$TASK_RX"
               echo "run_emulator: the shape in kernel_task_regex.txt is too loose and is not used - judging by the default shape (\"[pid:comm]\"): $(tr '\n' ' ' < "$TASK_RX_ERR")" >&2 ;;
            *) echo "run_emulator: kernel_task_regex.txt holds no valid regex - judging by the default shape (\"[pid:comm]\")" >&2 ;;
        esac
    fi
    rm -f "$TASK_RX_ERR"
fi
HOST_CHANNEL=0
{ [ "$MEMORY_LOG" = "1" ] || [ -n "${BOOTWEAVER_RESET_PATTERNS:-}" ]; } && HOST_CHANNEL=1
MAX_EXC="${MAX_EXCEPTIONS:-0}"
EXC_ARGS=(); STOP_ARGS=()
if [ "$MAX_EXC" -gt 0 ] 2>/dev/null; then
    EXC_ARGS=(--max-exceptions "$MAX_EXC" --stop-file "$STOPF")
    STOP_ARGS=(--stop-file "$STOPF")
fi
MON_SOCK=""; MON_ARGS=()
if [ "$MEMORY_LOG" = "1" ]; then
    MON_SOCK="$(mktemp -u "${TMPDIR:-/tmp}/bootweaver_mon.XXXXXX")"
    MON_ARGS=(-monitor "unix:$MON_SOCK,server,nowait")
fi

ACCEL_ARGS=()
if grep -qs 'handoff_tick' "$WORKDIR"/emulator/*.c 2>/dev/null; then
    # shellcheck disable=SC2054
    ACCEL_ARGS=(-accel tcg,thread=single)
fi

PROMPT_TOKEN=""
if [ -s "$WORKDIR/milestone_tokens.txt" ]; then
    PROMPT_TOKEN=$(awk -F'\t' -v s="$SURFACE" 'NF>1 && $1==s {print $2; exit}' \
                   "$WORKDIR/milestone_tokens.txt")
fi
PROMPT_ARGS=()
[ -n "$PROMPT_TOKEN" ] && PROMPT_ARGS=(--prompt-token "$PROMPT_TOKEN")

KENTRY_TOKEN=""
if [ -s "$WORKDIR/milestone_tokens.txt" ]; then
    KENTRY_TOKEN=$(awk -F'\t' '{ gsub(/\r/, "") } NF>1 && $1=="kernel_handoff" && ($3=="" || $3=="uart") {print $2; exit}' \
                   "$WORKDIR/milestone_tokens.txt")
fi
CHAN_ARGS=(--host-log "$HOSTF")
if [ "$HOST_CHANNEL" = "1" ]; then
    [ -n "$KENTRY_TOKEN" ] && CHAN_ARGS+=(--mark "kernel_handoff=$KENTRY_TOKEN")
fi
KENTRY_ARGS=()
[ -n "$KENTRY_TOKEN" ] && KENTRY_ARGS=(--start-token "$KENTRY_TOKEN")
OBS_PID=""
start_observer() {
    OBS_PID=""
    python3 "$HERE/memory_log_observer.py" watch --plan "$MEMORY_LOG_PLAN" --socket "$1" \
        --snap-dir "$2" --out "$3" --stats "$4" --console "$5" --deadline "$6" \
        --floor "${MEMORY_LOG_FLOOR:-2}" --ceiling "${MEMORY_LOG_CEILING:-12}" \
        ${KENTRY_ARGS[@]+"${KENTRY_ARGS[@]}"} &
    OBS_PID=$!
}
stop_observer() {    # the run is over; the observer merges what it has and exits
    [ -n "$OBS_PID" ] || return 0
    kill -TERM "$OBS_PID" 2>/dev/null || true
    wait "$OBS_PID" 2>/dev/null || true
    OBS_PID=""
}

PREV="$WORKDIR/execution_state.prev.json"
[ -f "$WORKDIR/execution_state.json" ] && cp "$WORKDIR/execution_state.json" "$PREV" 2>/dev/null || true

python3 "$HERE/../records/record.py" "$WORKDIR" start "run_${RUN_N}" >/dev/null 2>&1 || true

FIFO="$(mktemp -u "${TMPDIR:-/tmp}/bootweaver_trace.XXXXXX")"
FILTER_PID=""
if mkfifo "$FIFO" 2>/dev/null; then
    python3 "$HERE/trace_filter.py" --out "$LOG" --stats "$TRACE_STATS" \
        --boot-stages "$WORKDIR/boot_stages.json" \
        ${EXC_ARGS[@]+"${EXC_ARGS[@]}"} < "$FIFO" &
    FILTER_PID=$!
    exec 9>"$FIFO"
    TRACE_TARGET="$FIFO"
else
    echo "run_emulator: could not create a FIFO, writing the raw trace (watch the size)" >&2
    TRACE_TARGET="$LOG"
fi

RUN_RC=0
[ "$MEMORY_LOG" = "1" ] && start_observer "$MON_SOCK" "$SNAP_DIR" "$KLOG" "$KSTAT" "$OUT" "$TIMEOUT"
python3 "$HERE/uart_harness.py" \
    --console "$OUT" --input-log "$INLOG" --summary "$INSUM" \
    --plan "$WORKDIR/input_plan.json" \
    --timeout "$TIMEOUT" --cmd "$CMD" --surface "$SURFACE" \
    ${PROMPT_ARGS[@]+"${PROMPT_ARGS[@]}"} \
    ${CHAN_ARGS[@]+"${CHAN_ARGS[@]}"} ${STOP_ARGS[@]+"${STOP_ARGS[@]}"} \
    -- "$QEMU" \
    -M "$MACHINE" -m "$MEM" -display none -serial stdio \
    ${ACCEL_ARGS[@]+"${ACCEL_ARGS[@]}"} \
    -kernel "$CONTAINER" ${STORAGE_ARGS[@]+"${STORAGE_ARGS[@]}"} \
    ${MON_ARGS[@]+"${MON_ARGS[@]}"} \
    -d int,in_asm,nochain -D "$TRACE_TARGET" \
    2> "$ERRF" || RUN_RC=$?

if [ -n "$FILTER_PID" ]; then
    exec 9>&-
    wait "$FILTER_PID" 2>/dev/null || true
    rm -f "$FIFO" 2>/dev/null || true
fi
tail -3 "$ERRF" 2>/dev/null || true

stop_observer
rm -f "$MON_SOCK" "$STOPF" 2>/dev/null || true    # the flag's fact lives in the execution state
HOST_LINES=0; HOST_MOVED=0
HOST_MOVED=$(python3 "$HERE/memory_log_observer.py" split-host --console "$OUT" --host "$HOSTF" 2>/dev/null) || HOST_MOVED=0
[ -f "$HOSTF" ] && HOST_LINES=$(wc -l < "$HOSTF" | tr -d ' ')
if [ "$HOST_CHANNEL" = "1" ]; then
    [ -f "$HOSTF" ] || : > "$HOSTF"             # on and silent: an empty file says so
elif [ "$HOST_LINES" -eq 0 ]; then
    rm -f "$HOSTF"                              # nothing was said and no channel asked: no file
fi
STATE_KERNEL_LINES=null; STATE_KERNEL_UNIQUE=null; STATE_KERNEL_LAST=null
[ "$MEMORY_LOG" = "1" ] && state_kernel_metrics "$KLOG"

eval "$(python3 - "$INSUM" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    d = {}
def b(key):
    return "true" if d.get(key) else "false"
def n(key):
    v = d.get(key)
    return "null" if v is None else str(int(v))
def t(key):          # true / false / null: unknown is not false
    v = d.get(key)
    return "null" if v is None else ("true" if v else "false")
print(f'STATE_WAITING={t("waiting_for_input")}')
print(f'STATE_INPUT_OFFERED={b("input_offered")}')
print(f'STATE_PROMPT_SEEN={b("prompt_seen")}')
print(f'STATE_COMMAND_SENT={b("command_sent")}')
print(f'STATE_COMMAND_BLIND={b("command_blind")}')
print(f'STATE_INPUT_STARVED={b("input_starved")}')
print(f'STATE_SUPPLY_CAPPED={b("supply_capped")}')
print(f'STATE_RX_REPORTED={b("rx_reported")}')
print(f'STATE_RX_SERVED={n("rx_served")}')
print(f'STATE_RX_POLLS={n("rx_polls")}')
print(f'STATE_BYTES_SENT={n("bytes_sent")}')
PY
)"
: "${STATE_INPUT_OFFERED:=false}" "${STATE_PROMPT_SEEN:=false}" "${STATE_COMMAND_SENT:=false}"
: "${STATE_COMMAND_BLIND:=false}" "${STATE_INPUT_STARVED:=false}" "${STATE_SUPPLY_CAPPED:=false}"
: "${STATE_RX_REPORTED:=false}" "${STATE_RX_SERVED:=null}" "${STATE_RX_POLLS:=null}"
: "${STATE_BYTES_SENT:=null}" "${STATE_WAITING:=null}"

EXC=$(python3 -c "
import json,sys
try: print(json.load(open('$TRACE_STATS'))['exceptions'])
except Exception: sys.exit(1)" 2>/dev/null) \
  || EXC=$(grep -c "Taking exception" "$LOG" 2>/dev/null) || EXC=0
[ -n "$EXC" ] || EXC=0
if [ -f "$OUT" ]; then CSZ=$(wc -c < "$OUT" | tr -d ' '); else CSZ=0; fi
CUNIQ=$(state_console_unique_lines "$OUT")

FAR=$(grep -ohE "FAR 0x[0-9a-fA-F]+" "$LOG" 2>/dev/null | tail -1 | awk '{print $2}')
ELR=$(grep -ohE "ELR 0x[0-9a-fA-F]+" "$LOG" 2>/dev/null | tail -1 | awk '{print $2}')
FAR="${FAR:-none}"; ELR="${ELR:-none}"

state_origin "$LOG" "$ORIGIN"

state_run_verdict "$RUN_RC" "$LOG" "$CSZ" "$ERRF"

{
    echo "=== first exception (first Taking exception block) ==="
    if [ -s "$ORIGIN" ]; then cat "$ORIGIN"; else echo "(no exception - polling hang or normal exit)"; fi
    echo
    echo "=== last 60 lines (end of trace - may not be the root cause) ==="
    grep -E "Taking exception|FAR|ELR|ESR|UPLOAD|E_SYNC|panic|abort|smc" "$LOG" 2>/dev/null | tail -60
} > "$SUM" 2>/dev/null || true

MILESTONE="none"; INJECTED="false"; INJECTED_TOKEN=""
SRC_DIR="$WORKDIR/emulator"

REACHED=""
SURFACE_NOTE_FIELD=""
TAB="$(printf '\t')"

scan_token() {   # $1 = milestone, $2 = console token
    grep -qF "$2" "$OUT" 2>/dev/null || return 0
    if grep -qF "$2" "$SRC_DIR"/*.c 2>/dev/null; then
        INJECTED="true"
        INJECTED_TOKEN="${INJECTED_TOKEN:+$INJECTED_TOKEN, }$2"
    else
        case " $REACHED " in *" $1 "*) ;; *) REACHED="$REACHED $1";; esac
    fi
}

TOKEN_FILE="$WORKDIR/milestone_tokens.txt"
MEM_TOKENS=0
if [ -s "$TOKEN_FILE" ]; then
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            *"$TAB"*)
                t_ms="${line%%"$TAB"*}"; t_tok="${line#*"$TAB"}"; t_ch=""
                case "$t_tok" in
                    *"$TAB"*) t_ch="${t_tok#*"$TAB"}"; t_tok="${t_tok%%"$TAB"*}" ;;
                esac
                t_ch="${t_ch%$'\r'}"
                case "$t_ch" in
                    ""|uart) scan_token "$t_ms" "$t_tok" ;;
                    memory_log) MEM_TOKENS=$((MEM_TOKENS + 1)) ;;
                    *) echo "run_emulator: unknown channel '$t_ch' - skipping the token ($t_ms)" >&2 ;;
                esac ;;
            *) scan_token "$SURFACE" "$line" ;;
        esac
    done < "$TOKEN_FILE"
elif [ "$SURFACE" = "fastboot" ]; then
    for t in "fastboot: processing commands" "fastboot_init(" "command buf"; do
        scan_token "$SURFACE" "$t"
    done
elif [ "$SURFACE" = "shell" ]; then
    SURFACE_NOTE_FIELD=$',\n  "surface_not_credited": "no derived token file"'
    echo "run_emulator: the surface milestone (${SURFACE}) was not counted as reached - no derived token file (milestone_tokens.txt missing or empty). The firmware-analyzer derives the observed string into that file; this script holds no vendor banner." >&2
fi

MEMSCAN=""
if [ "$MEM_TOKENS" -gt 0 ]; then
    if [ "$MEMORY_LOG" = "1" ] && [ -f "$KLOG" ]; then
        MEMSCAN="$WORKDIR/logs/memory_log_scan_${RUN_N}.json"
        python3 "$HERE/memory_log_observer.py" scan --tokens "$TOKEN_FILE" --log "$KLOG" \
            --src-dir "$SRC_DIR" > "$MEMSCAN" 2>/dev/null || { rm -f "$MEMSCAN"; MEMSCAN=""; }
    elif [ "$MEMORY_LOG" = "1" ]; then
        echo "run_emulator: the memory_log observer wrote no kernel_${RUN_N}.log - ${MEM_TOKENS} memory_log tokens were not observed this iteration" >&2
    else
        echo "run_emulator: ${MEM_TOKENS} memory-log-channel tokens but no memory_log_plan.json, so these milestones cannot be observed - there is no observation channel, which is not unreachable" >&2
    fi
fi
if [ -n "$MEMSCAN" ] && [ -s "$MEMSCAN" ]; then
    eval "$(python3 - "$MEMSCAN" <<'PYM' 2>/dev/null || true
import json, shlex, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
print("MEM_REACHED=" + shlex.quote(" ".join(d.get("reached") or [])))
print("MEM_INJECTED=" + ("true" if d.get("injected") else "false"))
print("MEM_INJECTED_TOKEN=" + shlex.quote(d.get("injected_token") or ""))
PYM
)"
    for m in ${MEM_REACHED:-}; do
        case " $REACHED " in *" $m "*) ;; *) REACHED="$REACHED $m";; esac
    done
    if [ "${MEM_INJECTED:-false}" = "true" ]; then
        INJECTED="true"
        INJECTED_TOKEN="${INJECTED_TOKEN:+$INJECTED_TOKEN, }${MEM_INJECTED_TOKEN:-}"
    fi
fi

MILESTONES_FILE="$WORKDIR/stage_milestones.json"
if [ -s "$MILESTONES_FILE" ] && [ -s "$TRACE_STATS" ]; then
    PC_REACHED=$(python3 - "$HERE" "$MILESTONES_FILE" "$WORKDIR/boot_stages.json" "$TRACE_STATS" "$TOKEN_FILE" <<'PYR' 2>/dev/null || true
import json, sys
here, milestones_f, map_f, stats_f, tok_f = sys.argv[1:6]
sys.path.insert(0, here)
import trace_filter as tf
try:
    milestones = (json.load(open(milestones_f, encoding="utf-8")) or {}).get("milestones") or []
    stats = json.load(open(stats_f, encoding="utf-8"))
except (OSError, ValueError):
    sys.exit(0)
have_token = set()
try:
    for ln in open(tok_f, encoding="utf-8", errors="replace"):
        parts = ln.rstrip("\r\n").split("\t")
        if len(parts) >= 2 and parts[0].strip():
            have_token.add(parts[0].strip())
except OSError:
    pass
watch = tf.stage_watch(map_f)
try:
    n_exec = sum(1 for st in (json.load(open(map_f, encoding="utf-8")).get("stages") or [])
                 if st.get("state") == "exec")
except (OSError, ValueError, AttributeError):
    n_exec = -1
aligned = len(watch) == n_exec
executed = {tf.parse_hex(e.get("pc")) for e in stats.get("stage_entries_executed") or []}

def stage_pc(r):
    """The entry PC of the stage a milestone stands for, or None when it cannot be told."""
    cands = [w for w in watch if w["name"] == r.get("stage")]
    want = tf.parse_hex(r.get("entry_pc"))
    if want is not None:
        cands = [w for w in cands if tf.parse_hex(w["pc"]) == want]
    pcs = {tf.parse_hex(w["pc"]) for w in cands}
    if len(pcs) == 1:
        return pcs.pop()
    idx = r.get("index")
    if len(pcs) > 1 and aligned and isinstance(idx, int) and 0 <= idx < len(watch) \
            and watch[idx] in cands:
        return tf.parse_hex(watch[idx]["pc"])
    return None

out = []
for r in milestones:
    name = r.get("milestone")
    if not name or name in have_token or r.get("index") == 0:
        continue
    pc = stage_pc(r)
    if pc is not None and pc in executed:
        out.append(name)
print(" ".join(out))
PYR
)
    for m in $PC_REACHED; do
        case " $REACHED " in *" $m "*) ;; *) REACHED="$REACHED $m";; esac
    done
fi

[ "$INJECTED" = "true" ] && REACHED=""

MILESTONE_ORDER="${MILESTONES//,/ }"
[ -n "$MILESTONE_ORDER" ] || MILESTONE_ORDER="$SURFACE commands autoboot"
for m in $MILESTONE_ORDER; do
    case " $REACHED " in *" $m "*) MILESTONE="$m" ;; esac
done
MILESTONES_JSON=$(python3 -c 'import sys,json;print(json.dumps(sys.argv[1].split()))' "$REACHED")

STORAGE="unknown"; STORAGE_TOKEN=""
SFILE="$WORKDIR/storage_tokens.txt"
if [ -s "$SFILE" ]; then
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in *"$TAB"*) ;; *) continue ;; esac
        s_state="${line%%"$TAB"*}"; s_token="${line#*"$TAB"}"
        [ -n "$s_token" ] || continue
        grep -qF "$s_token" "$OUT" 2>/dev/null || continue
        case "$s_state" in
            missing) STORAGE="missing"; STORAGE_TOKEN="$s_token"; break ;;
            ok)      if [ "$STORAGE" = "unknown" ]; then
                         STORAGE="ok"; STORAGE_TOKEN="$s_token"
                     fi ;;
        esac
    done < "$SFILE"
fi
STORAGE_TOKEN_JSON="$(state_json_escape "$STORAGE_TOKEN")"

TIMEOUT_BOUND="null"; PROBE_BYTES=-1; PROBE_KUNIQ=null
if [ "$TIMEOUT_PROBE" != "0" ] && [ "$MILESTONE" = "none" ] \
   && [ "$STATE_RUN_FAILED" -eq 0 ] && [ -f "$PREV" ]; then
    if [ "$(state_previous_stuck "$PREV" "$CSZ" "$STATE_KERNEL_UNIQUE")" = "yes" ]; then
        PROBE_OUT="$WORKDIR/logs/probe_${RUN_N}.txt"
        PROBE_LOG="$TRACE_DIR/probe_${RUN_N}.log"
        rm -f "$PROBE_OUT" "$PROBE_LOG"
        PROBE_MON=(); PROBE_SOCK=""
        PROBE_KLOG="$WORKDIR/logs/kernel_probe_${RUN_N}.log"
        PROBE_SNAPS="$TRACE_DIR/memory_log_probe_${RUN_N}"
        if [ "$MEMORY_LOG" = "1" ]; then
            rm -rf "$PROBE_SNAPS"; rm -f "$PROBE_KLOG"
            PROBE_SOCK="$(mktemp -u "${TMPDIR:-/tmp}/bootweaver_mon.XXXXXX")"
            PROBE_MON=(-monitor "unix:$PROBE_SOCK,server,nowait")
            start_observer "$PROBE_SOCK" "$PROBE_SNAPS" "$PROBE_KLOG" \
                "${KSTAT}.probe" "$PROBE_OUT" $((TIMEOUT * PROBE_MULT))
        fi
        python3 "$HERE/uart_harness.py" \
            --console "$PROBE_OUT" --input-log "${INLOG}.probe" \
            --summary "${INSUM}.probe" \
            --plan "$WORKDIR/input_plan.json" \
            --timeout $((TIMEOUT * PROBE_MULT)) --cmd "$CMD" --surface "$SURFACE" \
            ${PROMPT_ARGS[@]+"${PROMPT_ARGS[@]}"} \
            -- "$QEMU" \
            -M "$MACHINE" -m "$MEM" -display none -serial stdio \
            ${ACCEL_ARGS[@]+"${ACCEL_ARGS[@]}"} \
            -kernel "$CONTAINER" ${STORAGE_ARGS[@]+"${STORAGE_ARGS[@]}"} \
            ${PROBE_MON[@]+"${PROBE_MON[@]}"} \
            -d int,nochain -D "$PROBE_LOG" \
            >/dev/null 2>&1 || true
        if [ "$MEMORY_LOG" = "1" ]; then
            stop_observer
            rm -f "$PROBE_SOCK"; rm -rf "$PROBE_SNAPS"
            _SAVE_K="$STATE_KERNEL_LINES $STATE_KERNEL_UNIQUE $STATE_KERNEL_LAST"
            state_kernel_metrics "$PROBE_KLOG"; PROBE_KUNIQ="$STATE_KERNEL_UNIQUE"
            read -r STATE_KERNEL_LINES STATE_KERNEL_UNIQUE STATE_KERNEL_LAST <<< "$_SAVE_K"
        fi
        if [ -f "$PROBE_OUT" ]; then PROBE_BYTES=$(wc -c < "$PROBE_OUT" | tr -d ' '); else PROBE_BYTES=0; fi
        if [ "$PROBE_BYTES" -gt "$CSZ" ]; then TIMEOUT_BOUND="true"; else TIMEOUT_BOUND="false"; fi
        if [ "$PROBE_KUNIQ" != "null" ] && [ "$PROBE_KUNIQ" -gt "${STATE_KERNEL_UNIQUE/null/0}" ]; then
            TIMEOUT_BOUND="true"
        fi
        rm -f "$PROBE_LOG"
    fi
fi

RESET_JSON_F=""
if [ "$HOST_CHANNEL" = "1" ]; then
    RESET_JSON_F="$WORKDIR/logs/reset_${RUN_N}.json"
    python3 "$HERE/memory_log_observer.py" reset-signal --host-log "$HOSTF" --summary "$INSUM" \
        --plan "$MEMORY_LOG_PLAN" > "$RESET_JSON_F" 2>/dev/null || { rm -f "$RESET_JSON_F"; RESET_JSON_F=""; }
fi

KLOG_JSON=null; HOST_JSON=null
[ "$MEMORY_LOG" = "1" ] && [ -f "$KLOG" ] && KLOG_JSON="\"$(state_json_escape "$KLOG")\""
[ -f "$HOSTF" ] && HOST_JSON="\"$(state_json_escape "$HOSTF")\""

INJECTED_TOKEN_JSON="$(state_json_escape "$INJECTED_TOKEN")"
RUN_ERROR_JSON="$(state_json_escape "$STATE_RUN_ERROR")"
ORIGIN_TYPE_JSON="$(state_json_escape "$STATE_ORIGIN_TYPE")"

cat > "$WORKDIR/execution_state.json" <<JSON
{
  "iteration": ${RUN_N},
  "track": 1,
  "exceptions": ${EXC},
  "far": "${FAR}",
  "elr": "${ELR}",
  "origin": {
    "type": "${ORIGIN_TYPE_JSON}",
    "esr": "${STATE_ORIGIN_ESR}",
    "far": "${STATE_ORIGIN_FAR}",
    "elr": "${STATE_ORIGIN_ELR}",
    "block": "${ORIGIN}"
  },
  "console_bytes": ${CSZ},
  "console_uniq": ${CUNIQ},
  "milestone": "${MILESTONE}",
  "milestones_reached": ${MILESTONES_JSON},
  "source_check": { "injected": ${INJECTED}, "token": "${INJECTED_TOKEN_JSON}" },
  "run_failed": $([ "$STATE_RUN_FAILED" -eq 1 ] && echo true || echo false),
  "run_fault": $([ "${STATE_RUN_FAULT:-0}" -eq 1 ] && echo true || echo false),
  "run_fault_line": $(printf '%s' "${STATE_RUN_FAULT_LINE:-}" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))'),
  "run_error": "${RUN_ERROR_JSON}",
  "input": {
    "offered": ${STATE_INPUT_OFFERED},
    "prompt_seen": ${STATE_PROMPT_SEEN},
    "command_sent": ${STATE_COMMAND_SENT},
    "command_blind": ${STATE_COMMAND_BLIND},
    "starved": ${STATE_INPUT_STARVED},
    "supply_capped": ${STATE_SUPPLY_CAPPED},
    "rx_reported": ${STATE_RX_REPORTED},
    "rx_served": ${STATE_RX_SERVED},
    "rx_polls": ${STATE_RX_POLLS},
    "bytes_sent": ${STATE_BYTES_SENT},
    "waiting_for_input": ${STATE_WAITING},
    "summary": "${INSUM}",
    "log": "${INLOG}"
  },
  "storage": {
    "partition_table": "${STORAGE}",
    "token": "${STORAGE_TOKEN_JSON}"
  },
  "timeout_bound": ${TIMEOUT_BOUND},
  "probe_console_bytes": ${PROBE_BYTES},
  "console": "${OUT}",
  "summary": "${SUM}",
  "trace": "${LOG}",
  "kernel_log": ${KLOG_JSON},
  "host_log": ${HOST_JSON}${SURFACE_NOTE_FIELD}
}
JSON

if [ "$HOST_CHANNEL" = "1" ] || [ "$MAX_EXC" -gt 0 ] 2>/dev/null; then
    state_add_channels "$WORKDIR/execution_state.json" "$KSTAT" "${MEMSCAN:-}" "$HOST_LINES" \
        "${RESET_JSON_F:-}" "$TRACE_STATS" "$INSUM" "$PROBE_KUNIQ" "$MEMORY_LOG" "${HOST_MOVED:-0}"
elif [ "$HOST_LINES" -gt 0 ]; then
    state_add_host "$WORKDIR/execution_state.json" "$HOST_LINES" "${HOST_MOVED:-0}"
fi

KERNEL_FIELDS=()
[ "$MEMORY_LOG" = "1" ] && KERNEL_FIELDS=("kernel_lines=${STATE_KERNEL_LINES}" "kernel_uniq=${STATE_KERNEL_UNIQUE}" "kernel_last=${STATE_KERNEL_LAST}")
python3 "$HERE/../records/record.py" "$WORKDIR" metric \
    phase=Run iteration="${RUN_N}" event=run_end timer="run_${RUN_N}" \
    exceptions="${EXC}" console_bytes="${CSZ}" console_uniq="${CUNIQ}" \
    origin_far="${STATE_ORIGIN_FAR}" origin_elr="${STATE_ORIGIN_ELR}" \
    milestone="${MILESTONE}" injected="${INJECTED}" \
    run_failed="$([ "$STATE_RUN_FAILED" -eq 1 ] && echo true || echo false)" \
    ${KERNEL_FIELDS[@]+"${KERNEL_FIELDS[@]}"} \
    >/dev/null 2>&1 || true

if [ "$INJECTED" = "true" ]; then
    echo "★ provenance check: the string '${INJECTED_TOKEN}' is in the emulator source - we printed it, so it does not count as reached." >&2
fi
if [ "$STATE_RUN_FAILED" -eq 1 ]; then
    echo "★ run failed: ${STATE_RUN_ERROR}" >&2
fi
if [ "$TIMEOUT_BOUND" = "true" ]; then
    PROBE_DETAIL="${CSZ}B → ${PROBE_BYTES}B"
    [ "$PROBE_KUNIQ" != "null" ] && PROBE_DETAIL="$PROBE_DETAIL, distinct kernel log lines ${STATE_KERNEL_UNIQUE} → ${PROBE_KUNIQ}"
    echo "★ timeout bound: cut at ${TIMEOUT}s, but $((TIMEOUT * PROBE_MULT))s produced more console (${PROBE_DETAIL}). The wall is run time, not a firmware boot hang." >&2
fi
if [ "$STATE_INPUT_STARVED" = "true" ]; then
    echo "★ input starved: the firmware polled the console ${STATE_RX_POLLS} times and never read our bytes (${INSUM}). A harness problem, not a firmware boot hang." >&2
fi
if [ "$MILESTONE" = "none" ] && [ "$STATE_PROMPT_SEEN" = "false" ] && [ "$STATE_RX_REPORTED" = "true" ] \
   && [ "$STATE_RX_SERVED" != "null" ] && [ "$STATE_RX_SERVED" -gt 0 ]; then
    echo "· input path confirmed: the firmware read ${STATE_RX_SERVED} of our bytes and the surface still did not open - this is a firmware observation." >&2
fi

echo "console=$OUT"
echo "summary=$SUM"
echo "trace=$LOG"
echo "exceptions=$EXC"
echo "console_size=$CSZ"
echo "console_uniq=$CUNIQ"
echo "far=$FAR"
echo "elr=$ELR"
echo "origin_far=$STATE_ORIGIN_FAR"
echo "origin_elr=$STATE_ORIGIN_ELR"
echo "origin_esr=$STATE_ORIGIN_ESR"
echo "milestone=$MILESTONE"
echo "injected=$INJECTED"
echo "run_failed=$STATE_RUN_FAILED"
echo "run_fault=${STATE_RUN_FAULT:-0}"
echo "timeout_bound=$TIMEOUT_BOUND"
echo "storage_partition_table=$STORAGE"
echo "input_offered=$STATE_INPUT_OFFERED"
echo "prompt_seen=$STATE_PROMPT_SEEN"
echo "command_sent=$STATE_COMMAND_SENT"
echo "input_starved=$STATE_INPUT_STARVED"
echo "rx_reported=$STATE_RX_REPORTED"
echo "rx_served=$STATE_RX_SERVED"
echo "rx_polls=$STATE_RX_POLLS"
echo "waiting_for_input=$STATE_WAITING"
echo "host_lines=$HOST_LINES"
[ -f "$HOSTF" ] && echo "host_log=$HOSTF"
[ "$MEMORY_LOG" = "1" ] && echo "memory_log_region=$MEMORY_LOG_REGION"
if [ "$HOST_CHANNEL" = "1" ]; then
    echo "kernel_log=$KLOG"
    echo "kernel_lines=$STATE_KERNEL_LINES"
    echo "kernel_uniq=$STATE_KERNEL_UNIQUE"
    echo "kernel_last_time=$STATE_KERNEL_LAST"
fi
