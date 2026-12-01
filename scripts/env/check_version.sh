#!/usr/bin/env bash
# check_version.sh - refuse to run a stale copy of the plugin (BLOCKED_VERSION check); prints JSON.
set -u
case "${1:-}" in -h|--help) echo "usage: check_version.sh [plugin_dir]"; exit 0 ;; esac

PLUGIN_DIR="${1:-$(cd "$(dirname "$0")/../.." && pwd)}"
NAME=bootweaver
CACHE_ROOT="${CACHE_ROOT:-$HOME/.claude/plugins/cache/bootweaver/$NAME}"
REGISTRY="${REGISTRY:-$HOME/.claude/plugins/installed_plugins.json}"

exec bash "$(dirname "$0")/python.sh" env/check_version.py "$PLUGIN_DIR" "$CACHE_ROOT" "$REGISTRY" "$NAME"
