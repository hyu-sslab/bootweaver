#!/usr/bin/env bash
# export_artifact.sh - assemble a finished workspace into a run-without-building reproduction artifact.
BOOTWEAVER_FORWARD="WS DEST QEMU MACHINE FAMILY SURFACE INPUT_CMD RUN_TIMEOUT_S BUNDLE_FIRMWARE CONTAINER CPU MEM SMP SKIP_SUM_CHECK KENTRY_TOKEN PROMPT_TOKEN MON_ARGS STORAGE_ARGS"
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"
set -e

usage() {
  cat <<'USAGE'
usage: WS=<workspace> DEST=<artifact dir> MACHINE=<qemu machine> [CPU=] [SMP=8] [MEM=2G] [INPUT_CMD=help]
       [SURFACE=shell|fastboot|none] [FAMILY=] [BUNDLE_FIRMWARE=1] [QEMU=<binary>] export_artifact.sh
USAGE
}
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
: "${WS:?WS (workspace) is required}"; : "${DEST:?DEST (artifact directory) is required}"
: "${MACHINE:?MACHINE (QEMU machine name) is required}"
CPU="${CPU:-}"; SMP="${SMP:-8}"; MEM="${MEM:-2G}"; INPUT_CMD="${INPUT_CMD:-help}"
SURFACE="${SURFACE:-shell}"; FAMILY="${FAMILY:-}"; BUNDLE_FIRMWARE="${BUNDLE_FIRMWARE:-1}"

mkdir -p "$DEST"/{bin,firmware,emulator,scripts,evidence,docs}

QEMU="${QEMU:-${QEMU_ROOT:-$HOME/qemu-build/qemu-10.2.2}/build/qemu-system-aarch64}"
if [ -n "${QEMU:-}" ] && [ -x "$QEMU" ]; then
  cp "$QEMU" "$DEST/bin/qemu-system-aarch64"; echo "  bin/qemu-system-aarch64 (prebuilt)"
else
  echo "  no prebuilt QEMU: the recipient must build it with scripts/build.sh"
fi

python3 "$(dirname "$0")/report_cost.py" "$WS" >/dev/null 2>&1 \
  || echo "  run analysis (COST.md) failed: check the jsonl records"

for f in RESULT.md VERIFICATION.md COST.md ITERATIONS.md JOURNAL.md ANALYSIS.md INPUT.md RESUME.md \
         metrics.jsonl iterations.jsonl blockers.jsonl provenance_report.json analysis.json \
         execution_state.json execution_record.json; do
  [ -f "$WS/$f" ] && cp "$WS/$f" "$DEST/evidence/"
