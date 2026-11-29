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

if [ -n "${BOOTWEAVER_WSL_DISTRO:-}" ]; then
    BOOTWEAVER_BRIDGED=1 exec wsl.exe -d "$BOOTWEAVER_WSL_DISTRO" -e bash "$__self" "$@"
else
    BOOTWEAVER_BRIDGED=1 exec wsl.exe -e bash "$__self" "$@"
fi
