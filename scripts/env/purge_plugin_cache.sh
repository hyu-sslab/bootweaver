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

python3 - "$PLUGIN_DIR" "$CACHE_ROOT" "$REGISTRY" "$KEEP" "$DRY" <<'PY'
import json, os, re, shutil, sys

plugin_dir, cache_root, registry, keep_arg, dry = sys.argv[1:6]
dry = dry == "1"

def semver(v):
    return tuple(int(x) for x in re.findall(r"\d+", v or "0")[:3] or [0])

def dir_bytes(path):
    """Size of a tree without following symlinks - what removing it frees."""
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.lstat(os.path.join(root, name)).st_size
            except OSError:
                pass
    return total

def repo_version():
    path = os.path.join(plugin_dir, ".claude-plugin", "plugin.json")
    try:
        with open(path) as fh:
            return json.load(fh).get("version")
    except (OSError, ValueError):
        return None

def session_version():
    """What this session actually loaded - the only version that is running."""
    try:
        with open(registry) as fh:
            blob = fh.read()
    except OSError:
        return None
    best = None
    for m in re.finditer(r'bootweaver[^{}]*?"version"\s*:\s*"([0-9][0-9.]*)"', blob):
        if best is None or semver(m.group(1)) > semver(best):
            best = m.group(1)
    return best

version_dirs = []
if os.path.isdir(cache_root):
    for market in sorted(os.listdir(cache_root)):
        base = os.path.join(cache_root, market, "bootweaver")
        if not os.path.isdir(base):
            continue
        for name in sorted(os.listdir(base)):
            full = os.path.join(base, name)
            if os.path.isdir(full) and re.fullmatch(r"\d+(\.\d+)*", name):
                version_dirs.append((name, full))

repo = repo_version()
keep = keep_arg or repo or (max((v for v, _ in version_dirs), key=semver)
                            if version_dirs else None)

removed, kept, failed = [], [], []
removed_detail, kept_detail = [], []
for version, path in version_dirs:
    if version == keep:
        kept.append(version)
        kept_detail.append({"version": version, "path": path})
        continue
    size = dir_bytes(path)
    if dry:
        removed.append(version)
        removed_detail.append({"version": version, "path": path, "bytes": size})
        continue
    try:
        shutil.rmtree(path)
        removed.append(version)
        removed_detail.append({"version": version, "path": path, "bytes": size})
    except OSError as exc:
        failed.append(f"{version}: {exc}")

pyc = 0
pyc_detail = []
for root, dirs, files in os.walk(plugin_dir):
    if "__pycache__" in dirs:
        target = os.path.join(root, "__pycache__")
        size = dir_bytes(target)
        if not dry:
            try:
                shutil.rmtree(target)
            except OSError:
                pass
        pyc += 1
        pyc_detail.append({"path": target, "bytes": size})
        dirs.remove("__pycache__")

session = session_version()
needs_restart = bool(session and keep and semver(session) < semver(keep))
if session is None:
    note = ("cannot tell which version the session loaded: the plugin registry is unreadable "
            "(expected in a development checkout).")
elif needs_restart:
    lost = session in removed
    note = (f"the session loaded {session} but the latest is {keep}. "
            "The cache was cleaned, but **what is already loaded does not change**"
            + (f"; {session} was just removed, so this session's commands may fail until a restart."
               if lost else ";")
            + " Run the steps below, restart Claude Code and run the command again.")
else:
    note = f"the session loaded the latest version ({session or keep})."

print(json.dumps({
    "ok": not needs_restart and not failed,
    "keep": keep,
    "repo_version": repo,
    "session_version": session,
    "removed": removed,
    "kept": kept,
    "removed_detail": removed_detail,
    "kept_detail": kept_detail,
    "failed": failed,
    "pycache_removed": pyc,
    "pycache_detail": pyc_detail,
    "dry_run": dry,
    "needs_restart": needs_restart,
    "note": note,
    "commands": [
        "/plugin marketplace update bootweaver",
        "/plugin install bootweaver@bootweaver",
    ] if needs_restart else [],
}, ensure_ascii=False, indent=2))
sys.exit(1 if needs_restart or failed else 0)
PY