done
cp "$WS"/logs/console_*.txt "$WS"/logs/*.summary.txt "$DEST/evidence/" 2>/dev/null || true
cp "$WS"/logs/kernel_*.log "$WS"/logs/host_*.txt "$WS"/logs/memory_log_*.json \
   "$WS"/logs/reset_*.json "$WS"/logs/avb_negative.txt "$DEST/evidence/" 2>/dev/null || true
cp "$WS"/logs/input_*.txt "$WS"/input_summary.json "$DEST/evidence/" 2>/dev/null || true

P="$(dirname "$0")"
CONTAINER_SRC="${CONTAINER:-}"
if [ -z "$CONTAINER_SRC" ]; then
  for c in "$WS"/bootloader/sboot.bin "$WS"/bootloader/*.bin "$WS"/bootloader/*.img \
           "$WS"/unpacked/sboot.bin; do
    [ -f "$c" ] && { CONTAINER_SRC="$c"; break; }
  done
fi
CONTAINER_NAME="sboot.bin"; [ -n "$CONTAINER_SRC" ] && CONTAINER_NAME="$(basename "$CONTAINER_SRC")"
STORAGE_SRC="${BOOTWEAVER_STORAGE_IMAGE:-$WS/storage/storage.img}"
[ -s "$STORAGE_SRC" ] || STORAGE_SRC=""

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

if [ "$BUNDLE_FIRMWARE" = "0" ]; then
  : > "$DEST/firmware/SHA256SUMS"
  [ -n "$CONTAINER_SRC" ] && echo "$(sha256_of "$CONTAINER_SRC")  $CONTAINER_NAME" >> "$DEST/firmware/SHA256SUMS" \
    || echo "  warning: bootloader container not found (not in SHA256SUMS)"
  [ -n "$STORAGE_SRC" ] && echo "$(sha256_of "$STORAGE_SRC")  storage.img" >> "$DEST/firmware/SHA256SUMS" \
    || echo "  warning: no storage image (storage.img), not in SHA256SUMS"
  cat > "$DEST/firmware/README.txt" <<README
This artifact does not include the firmware (copyright, size). Put two files in this folder to run run.sh:

  $CONTAINER_NAME   the bootloader container, taken from your own copy of the firmware package
  storage.img           the synthesized boot storage; see below

SHA256SUMS holds the hashes of both files from the run this artifact recorded. run.sh checks them before
starting and stops on a mismatch, so a run on different inputs is never presented as the same
reproduction. To use different files on purpose: SKIP_SUM_CHECK=1 bash run.sh (the result can then
not be called the same as this artifact's record).

Building storage.img
  1) storage_layout.json at the artifact root lists the partition names and their provenance kind.
     'source' paths are relative to a workdir: unpack the same partition images from your firmware
     into those paths.
  2) python3 scripts/build_storage_image.py <that workdir>
     This writes <workdir>/storage/storage.img and storage_provenance.json (a copy is at the artifact root).
  A different firmware build has different partition contents, so the hashes will not match.
README
  cp "$P/../build/build_storage_image.py" "$DEST/scripts/" 2>/dev/null || true
else
  cp "$WS"/bootloader/*.bin "$DEST/firmware/" 2>/dev/null \
    || cp "$WS"/unpacked/sboot.bin "$DEST/firmware/" 2>/dev/null \
    || { [ -n "$CONTAINER_SRC" ] && cp "$CONTAINER_SRC" "$DEST/firmware/" 2>/dev/null; } \
    || echo "  warning: bootloader container not found"
  [ -n "$CONTAINER_SRC" ] && [ ! -f "$DEST/firmware/$CONTAINER_NAME" ] && { cp "$CONTAINER_SRC" "$DEST/firmware/" 2>/dev/null || true; }
  if [ -n "$STORAGE_SRC" ]; then cp "$STORAGE_SRC" "$DEST/firmware/storage.img"
  else echo "  warning: no storage image (storage.img)"; fi
fi
cp "$WS"/boot_stages.json "$WS"/storage_layout.json "$DEST/" 2>/dev/null || true
cp "$WS"/storage/storage_provenance.json "$WS"/memory_log_plan.json "$DEST/" 2>/dev/null || true
cp "$WS"/stage_milestones.json "$WS"/status_tokens.txt "$WS"/kernel_patch_sites.json "$DEST/" 2>/dev/null || true
cp "$WS"/emulator/emulator.c "$WS"/emulator/*hci*.c "$WS"/emulator/*hci*.h "$DEST/emulator/" 2>/dev/null || true
cp "$WS"/emulator/*.md "$DEST/emulator/" 2>/dev/null || true
cp "$P/../run/uart_harness.py" "$DEST/scripts/" 2>/dev/null || true
cp "$P/../build/patch_qemu.py" "$DEST/scripts/" 2>/dev/null || true
cp "$WS/input_plan.json" "$WS/milestone_tokens.txt" "$DEST/scripts/" 2>/dev/null || true
MEMORY_LOG_IN_ARTIFACT=0
if [ -s "$WS/memory_log_plan.json" ]; then
  MEMORY_LOG_IN_ARTIFACT=1
  cp "$WS/memory_log_plan.json" "$DEST/scripts/" 2>/dev/null || true
  cp "$P/../run/memory_log_observer.py" "$DEST/scripts/" 2>/dev/null || true
  cp "$WS/kernel_task_regex.txt" "$DEST/scripts/" 2>/dev/null || true
fi
PROMPT_TOKEN=""
[ -s "$WS/milestone_tokens.txt" ] && PROMPT_TOKEN=$(awk -F'\t' -v s="$SURFACE" 'NF>1 && $1==s {print $2; exit}' "$WS/milestone_tokens.txt")
KENTRY_TOKEN=""
[ -s "$WS/milestone_tokens.txt" ] && KENTRY_TOKEN=$(awk -F'\t' '{ gsub(/\r/, "") } NF>1 && $1=="kernel_handoff" && ($3=="" || $3=="uart") {print $2; exit}' "$WS/milestone_tokens.txt")
CHECK_SUMS=0; [ "$BUNDLE_FIRMWARE" = "0" ] && CHECK_SUMS=1
ARTIFACT_TIMEOUT_S="${RUN_TIMEOUT_S:-}"
if [ -z "$ARTIFACT_TIMEOUT_S" ] && [ -s "$WS/input_summary.json" ]; then
  ARTIFACT_TIMEOUT_S=$(python3 -c 'import json,sys
try: print(int(json.load(open(sys.argv[1])).get("timeout_s") or 0))
except Exception: print(0)' "$WS/input_summary.json" 2>/dev/null) || ARTIFACT_TIMEOUT_S=""
fi
case "$ARTIFACT_TIMEOUT_S" in ''|*[!0-9]*|0) ARTIFACT_TIMEOUT_S=200 ;; esac
ACCEL_ARGS=""; CPU_ARGS=""
if grep -qs 'handoff_tick' "$WS"/emulator/*.c 2>/dev/null; then
  ACCEL_ARGS="-accel tcg,thread=single"
elif [ -n "$CPU" ]; then
  CPU_ARGS="-cpu $CPU"
fi
if [ "$SURFACE" = "shell" ]; then
  RUN_TITLE="reach the bootloader surface + '$INPUT_CMD'"; RUN_CMD_ARGS="--cmd '$INPUT_CMD'"
else
  RUN_TITLE="no surface ($SURFACE) - to the end without input"; RUN_CMD_ARGS=""
fi
# shellcheck disable=SC2016
cat > "$DEST/run.sh" <<RUN
#!/usr/bin/env bash
# Run the recorded emulator without building (WSL2/Linux x86_64): bash run.sh
set +e; DIR="\$(cd "\$(dirname "\$0")" && pwd)"
RUN_TIMEOUT_S="\${RUN_TIMEOUT_S:-$ARTIFACT_TIMEOUT_S}"
QEMU="\$DIR/bin/qemu-system-aarch64"; SB="\$DIR/firmware/$CONTAINER_NAME"; STORAGE_IMAGE="\$DIR/firmware/storage.img"
[ -x "\$QEMU" ] || { echo "★ no bin/qemu - build it with bash scripts/build.sh"; exit 1; }
[ -f "\$SB" ]   || { echo "★ firmware/$CONTAINER_NAME is missing (see firmware/README.txt)"; exit 1; }
"\$QEMU" --version >/dev/null 2>&1 || { echo "★ shared libraries missing - run bash setup.sh first"; exit 1; }
if [ "$CHECK_SUMS" = "1" ] && [ -z "\${SKIP_SUM_CHECK:-}" ]; then
  [ -f "\$STORAGE_IMAGE" ] || { echo "★ firmware/storage.img is missing (see firmware/README.txt)"; exit 1; }
  if command -v sha256sum >/dev/null 2>&1; then SUMCMD="sha256sum -c"; else SUMCMD="shasum -a 256 -c"; fi
  (cd "\$DIR/firmware" && \$SUMCMD SHA256SUMS >/dev/null 2>&1) || {
    echo "★ the files in firmware/ differ from the inputs this artifact recorded (SHA256SUMS) - not the same reproduction"
    echo "  if intended: SKIP_SUM_CHECK=1 bash run.sh (the result cannot be called the same as the artifact's record)"; exit 1; }
fi
# snapshot=on: the bootloader writes to partitions, so each run starts from the recorded storage.
STORAGE_ARGS=()
if [ -s "\$STORAGE_IMAGE" ]; then STORAGE_ARGS=(-drive "file=\$STORAGE_IMAGE,if=none,format=raw,id=storage,snapshot=on")
else echo "warning: firmware/storage.img is missing - milestones that read the storage cannot be reached"; fi
echo "== $MACHINE — $RUN_TITLE =="
mkdir -p "\$DIR/out"
MON_ARGS=(-monitor none); OBS_PID=""
if [ "$MEMORY_LOG_IN_ARTIFACT" = "1" ] && [ -f "\$DIR/scripts/memory_log_observer.py" ]; then
  if BOOTWEAVER_REGION="\$(python3 "\$DIR/scripts/memory_log_observer.py" region "\$DIR/scripts/memory_log_plan.json" 2>/dev/null)" \\
     && [ -n "\$BOOTWEAVER_REGION" ]; then
    export BOOTWEAVER_MEMORY_LOG_REGION="\$BOOTWEAVER_REGION"
  else
    unset BOOTWEAVER_MEMORY_LOG_REGION
    echo "warning: could not read the region from memory_log_plan.json, running without the emulator's write protection (unlike the iteration)"
  fi
  if [ -z "\${KERNEL_TASK_REGEX:-}" ] && [ -s "\$DIR/scripts/kernel_task_regex.txt" ]; then
    if TASK_RX="\$(python3 "\$DIR/scripts/memory_log_observer.py" task-regex --file "\$DIR/scripts/kernel_task_regex.txt" 2>/dev/null)"; then
      export KERNEL_TASK_REGEX="\$TASK_RX"
    else
      echo "warning: kernel_task_regex.txt holds no valid regex, judging by the default shape"
    fi
  fi
  MON_SOCK="\$(mktemp -u "\${TMPDIR:-/tmp}/bootweaver_mon.XXXXXX")"
  MON_ARGS=(-monitor "unix:\$MON_SOCK,server,nowait")
  python3 "\$DIR/scripts/memory_log_observer.py" watch --plan "\$DIR/scripts/memory_log_plan.json" \\
      --socket "\$MON_SOCK" --snap-dir "\$DIR/out/memory_log" --out "\$DIR/out/kernel.log" \\
      --stats "\$DIR/out/memory_log.json" --console "\$DIR/out/console.txt" --deadline "\$RUN_TIMEOUT_S" \\
      ${KENTRY_TOKEN:+--start-token '$KENTRY_TOKEN'} &
  OBS_PID=\$!
else
  unset BOOTWEAVER_MEMORY_LOG_REGION
fi
python3 "\$DIR/scripts/uart_harness.py" \\
  --console "\$DIR/out/console.txt" --input-log "\$DIR/out/input.txt" \\
  --summary "\$DIR/out/input_summary.json" \\
  --plan "\$DIR/scripts/input_plan.json" \\
  --timeout "\$RUN_TIMEOUT_S" $RUN_CMD_ARGS --surface $SURFACE \\
  ${PROMPT_TOKEN:+--prompt-token '$PROMPT_TOKEN'} \\
  -- "\$QEMU" -M $MACHINE $CPU_ARGS -m $MEM -kernel "\$SB" \\
     -display none -serial stdio $ACCEL_ARGS "\${MON_ARGS[@]}" \${STORAGE_ARGS[@]+"\${STORAGE_ARGS[@]}"}
[ -n "\$OBS_PID" ] && { kill -TERM "\$OBS_PID" 2>/dev/null; wait "\$OBS_PID" 2>/dev/null; }
echo
echo "-- console --"; tail -40 "\$DIR/out/console.txt"
[ -s "\$DIR/out/kernel.log" ] && { echo "-- kernel log (memory dump) --"; tail -40 "\$DIR/out/kernel.log"; }
echo "-- input path --"; cat "\$DIR/out/input_summary.json"
RUN

cat > "$DEST/setup.sh" <<'SETUP'
#!/usr/bin/env bash
# Install the shared libraries the bundled QEMU needs (once; no build).
sudo apt-get update -qq || true
sudo apt-get install -y libglib2.0-0 libpixman-1-0 libslirp0 2>/dev/null || true
echo "setup: OK (missing libraries: ldd bin/qemu-system-aarch64 | grep 'not found')"
SETUP

case "$FAMILY" in
  mediatek) PATCH_FAMILY=mediatek ;;
  *)        PATCH_FAMILY=exynos ;;
esac
cat > "$DEST/scripts/build.sh" <<'BUILD'
#!/usr/bin/env bash
# Rebuild QEMU 10.2.2 with the artifact emulator when there is no prebuilt bin/.
set -e; DIR="$(cd "$(dirname "$0")/.." && pwd)"; Q="$HOME/qemu-build/qemu-10.2.2"
[ -d "$Q" ] || { echo "QEMU 10.2.2 source required at ~/qemu-build/qemu-10.2.2"; exit 1; }
cp "$DIR"/emulator/*.c "$DIR"/emulator/*.h "$Q/hw/arm/" 2>/dev/null || cp "$DIR"/emulator/*.c "$Q/hw/arm/"
grep -q "$(ls "$DIR"/emulator/*.c | head -1 | xargs basename)" "$Q/hw/arm/meson.build" || \
  printf "arm_ss.add(files(%s))\n" "$(cd "$DIR/emulator" && ls *.c | sed "s/.*/'&'/" | paste -sd, -)" >> "$Q/hw/arm/meson.build"
if [ -f "$DIR"/scripts/patch_qemu.py ]; then
  QEMU_SRC="$Q" python3 "$DIR"/scripts/patch_qemu.py --family __PATCH_FAMILY__
fi
cd "$Q/build" && ninja qemu-system-aarch64
cp "$Q/build/qemu-system-aarch64" "$DIR/bin/"; echo "build: bin/qemu-system-aarch64 updated"
BUILD
sed "s/__PATCH_FAMILY__/$PATCH_FAMILY/" "$DEST/scripts/build.sh" > "$DEST/scripts/build.sh.tmp" \
  && mv "$DEST/scripts/build.sh.tmp" "$DEST/scripts/build.sh"

cat > "$DEST/.gitignore" <<'GI'
# Large and copyrighted artifact files: never commit them.
bin/
firmware/
*.log
*.img
GI

chmod +x "$DEST/run.sh" "$DEST/setup.sh" "$DEST/scripts/build.sh" 2>/dev/null || true
echo "[bootweaver] export: artifact written to $DEST"
