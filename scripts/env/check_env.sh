#!/usr/bin/env bash
# check_env.sh - runtime preflight and environment-manifest comparison; prints JSON, ok=false means do not start.
set -u
case "${1:-}" in -h|--help) echo "usage: check_env.sh <workdir> [bootloader|early-kernel|rootfs]"; exit 0 ;; esac

case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*)
        if ! command -v wsl.exe >/dev/null 2>&1; then
            printf '{"ok":false,"os":"%s","bridged":false,"problems":[%s],"hint":"%s"}\n' \
                "$(uname -s)" \
                '"this session runs a Windows shell (Git Bash) without wsl.exe, so it cannot switch to Linux"' \
                'Install WSL with wsl --install -d Ubuntu-22.04, then try again.'
            exit 0
        fi
        ;;
esac

BOOTWEAVER_FORWARD="QEMU"
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/platform.sh"

WD="${1:-}"
TARGET="$(printf '%s' "${2:-early-kernel}" | tr '[:upper:]' '[:lower:]')"
HERE="$(cd "$(dirname "$0")" && pwd)"
QEMU_GIVEN="${QEMU:-}"
QEMU="${QEMU:-$HOME/qemu-build/qemu-10.2.2/build/qemu-system-aarch64}"

problems=""
add() { problems="${problems:+$problems|}$1"; }

KERNEL="$(uname -s 2>/dev/null || echo unknown)"
WSL=false
grep -qi microsoft /proc/version 2>/dev/null && WSL=true

case "$KERNEL" in
    Linux|Darwin) ;;
    *) add "unknown shell environment ($KERNEL)" ;;
esac

if [ -n "$WD" ] && [ ! -d "$WD" ]; then
    add "the workspace path is not visible from this shell: $WD"
fi

if [ ! -x "$QEMU" ] && ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
    add "qemu-system-aarch64 not found (QEMU=$QEMU)"
fi
command -v python3 >/dev/null 2>&1 || add "python3 is missing"
command -v ninja   >/dev/null 2>&1 || add "ninja is missing (needed to rebuild the emulator)"
python3 -c 'import capstone' >/dev/null 2>&1 || add "the python capstone module is missing (needed for static analysis)"
command -v lz4 >/dev/null 2>&1 || command -v unlz4 >/dev/null 2>&1 \
    || add "lz4 is missing (needed to unpack the .lz4 files of the BL package)"
if [ "$TARGET" != "bootloader" ]; then
    command -v simg2img >/dev/null 2>&1 \
        || add "simg2img is missing (needed to turn the AP sparse images into raw - goal $TARGET reads the storage)"
fi
if [ "$TARGET" != "bootloader" ]; then
    command -v fdtdump >/dev/null 2>&1 || command -v dtc >/dev/null 2>&1 \
        || add "dtc/fdtdump is missing (needed to parse the DTB - goal $TARGET includes the kernel stage)"
fi

ENV_STATUS=""
if [ -n "$QEMU_GIVEN" ]; then
    ENV_STATUS='{"status":"skipped","reasons":["the QEMU binary was set directly by environment variable, so the environment manifest comparison is skipped"]}'
elif [ -f "$HERE/clean_env.sh" ]; then
    ENV_STATUS="$(bash "$HERE/clean_env.sh" --status 2>/dev/null)" || ENV_STATUS=""
fi

emit_with_python() {
    python3 - "$KERNEL" "$problems" "$WSL" "$ENV_STATUS" <<'PY'
import json, sys
kernel, raw, wsl, env_raw = sys.argv[1], sys.argv[2], sys.argv[3] == "true", sys.argv[4]
problems = [p for p in raw.split("|") if p]
manifest_problem = False
try:
    env = json.loads(env_raw) if env_raw else None
except ValueError:
    env = None
if env is not None and env.get("status") not in ("ok", "skipped"):
    manifest_problem = True
    status = env.get("status")
    why = "; ".join(env.get("reasons") or []) or "does not match the environment manifest"
    label = {"missing": "no QEMU environment built by this plugin",
             "unmarked": "the QEMU tree was not built by this plugin (no marker)",
             "stale": "the QEMU environment is out of date",
             "incomplete": "the QEMU build did not finish"}.get(status, "could not check the environment manifest")
    problems.append("%s - %s" % (label, why))
if env is not None:
    for o in env.get("pip_outdated") or []:
        manifest_problem = True
        if o.get("installed"):
            problems.append("python module %s %s is below the minimum version %s" % (o["name"], o["installed"], o["min"]))
        elif not any(o["name"] in p for p in problems):
            problems.append("python module %s is missing (need >= %s)" % (o["name"], o["min"]))
hint = ""
if problems:
    hint = ("Run /bootweaver:init to install the required tools. "
            "To install them by hand, see scripts/env/setup_env.sh.")
if manifest_problem:
    hint += (" For an environment manifest mismatch, run /bootweaver:init"
             " (rebuilding QEMU takes about 18 minutes).")
out = {
    "ok": not problems,
    "os": kernel,
    "wsl": wsl,
    "problems": problems,
    "hint": hint,
}
if env is not None:
    out["env_manifest"] = {k: env.get(k) for k in
                           ("status", "reasons", "required", "current", "pip_outdated") if k in env}
print(json.dumps(out, ensure_ascii=False))
PY
}

if ! emit_with_python 2>/dev/null; then
    printf '{"ok":false,"os":"%s","wsl":%s,"problems":["python3 is missing, so the environment cannot even be checked"],"hint":"Install python3 in WSL"}\n' \
        "$KERNEL" "$WSL"
fi
