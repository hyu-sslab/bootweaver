#!/usr/bin/env bash
# build_qemu.sh - incremental ninja build of qemu-system-aarch64 (or, with --list-machines, its machine list); bridged to WSL.
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"

set -u
case "${1:-}" in -h|--help) echo "usage: build_qemu.sh [--list-machines] [qemu_root]"; exit 0 ;; esac

LIST=0
if [ "${1:-}" = "--list-machines" ]; then LIST=1; shift; fi
QEMU_ROOT="${1:-${QEMU_ROOT:-$HOME/qemu-build/qemu-10.2.2}}"

cd "$QEMU_ROOT/build" 2>/dev/null || {
    echo "QEMU build directory not found: $QEMU_ROOT/build (run /bootweaver:init or set QEMU_ROOT)" >&2
    exit 1
}
if [ "$LIST" = 1 ]; then exec ./qemu-system-aarch64 -M help; fi
exec ninja qemu-system-aarch64
