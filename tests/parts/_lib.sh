#!/usr/bin/env bash
# Shared helpers for the test parts. Every part sources this and runs alone (bash tests/parts/<name>.sh): it prints
# its own summary line, and run_all.sh runs all parts in parallel and adds the summaries up.
#
# A part looks like:
#     . "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
#     hdr "area"
#     chk "behavior" "$actual" "$expected"
#     parts_finish

if ! declare -F chk >/dev/null 2>&1; then
  REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
  S="$REPO/scripts"; export REPO S
  ROOT="${ROOT:-$(mktemp -d)}"
  PASS=0; FAIL=0
  trap 'rm -rf "$ROOT"' EXIT

  ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
  bad() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; return 0; }
  chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected=$3  actual=$2"; fi; }
  hdr() { printf '\n\033[1m== %s ==\033[0m\n' "$1"; }

  new_ws() {   # new_ws <name> -> prints a minimal workspace directory
    local wd="$ROOT/$1"; mkdir -p "$wd/emulator" "$wd/logs" "$wd/storage"
    printf '### bypass 1\n- Target: t\n- Reason: r\n- Method: m\n- Side effects: s\n' > "$wd/emulator/bypass_records.md"
    echo "$wd"
  }

  # Fake QEMU: prints the console file ($1) and writes the trace file ($2) to -D.
  BIN="$ROOT/bin"; mkdir -p "$BIN"
  make_qemu() {
    cat > "$BIN/fake-qemu" <<EOF
#!/usr/bin/env bash
OUT=""; LOG=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -serial) case "\$2" in file:*) OUT="\${2#file:}";; esac; shift 2;;
    -D) LOG="\$2"; shift 2;;
    *) shift;;
  esac
done
[ -n "\$LOG" ] && cat "$2" > "\$LOG"
if [ -n "\$OUT" ]; then cat "$1" > "\$OUT"; else cat "$1"; fi
EOF
    chmod +x "$BIN/fake-qemu"
  }

  # macOS has no GNU timeout.
  if ! command -v timeout >/dev/null 2>&1; then
    printf '#!/usr/bin/env bash\nshift; exec "$@"\n' > "$BIN/timeout"; chmod +x "$BIN/timeout"
  fi
  export PATH="$BIN:$PATH"
  export TRACE_DIR="$ROOT/_traces"
  export PYTHONDONTWRITEBYTECODE=1
fi

# jget <file|-> <path>...   Print JSON values selected by dotted paths (list indexes are numbers),
# space separated, with Python's str() formatting (True, None, 0x1 stay as they are). "-" reads stdin.
# A missing file, key or index prints nothing.
jget() {
  python3 -c '
import json, sys
src, paths = sys.argv[1], sys.argv[2:]
data = json.load(sys.stdin if src == "-" else open(src))
def walk(node, path):
    for part in path.split("."):
        node = node[int(part)] if isinstance(node, list) else node[part]
    return node
print(*(walk(data, p) for p in paths))
' "$@" 2>/dev/null
}

# jeval <file|-> <python expression>   Evaluate an expression over the parsed JSON bound to `d`
# and print the result. For anything jget cannot say (len, any, comparisons, joins).
jeval() {
  python3 -c '
import json, sys
src = sys.argv[1]
d = json.load(sys.stdin if src == "-" else open(src))
print(eval(sys.argv[2]))
' "$@" 2>/dev/null
}

# A test must never write to the real trace folder: run_emulator.sh deletes old traces there.
parts_trace_guard() {
  [ -n "${HOME:-}" ] || return 0
  local td="${TRACE_DIR:-$HOME/.bootweaver/traces}" real_td real_home
  real_td=$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$td" 2>/dev/null) || real_td="$td"
  real_home=$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$HOME/.bootweaver" 2>/dev/null) || real_home="$HOME/.bootweaver"
  case "$real_td" in
    "$real_home"|"$real_home"/*)
      printf '\033[31mrefused\033[0m TRACE_DIR (%s) is inside the real work folder (%s); old traces would be deleted.\n' "$td" "$HOME/.bootweaver" >&2
      exit 2 ;;
  esac
}
parts_trace_guard

parts_finish() {   # prints the summary line run_all.sh adds up, and exits with the part's status
  printf '\n\033[1m-- result: %d passed / %d failed --\033[0m\n' "$PASS" "$FAIL"
  [ "$FAIL" -eq 0 ]
}
