#!/usr/bin/env bash
# journal.sh - append sessions, iterations, decisions and verbatim prompts to <workdir>/JOURNAL.md with real timestamps.
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"
set -e

usage() {
  cat <<'USAGE'
usage: journal.sh <workdir> <op> [args...]
  session-start <name> [detail]           session-end <name> [result]
  try-start <n> [title]                   try-end <n> [cause] [analysis] [fix] [evidence]
  phase <name>                            decision <what> <choice> [basis]
  note <text>                             prompt <verbatim text> [phase] [iteration]
  hypothesis <claim> [how to check]       resolution <boot hang> [tried] [fix] [evidence]
USAGE
}
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
WD="${1:-}"; OP="${2:-}"; shift 2 2>/dev/null || { usage >&2; exit 1; }
[ -n "$WD" ] || { echo "journal: workdir is required" >&2; exit 1; }
J="$WD/JOURNAL.md"; S="$WD/notes/.journal"; mkdir -p "$S"

now() { date +%Y-%m-%dT%H:%M:%S%z; }
epoch() { date +%s; }
elapsed() { local d=$(( $(epoch) - ${1:-$(epoch)} )); printf '%dh%02dm%02ds' $((d/3600)) $(((d%3600)/60)) $((d%60)); }
init() {
  [ -f "$J" ] || {
    echo "# JOURNAL — run record ($WD)"
    echo
    echo "> Every timestamp is real \`date\` output. Sessions and iterations (cause / analysis / fix)"
    echo "> with start and end times, appended by scripts/records/journal.sh."
    echo
  } > "$J"
}

case "$OP" in
  session-start)
    init; epoch > "$S/session.epoch"
    { echo; echo "---"; echo; echo "## [SESSION] $1 — ${2:-}"; echo "- Started: $(now)"; echo "- Iterations:"; } >> "$J"
    echo "journal: session-start '$1' @ $(now)";;
  session-end)
    { echo "- Finished: $(now)  (took $(elapsed "$(cat "$S/session.epoch" 2>/dev/null)"))"; echo "- Result: ${2:-}"; } >> "$J"
    echo "journal: session-end '$1' @ $(now)";;
  try-start)
    init; epoch > "$S/try_$1.epoch"
    { echo "  - ### try #$1 — ${2:-}"; echo "    - Started: $(now)"; } >> "$J"
    echo "journal: try-start #$1 @ $(now)";;
  try-end)
    { echo "    - Finished: $(now)  (took $(elapsed "$(cat "$S/try_$1.epoch" 2>/dev/null)"))"
      echo "    - Cause: ${2:-}"; echo "    - Analysis: ${3:-}"; echo "    - Fix: ${4:-}"
      [ -n "${5:-}" ] && echo "    - Evidence: $5"; } >> "$J"
    echo "journal: try-end #$1 @ $(now)";;
  phase)
    init; { echo; echo "  **[PHASE] $1** — $(now)"; } >> "$J"; echo "journal: phase '$1'";;
  decision)
    init; echo "  - Decision ($(now)): ${1:-} → ${2:-} (basis: ${3:-})" >> "$J"
    echo "journal: decision '${1:-}' → '${2:-}'";;
  note)
    init; echo "  - Note ($(now)): ${1:-}" >> "$J"; echo "journal: note";;
  prompt)
    init
    { echo "  - **[PROMPT]** $(now)${2:+  phase=$2}${3:+ iteration=$3}"
      echo '    ```text'
      printf '%s\n' "${1:-}" | sed 's/^/    /'
      echo '    ```'; } >> "$J"
    echo "journal: prompt @ $(now)";;
  hypothesis)
    init
    { echo "  - Hypothesis ($(now)): ${1:-}"; echo "    - How to check: ${2:-}"; } >> "$J"
    echo "journal: hypothesis";;
  resolution)
    init
    { echo "  - **[RESOLVED]** ${1:-} — $(now)"
      echo "    - Tried: ${2:-}"; echo "    - Fix: ${3:-}"; echo "    - Evidence: ${4:-}"; } >> "$J"
    echo "journal: resolution '${1:-}'";;
  *) echo "journal: unknown op '$OP'" >&2; usage >&2; exit 1;;
esac
