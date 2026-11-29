#!/usr/bin/env bash
# setup_env.sh - install BootWeaver dependencies and the pristine QEMU baseline for /bootweaver:init (~18 min).
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/platform.sh"

set -e

usage() {
    cat <<'USAGE'
usage: setup_env.sh [--dry-run] [--replace-unmarked]
  --dry-run           print the plan as JSON without installing; exits 4 or 7 when blocked
  --replace-unmarked  move an unmarked QEMU tree aside (never delete it) and build a new one
exit codes: 0 done, 2 usage or manifest, 4 stopped on an unmarked tree, 5 pip below minimum,
            6 built QEMU is not the required version,
            7 apt install needed but sudo does not work without a password (BLOCKED_ENV)
USAGE
}

HERE="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$HERE/../.." && pwd)"
MANIFEST="${ENV_MANIFEST:-$PLUGIN_DIR/env_manifest.json}"
BUILD_ROOT="${QEMU_BUILD_ROOT:-$HOME/qemu-build}"
STATE="${ENV_STATE:-$HOME/.bootweaver/env.json}"

DRY=0; REPLACE_UNMARKED=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        --replace-unmarked) REPLACE_UNMARKED=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "[bootweaver] init: unknown argument: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

if [ ! -f "$MANIFEST" ]; then
    echo "[bootweaver] init: environment manifest not found: $MANIFEST" >&2
    exit 2
fi

json_get() {   # $1 = file, $2 = python expression over j
    python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"
}
ENV_REVISION="$(json_get "$MANIFEST" 'j["env_revision"]')"
QEMU_VERSION="$(json_get "$MANIFEST" 'j["qemu_version"]')"
PLUGIN_VERSION="$(json_get "$PLUGIN_DIR/.claude-plugin/plugin.json" 'j["version"]' 2>/dev/null || echo unknown)"
PIP_SPECS=()
while IFS= read -r spec; do PIP_SPECS+=("$spec"); done < <(python3 - "$MANIFEST" <<'PY'
import json, sys
for name, spec in sorted(json.load(open(sys.argv[1]))["pip"].items()):
    print("%s>=%s" % (name, spec["min"]))
PY
)

QEMU_DIR="$BUILD_ROOT/qemu-$QEMU_VERSION"
TARBALL_NAME="qemu-$QEMU_VERSION.tar.xz"
TARBALL="$BUILD_ROOT/$TARBALL_NAME"
MARKER="$QEMU_DIR/.bootweaver_created"

ENV_JSON="$(bash "$HERE/clean_env.sh" --status)"
ENV_STATUS="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])' <<<"$ENV_JSON")"
ENV_REASON="$(python3 -c 'import json,sys; print("; ".join(json.load(sys.stdin).get("reasons") or []))' <<<"$ENV_JSON")"

case "$ENV_STATUS" in
    ok)         ACTION=reuse ;;
    incomplete) ACTION=resume ;;
    stale)      ACTION=rebuild ;;
    missing)    ACTION=fresh ;;
    unmarked)   if [ "$REPLACE_UNMARKED" -eq 1 ]; then ACTION=replace_unmarked; else ACTION=blocked_unmarked; fi ;;
    *)          ACTION=fresh ;;
esac

APT_PKGS=(build-essential ninja-build pkg-config
    libglib2.0-dev libpixman-1-dev libslirp-dev
    python3 python3-pip python3-venv
    socat unzip wget curl tar lz4 file
    android-sdk-libsparse-utils
    flex bison device-tree-compiler)
APT_MISSING=(); APT_KNOWN=0
if command -v dpkg-query >/dev/null 2>&1; then
    APT_KNOWN=1
    for pkg in "${APT_PKGS[@]}"; do
        case "$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null)" in
            "install ok installed") ;;
            *) APT_MISSING+=("$pkg") ;;
        esac
    done
else
    APT_MISSING=("${APT_PKGS[@]}")
fi
SUDO=""; SUDO_STATE=not_needed; SUDO_WHY=""
if [ "${#APT_MISSING[@]}" -gt 0 ]; then
    if [ "$(id -u)" -eq 0 ]; then
        SUDO_STATE=root
    elif ! command -v sudo >/dev/null 2>&1; then
        SUDO_STATE=unavailable; SUDO_WHY="there is no sudo command"
    elif sudo -n true </dev/null >/dev/null 2>&1; then
        SUDO=sudo; SUDO_STATE=passwordless
    else
        SUDO_STATE=unavailable; SUDO_WHY="sudo asks for a password (sudo -n true failed)"
    fi
fi

PREV_PIP="$(python3 - "$STATE" <<'PY'
import json, sys
try:
    prev = json.load(open(sys.argv[1]))
    ours = prev.get("created_by") == "bootweaver"
except (OSError, ValueError):
    prev, ours = {}, False
print(json.dumps(sorted(prev.get("pip_installed") or []) if ours else []))
PY
)"

