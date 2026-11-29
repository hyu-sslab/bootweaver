#!/usr/bin/env bash
# revert_repair.sh - reverse-patch one iteration's change for a refuted bypass and record the withdrawal.
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"

set -u
case "${1:-}" in -h|--help) echo "usage: revert_repair.sh <workdir> <iteration> [reason]"; exit 0 ;; esac

WD="${1:?workdir required}"
ITERATION="${2:?iteration number required}"
REASON="${3:-no reason given}"

SRC="$WD/emulator"
ITERATIONS="$WD/notes/.record/iterations"
OLD="$ITERATIONS/$ITERATION"
NEW="$ITERATIONS/$((ITERATION + 1))"

json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r\t'; }
fail() { printf '{"reverted":false,"iteration":%s,"reason":"%s"}\n' "$ITERATION" "$(json_escape "$1")"; exit 4; }

[ -d "$OLD" ] || fail "no pre-change snapshot for iteration ${ITERATION} (that iteration did not run in this workspace)"

AFTER="$NEW"
[ -d "$AFTER" ] || AFTER="$SRC"

HAVE_PATCH=0
command -v patch >/dev/null 2>&1 && HAVE_PATCH=1

CHANGED=""; TOUCHED=0
for old in "$OLD"/*; do
    [ -f "$old" ] || continue
    base="$(basename "$old")"
    after="$AFTER/$base"
    cur="$SRC/$base"
    [ -f "$after" ] || continue
    [ -f "$cur" ]   || continue
    cmp -s "$old" "$after" && continue        # this iteration did not touch the file

    if [ "$AFTER" = "$SRC" ] || cmp -s "$after" "$cur"; then
        cp "$old" "$cur" || fail "could not restore $base"
    elif [ "$HAVE_PATCH" -eq 1 ]; then
        if ! diff -u "$old" "$after" 2>/dev/null | patch -R -s -p0 "$cur" >/dev/null 2>&1; then
            fail "the reverse patch of $base does not apply - a later iteration changed the same place. Treat that interaction instead of reverting"
        fi
    else
        fail "no patch command, so an older iteration cannot be reverted (only the last change can)"
    fi
    CHANGED="${CHANGED:+$CHANGED, }$base"
    TOUCHED=$((TOUCHED + 1))
done

[ "$TOUCHED" -gt 0 ] || fail "iteration ${ITERATION} changed no source (nothing to revert)"

BF="$SRC/bypass_records.md"
{
    printf '\n### Bypass withdrawn — iteration %s\n' "$ITERATION"
    printf -- '- **Target**: the change made in iteration %s (%s)\n' "$ITERATION" "$CHANGED"
    printf -- '- **Reason**: %s\n' "$REASON"
    printf -- '- **Method**: reverse patch against the iteration %s snapshot removes only that change (later changes stay)\n' "$ITERATION"
    printf -- '- **Known side effects**: the boot hang that iteration got past may come back - that is the honest state\n'
} >> "$BF"

printf '{"reverted":true,"iteration":%s,"files":"%s","change_key":"revert:%s","bypass_doc":"%s"}\n' \
    "$ITERATION" "$(json_escape "$CHANGED")" "$ITERATION" "$(json_escape "$BF")"
