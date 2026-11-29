#!/usr/bin/env bash
# Workflow simulation: workflows/orchestration.js is compiled as the workflow runtime does and run end to end with a
# scripted `agent` (tests/workflow_sim/). The shell commands the workflow emits run for real in a temporary workspace.
# Every mutated copy of the workflow (one broken promise each) must be caught, so the scenarios are known to guard
# something. Needs node.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

run_mutation() {   # run_mutation <flow|neutral> <mutation>: the scenarios of that kind against one mutated workflow
    local scenario
    for scenario in $([ "$1" = neutral ] && echo scenarios_neutral || echo scenarios_flow scenarios_guide); do
        BOOTWEAVER_MUTATE="$2" BOOTWEAVER_TEST_TMP="$PF" node "$SIM/$scenario.js" "$REPO" 2>/dev/null
    done > "$PF/mut_$2.out"
}
export -f run_mutation

workflow_main() {
    local WORKFLOW SIM PF scenario out
    WORKFLOW="$REPO/workflows/orchestration.js"
    SIM="$REPO/tests/workflow_sim"
    PF="$ROOT/workflow"; rm -rf "$PF"; mkdir -p "$PF"

    hdr "workflow simulation"
    if ! command -v node >/dev/null 2>&1; then
        ok "SKIP node is not installed, the workflow simulation is skipped"
        return 0
    fi
    [ -f "$WORKFLOW" ] || { bad "workflows/orchestration.js is missing"; return 0; }

    out=$(node -e '
const fs = require("fs")
const src = fs.readFileSync(process.argv[1], "utf8").replace(/^export const meta/m, "const meta")
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor
try { new AsyncFunction("args", "log", "agent", "phase", "budget", src); console.log("ok") }
catch (e) { console.log("SYNTAX " + e.message) }' "$WORKFLOW" 2>&1)
    chk "orchestration.js compiles as an async function body" "$out" "ok"

    : > "$PF/out.txt"; : > "$PF/err.txt"
    for scenario in "$SIM"/scenarios_*.js; do
        BOOTWEAVER_TEST_TMP="$PF" node "$scenario" "$REPO" >> "$PF/out.txt" 2>> "$PF/err.txt"
    done
    [ -s "$PF/err.txt" ] && bad "a scenario runner wrote to stderr" "$(head -c 400 "$PF/err.txt")"
    local line what detail total=0
    while IFS= read -r line; do
        case "$line" in
            "PASS "*) ok "${line#PASS }"; total=$((total+1)) ;;
            "FAIL "*) what="${line#FAIL }"; detail=""; case "$what" in *" :: "*) detail="${what#* :: }" ;; esac
                      bad "${what%% :: *}" "$detail"; total=$((total+1)) ;;
            *) [ -n "$line" ] && printf '        %s\n' "$line" ;;
        esac
    done < "$PF/out.txt"
    if [ "$total" -ge 50 ]; then ok "the scenarios really ran ($total checks)"
    else bad "too few scenario checks ($total)" "$(head -c 300 "$PF/err.txt")"; fi

    # Every mutation breaks one promise of the workflow; the scenarios must notice each one (only with MUTATIONS=1).
    [ "${MUTATIONS:-}" = 1 ] || return 0
    local kind name
    for kind in flow neutral; do
        for name in $(node "$SIM/common.js" "$REPO" --list-mutations "$kind" 2>/dev/null); do
            printf '%s %s\n' "$kind" "$name"
        done
    done > "$PF/mutations.txt"
    export PF SIM REPO
    xargs -P 6 -L1 bash -c 'run_mutation "$0" "$1"' < "$PF/mutations.txt"
    while read -r kind name; do
        out=$(cat "$PF/mut_$name.out" 2>/dev/null)
        if printf '%s\n' "$out" | grep -q 'mutation did not apply'; then
            bad "mutation $name did not apply" "the code it targets has moved; update the mutation in tests/workflow_sim/common.js"
        elif printf '%s\n' "$out" | grep -q '^FAIL'; then
            ok "mutation $name is caught by the scenarios"
        else
            bad "mutation $name is not caught by the scenarios" "no check guards this promise"
        fi
    done < "$PF/mutations.txt"
}
workflow_main
parts_finish
