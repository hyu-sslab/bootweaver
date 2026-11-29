#!/usr/bin/env bash
# python.sh - run scripts/<path>.py through the same WSL bridge as the shell scripts (usage: python.sh <script.py> [args...]).
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/platform.sh"

set -u
case "${1:-}" in -h|--help) echo "usage: python.sh <script.py> [args...]"; exit 0 ;; esac
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
PY="${1:?usage: python.sh <script.py> [args...]}"; shift
exec python3 "$SCRIPTS/$PY" "$@"
