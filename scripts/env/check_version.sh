#!/usr/bin/env bash
# check_version.sh - refuse to run a stale copy of the plugin (BLOCKED_VERSION check); prints JSON.
set -u
case "${1:-}" in -h|--help) echo "usage: check_version.sh [plugin_dir]"; exit 0 ;; esac

PLUGIN_DIR="${1:-$(cd "$(dirname "$0")/../.." && pwd)}"
MARKET="${MARKET:-bootweaver}"
NAME="${NAME:-bootweaver}"
CACHE_ROOT="${CACHE_ROOT:-$HOME/.claude/plugins/cache/$MARKET/$NAME}"
REGISTRY="${REGISTRY:-$HOME/.claude/plugins/installed_plugins.json}"

python3 - "$PLUGIN_DIR" "$CACHE_ROOT" "$REGISTRY" "$NAME" <<'PY'
import json, os, re, sys

plugin_dir, cache_root, registry, name = sys.argv[1:5]
problems, notes = [], []

def semver(v):
    parts = re.findall(r"\d+", v or "")
    return tuple(int(x) for x in (parts + ["0", "0", "0"])[:3])

def read_version(d):
    path = os.path.join(d, ".claude-plugin", "plugin.json")
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh).get("version")
    except (OSError, json.JSONDecodeError):
        return None

running = read_version(plugin_dir) if plugin_dir else None

catalogue = None
cat_path = os.path.join(plugin_dir or '', '.claude-plugin', 'marketplace.json')
try:
    with open(cat_path, encoding='utf-8') as fh:
        for entry in (json.load(fh).get('plugins') or []):
            if entry.get('name') == name:
                catalogue = entry.get('version')
except (OSError, json.JSONDecodeError):
    pass
if running and catalogue and semver(running) != semver(catalogue):
    problems.append(
        f"plugin.json ({running}) and marketplace.json ({catalogue}) disagree"
        f"; a lower catalogue version never delivers the update to users")

registered, install_path = None, None
try:
    with open(registry, encoding="utf-8") as fh:
        data = json.load(fh)
    for key, entries in (data.get("plugins") or {}).items():
        if name not in key:
            continue
        for e in entries or []:
            if registered is None or semver(e.get("version")) > semver(registered):
                registered, install_path = e.get("version"), e.get("installPath")
except (OSError, json.JSONDecodeError):
    notes.append(f"cannot read the install registry ({registry})")

cached = []
if os.path.isdir(cache_root):
    cached = sorted((d for d in os.listdir(cache_root)
                     if os.path.isdir(os.path.join(cache_root, d))), key=semver)
else:
    notes.append(f"no plugin cache ({cache_root})")

candidates = [v for v in cached if v] + ([running] if running else [])
available = max(candidates, key=semver) if candidates else None

is_dev = bool(plugin_dir) and os.path.abspath(cache_root) not in os.path.abspath(plugin_dir)

state = "unknown"
if running and available:
    if semver(running) < semver(available):
        state = "stale"
        problems.append(
            f"a newer version {available} than the running {running} is on this computer")
    else:
        state = "dev" if is_dev else "current"

if registered and available and semver(registered) < semver(available):
    state = "stale"
    problems.append(
        f"the session loaded {registered} but the latest on this computer is {available}"
        f"; skills and agents are from the stale version")
if running and registered and semver(running) != semver(registered):
    problems.append(
        f"the scripts' version ({running}) differs from the loaded version ({registered})"
        f"; scripts and prompts may come from different releases")

if not running:
    notes.append("plugin.json not found, so the running version is unknown")

hint = (
    "To fix:\n"
    "  1) /plugin marketplace update bootweaver\n"
    "  2) /plugin install bootweaver@bootweaver   (register the latest)\n"
    "  3) /reload-plugins   or restart Claude Code\n"
    "  4) if that fails: rm -rf ~/.claude/plugins/cache/bootweaver and reinstall\n"
    "Check: /bootweaver:start in the command list means the latest is loaded."
)

print(json.dumps({
    "ok": not problems,
    "state": state,
    "running": running,
    "registered": registered,
    "available": available,
    "cached": cached,
    "install_path": install_path,
    "dev_checkout": is_dev,
    "problems": problems,
    "notes": notes,
    "hint": hint,
}, ensure_ascii=False))
PY
