#!/usr/bin/env bash
# Runs every test part in tests/parts/ in parallel against fake QEMU processes and synthetic inputs (no firmware needed).
# Each part also runs alone (bash tests/parts/<name>.sh). The parts' output is printed in order, followed by a total.
# Usage: bash tests/run_all.sh        JOBS=<n> runs parts in parallel (default 1)
#                                     MUTATIONS=1 also runs the mutated-workflow checks (slow, memory-heavy)
#                                     KEEP_ROOT=1 keeps the scratch folder and the logs
set -u
REPO="$(cd "$(dirname "$0")/.." && pwd)"
export REPO
WORK="$(mktemp -d)"
cleanup() { [ -n "${KEEP_ROOT:-}" ] || rm -rf "$WORK"; }
trap cleanup EXIT

JOBS="${JOBS:-1}"

run_part() {   # run_part <part file>: runs it with its own scratch folder; log and exit code go to $WORK
  local name
  name="$(basename "$1" .sh)"
  ROOT="$WORK/$name.root" bash "$1" > "$WORK/$name.log" 2>&1
  echo $? > "$WORK/$name.rc"
}
export -f run_part
export WORK

parts=("$REPO"/tests/parts/[a-z]*.sh)
printf '%s\n' "${parts[@]}" | xargs -P "$JOBS" -I{} bash -c 'run_part "$1"' _ {}

PASS=0; FAIL=0
for part in "${parts[@]}"; do
  name="$(basename "$part" .sh)"
  cat "$WORK/$name.log"
  counts="$(sed -n 's/.*-- result: \([0-9]*\) passed \/ \([0-9]*\) failed --.*/\1 \2/p' "$WORK/$name.log" | tail -1)"
  if [ -z "$counts" ]; then
    printf '  \033[31mFAIL\033[0m %s ended without a result line (exit code %s)\n' "$name" "$(cat "$WORK/$name.rc" 2>/dev/null)"
    FAIL=$((FAIL+1))
  else
    PASS=$((PASS + ${counts% *})); FAIL=$((FAIL + ${counts#* }))
  fi
done

printf '\n\033[1m======== result: %d passed / %d failed ========\033[0m\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