report_plan() {
    python3 - "$ACTION" "$ENV_STATUS" "$ENV_REASON" "$QEMU_DIR" "$ENV_REVISION" "$QEMU_VERSION" \
        "$SUDO_STATE" "$APT_KNOWN" ${APT_MISSING[@]+"${APT_MISSING[@]}"} <<'PY'
import json, sys
action, status, reason, qdir, rev, ver, sudo_state, known = sys.argv[1:9]
missing = sys.argv[9:]
print(json.dumps({"action": action, "env_status": status, "reason": reason, "qemu_dir": qdir,
                  "required": {"env_revision": int(rev), "qemu_version": ver},
                  "rebuild_minutes": 0 if action == "reuse" else 18,
                  "apt": {"needed": bool(missing), "checked": known == "1",
                          "missing": missing, "sudo": sudo_state}}, ensure_ascii=False))
PY
}

if [ "$ACTION" = "blocked_unmarked" ]; then
    report_plan
    {
        echo
        echo "[bootweaver] init: stopped: $QEMU_DIR was not made by this plugin (no .bootweaver_created marker)."
        echo "  - It cannot be trusted as current and may be a separate install, so it is not deleted."
        echo "  - If an older setup_env.sh made it, move it aside (not delete) and build a new one with:"
        echo "      bash $0 --replace-unmarked"
        echo "  - The moved tree stays at $QEMU_DIR.unmarked.<timestamp>."
    } >&2
    exit 4
fi
if [ "$SUDO_STATE" = "unavailable" ]; then
    report_plan
    {
        echo
        echo "BLOCKED_ENV: apt packages must be installed but ${SUDO_WHY}."
        echo "  init runs in the background and cannot ask for a password, so it installed and deleted"
        echo "  nothing and stopped here (exit code 7). Run one of these once in a terminal:"
        echo "    1) install the missing apt packages yourself (installed ones are skipped next time):"
        echo "         sudo apt-get update && sudo apt-get install -y ${APT_MISSING[*]}"
        echo "    2) or make sudo work without a password and run init again (depending on the sudo"
        echo "       configuration this may not carry over to other terminals, so 1) is safer):  sudo -v"
        echo "  Then run /bootweaver:init again; it continues from where it stopped."
    } >&2
    exit 7
fi
if [ "$DRY" -eq 1 ]; then
    report_plan
    exit 0
fi

echo "============================================================"
if [ "$ACTION" = "reuse" ]; then
    echo "[bootweaver] init: checking dependencies (QEMU matches the environment manifest; not rebuilt)"
else
    echo "[bootweaver] init: setting up dependencies (~18 min) [QEMU: $ACTION]"
fi
echo "============================================================"
if [ -n "$ENV_REASON" ]; then echo "[bootweaver] init: environment: $ENV_STATUS - $ENV_REASON"; fi

if [ "${#APT_MISSING[@]}" -eq 0 ]; then
    echo "=== [1/3] apt packages: all installed (no sudo needed) ==="
else
    echo "=== [1/3] installing apt packages (${SUDO_STATE}) ==="
    $SUDO apt-get update
    $SUDO apt-get install -y "${APT_MISSING[@]}"
fi

echo "=== [2/3] pip packages (capstone, meson, ...; minimum versions in env_manifest.json) ==="
PIP_ABSENT="$(python3 - "$MANIFEST" <<'PY'
import json, sys
from importlib import metadata
absent = []
for name in sorted(json.load(open(sys.argv[1]))["pip"]):
    try:
        metadata.version(name)
    except Exception:
        absent.append(name)
print(json.dumps(absent))
PY
)"
pip3 install --break-system-packages "${PIP_SPECS[@]}" || {
    echo "  fallback: retrying with --user"
    pip3 install --user "${PIP_SPECS[@]}"
}

if ! grep -q '/.local/bin' "$HOME/.bashrc" 2>/dev/null; then
    # shellcheck disable=SC2016
    echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
fi
export PATH="$HOME/.local/bin:$PATH"

python3 - "$MANIFEST" <<'PY' || exit 5
import json, re, sys
from importlib import metadata

def vt(v):
    t = tuple(int(x) for x in re.findall(r"\d+", v or ""))
    return t + (0,) * (6 - len(t))

bad = []
for name, spec in sorted(json.load(open(sys.argv[1]))["pip"].items()):
    try:
        have = metadata.version(name)
    except Exception:
        have = None
    if have is None:
        if not spec.get("optional"):
            bad.append("%s is not installed (need >= %s)" % (name, spec["min"]))
        else:
            print("  (optional) %s not installed" % name)
    elif vt(have) < vt(spec["min"]):
        bad.append("%s %s is below the minimum %s" % (name, have, spec["min"]))
    else:
        print("  %s %s (>= %s)" % (name, have, spec["min"]))
if bad:
    print("pip packages below their minimum version:\n  " + "\n  ".join(bad), file=sys.stderr)
    sys.exit(1)
PY

echo "=== [3/3] QEMU $QEMU_VERSION (baseline build, no patches) ==="

