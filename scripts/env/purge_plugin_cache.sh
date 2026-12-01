#!/usr/bin/env bash
# purge_plugin_cache.sh - delete stale plugin cache versions and report whether the session loaded the latest.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$HERE/../.." && pwd)"
CACHE_ROOT="${CACHE_ROOT:-$HOME/.claude/plugins/cache}"
REGISTRY="${REGISTRY:-$HOME/.claude/plugins/installed_plugins.json}"

KEEP=""; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP="$2"; shift 2;;
    --dry-run) DRY=1; shift;;
    -h|--help) echo "usage: purge_plugin_cache.sh [--keep VERSION] [--dry-run]"; exit 0;;
    *) shift;;
  esac
done

exec bash "$(dirname "$0")/python.sh" env/purge_plugin_cache.py "$PLUGIN_DIR" "$CACHE_ROOT" "$REGISTRY" "$KEEP" "$DRY"
