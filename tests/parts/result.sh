#!/usr/bin/env bash
# tests/parts/result.sh - scripts/records/write_result.py: RESULT.md from a run summary and the workspace records.
# Usage: bash tests/parts/result.sh
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

result_main() {
    local WR="$REPO/scripts/records/write_result.py" WS OUT
    WS="$ROOT/result/ws_demo"; rm -rf "$ROOT/result"; mkdir -p "$WS/logs" "$WS/emulator"
    export PYTHONDONTWRITEBYTECODE=1

    hdr "result 1. a completed run"
    printf 'console\n' > "$WS/logs/console_7.txt"
    printf '0.1 Linux version\n' > "$WS/logs/kernel_7.log"
    cat > "$WS/emulator/bypass_records.md" <<'EOF'
## #1 UART model
- Target: UART receive register
- Reason: no hardware
- Method: model the FIFO
- Side effects: none of the line status bits are modelled
- Meta: kind=M; mark=X; scope=A; derivation=semi

## #2 digest compare forced
- Target: the AVB digest comparison
- Reason: the hash engine is hardware
- Method: force equal
- Side effects: the image digest is not verified
- Meta: kind=P; mark=F; scope=C; derivation=manual

## #3 kernel text patch
- Target: a kernel security check
- Reason: the check reads a fuse
- Method: branch patched
- Side effects: the fuse value is not checked
- Meta: kind=P; mark=K; scope=C; derivation=manual
EOF
    OUT=$(python3 "$WR" "$WS" --summary - 2>&1 <<'EOF'
{"goal": "early-kernel", "goals": ["preloader_entry", "verify_ok", "kernel_handoff", "early_kernel"],
 "milestone_states": {"preloader_entry": "reached", "verify_ok": "reached_bypassed", "kernel_handoff": "reached", "early_kernel": "reached"},
 "stop_reason": null, "verdict": "VERIFIED", "verification_bypasses": 1, "evidence_iteration": 7, "iterations_run": 7,
 "early_kernel_basis": {"channel": "memory_log", "banner": "observed", "iteration": 7},
 "negative_test": {"performed": true}}
EOF
)
    chk "write_result.py prints the RESULT.md path" "$OUT" "$WS/RESULT.md"
    R="$WS/RESULT.md"
    chk "the goal is stated" "$(grep -c '^| Execution goal | early-kernel |$' "$R")" "1"
    chk "a completed run says completed" "$(grep -c '^| Outcome | completed |$' "$R")" "1"
    chk "the verdict carries the verification-bypass count" \
        "$(grep -c 'VERIFIED (provenance checks passed) · 1 verification bypass · verify_ok: reached_bypassed' "$R")" "1"
    chk "kernel_handoff points at the console of the evidence iteration" "$(grep -c '^| `kernel_handoff` | reached | `logs/console_7.txt` |$' "$R")" "1"
    chk "early_kernel points at the memory-dump kernel log and says the banner was observed" \
        "$(grep -c '^| `early_kernel` | reached | `logs/kernel_7.log` - memory_log channel, kernel banner observed |$' "$R")" "1"
    chk "verify_ok keeps its reached_bypassed state" "$(grep -c '^| `verify_ok` | reached_bypassed |' "$R")" "1"
    chk "applied changes are counted by category" "$(grep -c '^1 substitution, 1 patch, 1 bypass, 0 unclassified. Full records: \[emulator/bypass_records.md\]' "$R")" "1"
    chk "a mark F entry is a bypass" "$(grep -c '^| 2 | bypass | P | F |' "$R")" "1"
    chk "a kind P entry without mark F is a patch" "$(grep -c '^| 3 | patch | P | K |' "$R")" "1"
    chk "the reproduce section names the start and export commands" \
        "$(grep -c '/bootweaver:start early-kernel\|/bootweaver:export ws_demo' "$R")" "2"

    hdr "result 2. a stopped run"
    rm -f "$WS/emulator/bypass_records.md"
    python3 "$WR" "$WS" --summary - >/dev/null 2>&1 <<'EOF'
{"goal": "rootfs", "goals": ["preloader_entry", "kernel_handoff"], "milestone_states": {"preloader_entry": "reached", "kernel_handoff": "not_reached"},
 "stop_reason": "BLOCKED_BUILD", "verdict": null, "verification_bypasses": null, "evidence_iteration": 3, "iterations_run": 3}
EOF
    chk "a stop names its code" "$(grep -c '^| Outcome | stopped: BLOCKED_BUILD |$' "$R")" "1"
    chk "no verdict is claimed before verification" "$(grep -c 'not measured (the run stopped before verification)' "$R")" "1"
    chk "an unassessed bypass count is not zero" "$(grep -c '^| Verification bypasses | not assessed |$' "$R")" "1"
    chk "an unreached milestone has no evidence path" "$(grep -c '^| `kernel_handoff` | not_reached | - |$' "$R")" "1"
    chk "a missing ledger is said" "$(grep -c 'No bypass records' "$R")" "1"
    chk "a stopped run points at RESUME.md" "$(grep -c 'RESUME.md' "$R")" "1"

    hdr "result 3. bad input"
    python3 "$WR" "$ROOT/result/nope" --summary - </dev/null >/dev/null 2>&1
    chk "a missing workspace exits 2" "$?" "2"
    printf 'not json' | python3 "$WR" "$WS" --summary - >/dev/null 2>&1
    chk "an unreadable summary exits 2" "$?" "2"
    rm -rf "$ROOT/result"
}
result_main
parts_finish
