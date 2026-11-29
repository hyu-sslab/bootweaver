#!/usr/bin/env bash
# sync_emulator.sh - copy the workspace emulator sources into the QEMU tree and record touched files; prints JSON.
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"

set -u
case "${1:-}" in -h|--help) echo "usage: sync_emulator.sh <workdir> <machine_name> [qemu_root]"; exit 0 ;; esac

WD="${1:?workdir required}"
MACHINE="${2:?machine name required}"
QEMU_ROOT="${3:-${QEMU_ROOT:-$HOME/qemu-build/qemu-10.2.2}}"

SRC="$WD/emulator"
HW="$QEMU_ROOT/hw/arm"
MAP="$SRC/qemu_targets.txt"
TAB="$(printf '\t')"

json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r\t'; }

if [ ! -d "$SRC" ]; then
    printf '{"synced":0,"skipped":true,"reason":"%s does not exist"}\n' "$(json_escape "$SRC")"
    exit 0
fi
if [ ! -d "$HW" ]; then
    printf '{"synced":0,"error":true,"reason":"QEMU source tree not found: %s (set QEMU_ROOT)"}\n' \
        "$(json_escape "$HW")"
    exit 3
fi

MACHINE_FILE="$(printf '%s' "$MACHINE" | tr '-' '_').c"

mapped_dest() {   # $1 = basename -> echoes dest path or empty
    local base="$1" line
    if [ -f "$MAP" ]; then
        line=$(grep -F "${base}${TAB}" "$MAP" 2>/dev/null | tail -1)
        if [ -n "$line" ]; then printf '%s' "${line#*"$TAB"}"; return 0; fi
    fi
    case "$base" in
        emulator.c|emulator_kernel.c)
            [ -f "$HW/$MACHINE_FILE" ] && { printf '%s' "$HW/$MACHINE_FILE"; return 0; }
            ;;
    esac
    [ -f "$HW/$base" ] && { printf '%s' "$HW/$base"; return 0; }
    printf ''
}

HERE="$(cd "$(dirname "$0")" && pwd)"

if [ -f "$MAP" ]; then
    KEEP_TMP="$MAP.tmp.$$"; : > "$KEEP_TMP"; DROPPED=0
    while IFS= read -r mline || [ -n "$mline" ]; do
        mbase="${mline%%"$TAB"*}"
        if [ -n "$mbase" ] && { [ -f "$SRC/$mbase" ] || [ "$mbase" = "$mline" ]; }; then
            printf '%s\n' "$mline" >> "$KEEP_TMP"
        else
            DROPPED=$((DROPPED + 1))
        fi
    done < "$MAP"
    if [ "$DROPPED" -gt 0 ]; then
        mv "$KEEP_TMP" "$MAP"
        echo "sync_emulator: removed ${DROPPED} sources no longer in the workspace from qemu_targets.txt" >&2
    else
        rm -f "$KEEP_TMP"
    fi
fi

REC_ADDED=(); REC_EXISTING=()

SYNCED=0; UNMAPPED=""; TARGETS=""
for cur in "$SRC"/*.c "$SRC"/*.h; do
    [ -f "$cur" ] || continue
    base="$(basename "$cur")"
    dest="$(mapped_dest "$base")"
    if [ -z "$dest" ]; then
        UNMAPPED="${UNMAPPED:+$UNMAPPED, }$base"
        continue
    fi
    if ! cmp -s "$cur" "$dest"; then
        existed=0; [ -e "$dest" ] && existed=1
        cp "$cur" "$dest" || {
            UNMAPPED="${UNMAPPED:+$UNMAPPED, }$base(copy failed)"
            continue
        }
        SYNCED=$((SYNCED + 1))
        case "$dest" in
            "$QEMU_ROOT"/*)
                if [ "$existed" -eq 0 ]; then REC_ADDED+=("${dest#"$QEMU_ROOT"/}")
                else REC_EXISTING+=("${dest#"$QEMU_ROOT"/}"); fi ;;
            *) echo "sync_emulator: copied outside the tree, not recorded in .bootweaver_touched: $dest" >&2 ;;
        esac
    fi
    TARGETS="${TARGETS:+$TARGETS, }$base -> $dest"
    if ! grep -qF "${base}${TAB}${dest}" "$MAP" 2>/dev/null; then
        printf '%s\t%s\n' "$base" "$dest" >> "$MAP"
    fi
done

if [ -f "$HERE/qemu_source.sh" ]; then
    if [ "${#REC_ADDED[@]}" -gt 0 ]; then
        QEMU_SRC="$QEMU_ROOT" bash "$HERE/qemu_source.sh" record --kind A "${REC_ADDED[@]}" >/dev/null \
            || echo "sync_emulator: cannot record the added files in the ledger" >&2
    fi
    if [ "${#REC_EXISTING[@]}" -gt 0 ]; then
        QEMU_SRC="$QEMU_ROOT" bash "$HERE/qemu_source.sh" record "${REC_EXISTING[@]}" >/dev/null \
            || echo "sync_emulator: cannot record the overwritten files in the ledger (without the pristine tarball M and A cannot be told apart)" >&2
    fi
fi

if [ -n "$UNMAPPED" ]; then
    printf '{"synced":%d,"unmapped":"%s","targets":"%s","reason":"target files not found in the QEMU tree; check that they were copied to hw/arm/%s and registered in meson.build"}\n' \
        "$SYNCED" "$(json_escape "$UNMAPPED")" "$(json_escape "$TARGETS")" "$(json_escape "$MACHINE_FILE")"
    exit 3
fi

printf '{"synced":%d,"unmapped":"","targets":"%s"}\n' "$SYNCED" "$(json_escape "$TARGETS")"
exit 0
