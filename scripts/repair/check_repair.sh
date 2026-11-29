#!/usr/bin/env bash
# check_repair.sh - enforce one change per iteration and a complete bypass record (snapshot | verify | restore).
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"
set -u
case "${1:-}" in -h|--help) echo "usage: check_repair.sh <workdir> snapshot [iteration]|verify|restore"; exit 0 ;; esac

WD="${1:-}"; OP="${2:-}"; ITERATION="${3:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
[ -n "$WD" ] && [ -n "$OP" ] || { echo "usage: check_repair.sh <workdir> snapshot [iteration]|verify|restore" >&2; exit 1; }

SRC="$WD/emulator"
PRE="$WD/notes/.record/pre"
PRE_LEDGER="$WD/notes/.record/pre_ledger.md"
PRE_LEDGER_NAME="$WD/notes/.record/pre_ledger.name"
ITERATIONS="$WD/notes/.record/iterations"
MAX_FILES="${MAX_FILES:-3}"
MAX_HUNKS="${MAX_HUNKS:-3}"

bypass_file() {
    if [ -f "$SRC/bypass_records.md" ]; then echo "$SRC/bypass_records.md"; else echo ""; fi
}

case "$OP" in
  snapshot)
    rm -rf "$PRE"; mkdir -p "$PRE"
    find "$SRC" -maxdepth 1 -type f \( -name '*.c' -o -name '*.h' \) \
        -exec cp {} "$PRE/" \; 2>/dev/null || true
    if [ -n "$ITERATION" ]; then
        rm -rf "${ITERATIONS:?}/${ITERATION:?}"; mkdir -p "$ITERATIONS/$ITERATION"
        cp "$PRE"/* "$ITERATIONS/$ITERATION/" 2>/dev/null || true
    fi
    SBF="$(bypass_file)"
    if [ -n "$SBF" ]; then
        cp "$SBF" "$PRE_LEDGER" 2>/dev/null || true
        basename "$SBF" > "$PRE_LEDGER_NAME"
    else
        rm -f "$PRE_LEDGER"
        : > "$PRE_LEDGER_NAME"
    fi
    echo "check_repair: snapshot $(find "$PRE" -type f 2>/dev/null | wc -l | tr -d ' ') files${ITERATION:+ (iteration $ITERATION)}"
    ;;

  verify)
    [ -d "$PRE" ] || { echo '{"pass":false,"reason":"no snapshot - run snapshot before the change"}'; exit 1; }

    changed_files=0; total_hunks=0; changed_list=""
    for cur in "$SRC"/*.c "$SRC"/*.h; do
        [ -f "$cur" ] || continue
        base="$(basename "$cur")"
        old="$PRE/$base"
        if [ ! -f "$old" ]; then
            changed_files=$((changed_files + 1))
            total_hunks=$((total_hunks + 1))
            changed_list="$changed_list $base(new)"
            continue
        fi
        h=$(diff -u "$old" "$cur" 2>/dev/null | grep -c '^@@' || true)
        if [ "$h" -gt 0 ]; then
            changed_files=$((changed_files + 1))
            total_hunks=$((total_hunks + h))
            changed_list="$changed_list $base($h)"
        fi
    done

    count_field() {   # $1 = field regex
        local n
        n=$(grep -cE "^[[:space:]>*+-]*\**[[:space:]]*$1[[:space:]]*\**[[:space:]]*[:：]" "$2" 2>/dev/null)
        echo "${n:-0}"
    }

    BF="$(bypass_file)"
    if [ -n "$BF" ]; then
        n_target=$(count_field 'Target' "$BF")
        n_reason=$(count_field 'Reason' "$BF")
        n_method=$(count_field 'Method' "$BF")
        n_effect=$(count_field '(Known[[:space:]]+)?[Ss]ide[[:space:]]+effects?' "$BF")
    else
        n_target=0; n_reason=0; n_method=0; n_effect=0
    fi

    bypass_ok=true
    if [ "$n_target" -eq 0 ] \
       || [ "$n_target" -ne "$n_reason" ] \
       || [ "$n_target" -ne "$n_method" ] \
       || [ "$n_target" -ne "$n_effect" ]; then
        bypass_ok=false
    fi

    LEDGER_ISSUES=0; LEDGER_MSG=""
    if [ -n "$BF" ] && [ "$n_target" -gt 0 ] && command -v python3 >/dev/null 2>&1 \
       && [ -f "$HERE/../verify/check_provenance.py" ]; then
        BASE_ARGS=(); [ -f "$PRE_LEDGER" ] && BASE_ARGS=(--baseline "$PRE_LEDGER")
        LJ="$(python3 "$HERE/../verify/check_provenance.py" ledger "$WD" ${BASE_ARGS[@]+"${BASE_ARGS[@]}"} 2>/dev/null)" || true
        if [ -n "$LJ" ]; then
            LPARSED="$(printf '%s' "$LJ" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
iss = d.get("issues") or []
print(len(iss))
print(" / ".join(i.get("message", "") for i in iss[:3]))
' 2>/dev/null)" || LPARSED=""
            LEDGER_ISSUES="$(printf '%s\n' "$LPARSED" | sed -n 1p)"
            LEDGER_MSG="$(printf '%s\n' "$LPARSED" | sed -n 2p | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\r\t')"
            case "$LEDGER_ISSUES" in ''|*[!0-9]*) LEDGER_ISSUES=0;; esac
        fi
    fi

    pass=true; reason=""
    if [ "$changed_files" -eq 0 ]; then
        pass=false; reason="no source changed (the fixer changed nothing)"
    elif [ "$changed_files" -gt "$MAX_FILES" ]; then
        pass=false; reason="${changed_files} source files changed at once - over the limit (${MAX_FILES}), which breaks one change per iteration"
    elif [ "$total_hunks" -gt "$MAX_HUNKS" ]; then
        pass=false; reason="${total_hunks} hunks changed, over the limit (${MAX_HUNKS}) - several changes look bundled"
    elif [ "$bypass_ok" != true ]; then
        pass=false; reason="the bypass record lacks some of the four fields (Target=$n_target Reason=$n_reason Method=$n_method Side effects=$n_effect)"
    elif [ "$LEDGER_ISSUES" -gt 0 ]; then
        pass=false; reason="the bypass record has ${LEDGER_ISSUES} problems: ${LEDGER_MSG}"
    fi

    printf '{"pass":%s,"changed_files":%d,"total_hunks":%d,"changed":"%s","bypass_entries":%d,"bypass_ok":%s,"bypass_issues":%d,"reason":"%s"}\n' \
        "$pass" "$changed_files" "$total_hunks" "${changed_list# }" \
        "$n_target" "$bypass_ok" "$LEDGER_ISSUES" "$reason"

    [ "$pass" = true ] || exit 2
    ;;

  restore)
    [ -d "$PRE" ] || { echo "check_repair: no snapshot to restore" >&2; exit 1; }
    for old in "$PRE"/*; do
        [ -f "$old" ] || continue
        cp "$old" "$SRC/$(basename "$old")"
    done
    REMOVED=""
    for cur in "$SRC"/*.c "$SRC"/*.h; do
        [ -f "$cur" ] || continue
        [ -f "$PRE/$(basename "$cur")" ] && continue
        rm -f "$cur" && REMOVED="$REMOVED $(basename "$cur")"
    done
    LEDGER_NOTE=""
    if [ -f "$PRE_LEDGER_NAME" ]; then
        LNAME="$(basename "$(cat "$PRE_LEDGER_NAME" 2>/dev/null)")"
        if [ -n "$LNAME" ] && [ "$LNAME" != "." ] && [ -f "$PRE_LEDGER" ]; then
            cp "$PRE_LEDGER" "$SRC/$LNAME"
            LEDGER_NOTE="; the bypass record ($LNAME) is back to the snapshot too"
        elif [ -z "$LNAME" ] || [ "$LNAME" = "." ]; then
            if [ -f "$SRC/bypass_records.md" ]; then
                rm -f "$SRC/bypass_records.md"
                LEDGER_NOTE="; the bypass record written this iteration was removed"
            fi
        fi
    fi
    echo "check_repair: the rejected change was restored to the snapshot${REMOVED:+ (new sources removed:$REMOVED)}${LEDGER_NOTE}"
    ;;

  *) echo "check_repair: unknown op '$OP'" >&2; exit 1;;
esac
