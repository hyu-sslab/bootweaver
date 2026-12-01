# shellcheck shell=bash
# shellcheck disable=SC2317
# platform.sh - sourced first by every script: re-runs the script inside WSL when the shell is Windows.
case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) ;;   # Windows shell (Git Bash) - bridge below
    *) return 0 2>/dev/null || exit 0 ;;
esac

[ -n "${BOOTWEAVER_BRIDGED:-}" ] && { return 0 2>/dev/null || exit 0; }

if ! command -v wsl.exe >/dev/null 2>&1; then
    echo "BLOCKED_ENV: this shell is Windows (Git Bash) and wsl.exe was not found." >&2
    echo "  Install WSL (wsl --install -d Ubuntu-22.04) or run claude from a WSL terminal." >&2
    exit 78   # EX_CONFIG
fi

__to_wsl() {
    case "$1" in
        /mnt/*|/home/*|/root/*|/usr/*|/tmp/*|/var/*)
            printf '%s' "$1" ;;
        //wsl.localhost/*/*|//wsl\$/*/*|\\\\wsl.localhost\\*|\\\\wsl\$\\*)
            __unc=$(printf '%s' "$1" | tr "\\\\" "/")
            __unc=${__unc#//*/*/}
            printf '/%s' "$__unc" ;;
        [A-Za-z]:[/\\]*)
            __drive=$(printf '%s' "${1%%:*}" | tr '[:upper:]' '[:lower:]')
            __rest=${1#*:}
            printf '/mnt/%s%s' "$__drive" "$(printf '%s' "$__rest" | tr "\\\\" "/")" ;;
        /[A-Za-z]/*)
            printf '/mnt%s' "$1" ;;
        *)
            printf '%s' "$1" ;;
    esac
}

__self=$(__to_wsl "$0")
__count=$#
while [ "$__count" -gt 0 ]; do
    __a=$1; shift
    set -- "$@" "$(__to_wsl "$__a")"
    __count=$((__count - 1))
done

# wsl.exe passes no environment across, so the variables the scripts read travel as `env NAME=value` arguments.
set -- bash "$__self" "$@"
# A script adds its own inputs in BOOTWEAVER_FORWARD before sourcing this file.
# shellcheck disable=SC2086
for __v in TIMEOUT MAX_EXCEPTIONS MAX_HUNKS MAX_FILES KERNEL_TASK_REGEX EARLY_KERNEL_MIN_LINES CLEAN_MIN_AGE_SEC \
           MIN_FREE_MB TRACE_KEEP CLAUDE_PROJECT_DIR CLAUDE_PLUGIN_ROOT QEMU_ROOT QEMU_SRC QEMU_BUILD_ROOT \
           QEMU_TARBALL TRACE_DIR ENV_MANIFEST ENV_STATE CACHE_ROOT REGISTRY ${BOOTWEAVER_FORWARD:-} \
           $(compgen -e 2>/dev/null | grep '^BOOTWEAVER_' | grep -vxE 'BOOTWEAVER_(BRIDGED|WSL_DISTRO|FORWARD)'); do
    [ -n "${!__v+x}" ] || continue
    set -- "$__v=$(__to_wsl "${!__v}")" "$@"
done
set -- env BOOTWEAVER_BRIDGED=1 "$@"

# Git Bash rewrites arguments that start with / into Windows paths before a Windows program sees them.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
if [ -n "${BOOTWEAVER_WSL_DISTRO:-}" ]; then
    exec wsl.exe -d "$BOOTWEAVER_WSL_DISTRO" -e "$@"
else
    exec wsl.exe -e "$@"
fi