write_marker() {   # $1 = building | built
    python3 - "$MARKER" "$1" "$ENV_REVISION" "$QEMU_VERSION" "$PLUGIN_VERSION" <<'PY'
import json, os, subprocess, sys
path, state, rev, ver, plugin = sys.argv[1:6]
try:
    created = json.load(open(path)).get("created_at")
except (OSError, ValueError):
    created = None
if not created:
    created = subprocess.run(["date", "-u", "+%Y-%m-%dT%H:%M:%SZ"], capture_output=True, text=True).stdout.strip()
tmp = path + ".tmp"
with open(tmp, "w") as fh:
    json.dump({"created_by": "bootweaver", "state": state, "env_revision": int(rev),
               "qemu_version": ver, "plugin_version": plugin, "created_at": created},
              fh, ensure_ascii=False, indent=2)
os.replace(tmp, path)
PY
}

case "$ACTION" in
    reuse)
        echo "QEMU matches the environment manifest - not rebuilding."
        ;;
    replace_unmarked)
        ASIDE="$QEMU_DIR.unmarked.$(date +%Y%m%dT%H%M%S)"
        mv "$QEMU_DIR" "$ASIDE"
        echo "moved the unmarked tree aside (not deleted): $ASIDE"
        ;;
    rebuild)
        echo "removing the stale QEMU (marked trees only):"
        bash "$HERE/clean_env.sh" --layers L2 | python3 -c '
import json, sys
for r in json.load(sys.stdin)["removed"]:
    print("  - %s (%s bytes)" % (r["path"], r["bytes"]))'
        if [ -d "$QEMU_DIR" ]; then
            echo "[bootweaver] init: cannot remove the stale tree $QEMU_DIR; not building on top of it" >&2
            exit 1
        fi
        ;;
esac

if [ "$ACTION" != "reuse" ]; then
    mkdir -p "$BUILD_ROOT"
    if [ ! -d "$QEMU_DIR" ]; then
        if [[ ! -f "$TARBALL" ]]; then
            curl -fL -o "$TARBALL.part" "https://download.qemu.org/$TARBALL_NAME"
            mv "$TARBALL.part" "$TARBALL"
            : > "$TARBALL.bootweaver_created"
        fi
        EXTRACT="$(mktemp -d "$BUILD_ROOT/.extract.XXXXXX")"
        tar xf "$TARBALL" -C "$EXTRACT"
        mv "$EXTRACT/qemu-$QEMU_VERSION" "$QEMU_DIR"
        rmdir "$EXTRACT"
        write_marker building
    fi

    cd "$QEMU_DIR"
    if [[ ! -f build/build.ninja ]]; then
        rm -rf build
        mkdir build && cd build
        ../configure \
            --target-list=aarch64-softmmu \
            --disable-werror \
            --disable-sdl \
            --disable-vnc \
            --disable-gtk \
            --disable-docs
    else
        cd build
    fi

    ninja qemu-system-aarch64

    BUILT="$("$QEMU_DIR/build/qemu-system-aarch64" --version | head -1)"
    case "$BUILT" in
        *"$QEMU_VERSION"*) ;;
        *) echo "[bootweaver] init: the built QEMU is not the required version ($QEMU_VERSION): $BUILT" >&2; exit 6 ;;
    esac
    write_marker built

    mkdir -p "$(dirname "$STATE")"
    BUILT_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    python3 - "$STATE" "$MANIFEST" "$ENV_REVISION" "$QEMU_VERSION" "$QEMU_DIR" "$PLUGIN_VERSION" "$BUILT_AT" "$PIP_ABSENT" "$PREV_PIP" <<'PY'
import json, os, sys
from importlib import metadata
state, manifest, rev, ver, qdir, plugin, built_at, absent, prev_pip = sys.argv[1:10]
pip = {}
for name in sorted(json.load(open(manifest))["pip"]):
    try:
        pip[name] = metadata.version(name)
    except Exception:
        pip[name] = None
installed = {n for n in set(json.loads(absent)) | set(json.loads(prev_pip)) if pip.get(n)}
tmp = state + ".tmp"
with open(tmp, "w") as fh:
    json.dump({"created_by": "bootweaver", "env_revision": int(rev), "qemu_version": ver,
               "qemu_dir": qdir, "pip": pip, "pip_installed": sorted(installed),
               "built_at": built_at, "plugin_version": plugin},
              fh, ensure_ascii=False, indent=2)
os.replace(tmp, state)
PY
    echo "recorded the environment state: $STATE (env_revision $ENV_REVISION, QEMU $QEMU_VERSION)"
fi

echo
echo "=== check ==="
"$QEMU_DIR/build/qemu-system-aarch64" --version | head -1
python3 -c "import capstone; print('capstone', capstone.__version__)"
python3 -c "import keystone; print('keystone OK')" || echo "  (keystone optional)"
which meson && meson --version || true
python3 - "$MANIFEST" <<'PY'
import json, shutil, sys
missing = []
for tool in json.load(open(sys.argv[1]))["tools"]:
    if not any(shutil.which(c) for c in tool["any_of"]):
        missing.append("%s (%s)" % ("/".join(tool["any_of"]), tool.get("purpose", "")))
if missing:
    print("  warning: required tools not on PATH: " + ", ".join(missing))
PY

echo
echo "[bootweaver] init: environment ready."
echo "[bootweaver] init: next, put the firmware in bootweaver/inbox/ and run /bootweaver:start"
