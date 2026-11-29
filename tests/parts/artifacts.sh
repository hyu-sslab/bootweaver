#!/usr/bin/env bash
# Reproduction artifact (export_artifact.sh) run against fake QEMU processes, and ANALYSIS.md rotation (rotate_analysis.py),
# which must not lose the facts the provenance checks read (the hash_engine row, the address-window table).
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

AR="$ROOT/artifacts_part"; rm -rf "$AR"; mkdir -p "$AR"
EXPORT="$S/records/export_artifact.sh"
alarm() { perl -e 'alarm 60; exec @ARGV' "$@"; }   # run.sh scripts get a hard time limit

hdr "export artifact: bundled firmware, firmware-free artifact"

WS="$AR/ws"; mkdir -p "$WS"/{bootloader,emulator,logs,storage,unpacked}
printf 'CONTAINER-BYTES' > "$WS/bootloader/preloader.img"
printf 'STORAGE-BYTES'    > "$WS/storage/storage.img"
printf '{"partitions":[]}' > "$WS/storage_layout.json"
printf '{"partitions":{}}' > "$WS/storage/storage_provenance.json"
printf '### bypass #1\n- Target: a\n' > "$WS/emulator/bypass_records.md"
printf 'int x;\n' > "$WS/emulator/emulator.c"
printf 'kernel_handoff\tjump to K64\n' > "$WS/milestone_tokens.txt"
printf '{}' > "$WS/boot_stages.json"
printf '{"channel":"memory_log","region_base":"0x50100000","region_size":16384,"console_size":4096,"source":"cmdline","evidence":"synthetic"}' > "$WS/memory_log_plan.json"
printf '1.0 [   0.000000] Linux version synthetic\n' > "$WS/logs/kernel_1.log"
printf 'host line\n' > "$WS/logs/host_1.txt"
cat > "$AR/fakeq" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "fake qemu"; exit 0; fi
echo "FAKEQ ARGS: $*"
EOF2
chmod +x "$AR/fakeq"

K1="$AR/artifact_bundled"
WS="$WS" DEST="$K1" QEMU="$AR/fakeq" MACHINE=mt_synth SURFACE=none FAMILY=mediatek bash "$EXPORT" >"$AR/k1.log" 2>&1
chk "the bundled artifact is built and holds the container, the storage and the observer" \
    "$? $([ -f "$K1/firmware/preloader.img" ] && [ -f "$K1/firmware/storage.img" ] && [ -f "$K1/scripts/memory_log_observer.py" ] && echo yes)" "0 yes"
chk "the artifact scripts parse and the family patch set is filled in" \
    "$(bash -n "$K1/run.sh" && bash -n "$K1/scripts/build.sh" && echo ok) $(grep -c -- '--family mediatek' "$K1/scripts/build.sh") $(grep -c '__PATCH_FAMILY__' "$K1/scripts/build.sh")" "ok 1 0"
chk "evidence and the provenance record are copied" "$([ -f "$K1/evidence/kernel_1.log" ] && [ -f "$K1/evidence/host_1.txt" ] && [ -f "$K1/storage_provenance.json" ] && echo yes)" "yes"
RUN1=$(cd "$K1" && alarm bash run.sh 2>&1)
chk "run.sh passes the storage as a drive and opens a monitor for the observer" \
    "$(printf '%s' "$RUN1" | grep -c 'FAKEQ ARGS:.*-drive file=.*firmware/storage.img,if=none,format=raw,id=storage,snapshot=on')/$(printf '%s' "$RUN1" | grep -c 'FAKEQ ARGS:.*-monitor unix:')" "1/1"

K2="$AR/artifact_nofw"
WS="$WS" DEST="$K2" QEMU="$AR/fakeq" MACHINE=mt_synth BUNDLE_FIRMWARE=0 bash "$EXPORT" >"$AR/k2.log" 2>&1
chk "a firmware-free artifact holds no firmware but a README and two checksums" \
    "$? $([ -f "$K2/firmware/preloader.img" ] && echo present || echo absent) $([ -s "$K2/firmware/README.txt" ] && echo readme) $(wc -l < "$K2/firmware/SHA256SUMS" | tr -d ' ')" "0 absent readme 2"
R_NONE=$(cd "$K2" && alarm bash run.sh 2>&1); RC_NONE=$?
chk "run.sh stops when the firmware is missing" "$RC_NONE $(printf '%s' "$R_NONE" | grep -c 'firmware/preloader.img is missing')" "1 1"
cp "$WS/bootloader/preloader.img" "$WS/storage/storage.img" "$K2/firmware/"
chk "run.sh runs when the user's files match the recorded hashes" "$(cd "$K2" && alarm bash run.sh 2>&1 | grep -c 'FAKEQ ARGS:')" "1"
printf 'X' >> "$K2/firmware/storage.img"
R_BAD=$(cd "$K2" && alarm bash run.sh 2>&1); RC_BAD=$?
chk "a changed file stops run.sh before QEMU starts" "$RC_BAD $(printf '%s' "$R_BAD" | grep -c 'not the same reproduction') $(printf '%s' "$R_BAD" | grep -c 'FAKEQ ARGS:')" "1 1 0"
chk "SKIP_SUM_CHECK=1 runs it anyway" "$(cd "$K2" && SKIP_SUM_CHECK=1 alarm bash run.sh 2>&1 | grep -c 'FAKEQ ARGS:')" "1"

hdr "export artifact: the same QEMU arguments and memory-dump environment as an iteration"

RQ="$AR/recq"
cat > "$RQ" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "fake qemu"; exit 0; fi
printf '%s\n' "$*" >> "$RECQ_OUT"
exit 0
EOF2
chmod +x "$RQ"
qemu_flags() {   # <file of recorded arguments> -> "M=..;m=..;accel=..;cpu=.."
  python3 - "$1" <<'PY'
import sys
tokens = open(sys.argv[1]).read().split()
want = {"-M": "M", "-m": "m", "-accel": "accel", "-cpu": "cpu"}
got = {}
for i, token in enumerate(tokens[:-1]):
    if token in want:
        got[want[token]] = tokens[i + 1]
print(";".join("%s=%s" % (k, got.get(k, "-")) for k in ("M", "m", "accel", "cpu")))
PY
}
artifact_ws() {   # <name> <emulator source line> -> workspace
  local w="$AR/$1"; mkdir -p "$w"/{bootloader,emulator,logs,storage,unpacked}
  printf 'CONTAINER' > "$w/bootloader/preloader.img"; printf 'STORAGE' > "$w/storage/storage.img"
  printf '%s\n' "$2" > "$w/emulator/emulator.c"
  printf '### bypass #1\n- Target: a\n' > "$w/emulator/bypass_records.md"
  echo "$w"
}
for KIND in mixed plain; do
  if [ "$KIND" = "mixed" ]; then SRC='static void handoff_tick(void) {}'; else SRC='int x;'; fi
  KW=$(artifact_ws "rt_$KIND" "$SRC")
  export RECQ_OUT="$AR/iteration_$KIND.txt"; : > "$RECQ_OUT"
  QEMU="$RQ" TIMEOUT=7 TIMEOUT_PROBE=0 bash "$S/run/run_emulator.sh" "$KW" mt_synth "$KW/bootloader/preloader.img" help 1 none >/dev/null 2>&1
  ITER_FLAGS=$(qemu_flags "$RECQ_OUT")
  KK="$AR/artifact_rt_$KIND"
  WS="$KW" DEST="$KK" QEMU="$RQ" MACHINE=mt_synth SURFACE=none CPU=cortex-a76 bash "$EXPORT" >/dev/null 2>&1
  export RECQ_OUT="$AR/artifact_$KIND.txt"; : > "$RECQ_OUT"
  (cd "$KK" && alarm bash run.sh >/dev/null 2>&1)
  ARTIFACT_FLAGS=$(qemu_flags "$RECQ_OUT")
  if [ "$KIND" = "mixed" ]; then
    chk "iteration (mixed emulator): one TCG thread and no -cpu" "$ITER_FLAGS" "M=mt_synth;m=2G;accel=tcg,thread=single;cpu=-"
    chk "artifact (mixed emulator): the same arguments, and an explicit CPU is not passed" "$ARTIFACT_FLAGS" "$ITER_FLAGS"
  else
    chk "iteration (plain emulator): no -accel and no -cpu" "$ITER_FLAGS" "M=mt_synth;m=2G;accel=-;cpu=-"
    chk "artifact (plain emulator): only an explicit CPU is passed as -cpu" "$ARTIFACT_FLAGS" "M=mt_synth;m=2G;accel=-;cpu=cortex-a76"
  fi
done
unset RECQ_OUT

cat > "$AR/envq" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "fake qemu"; exit 0; fi
echo "ENVQ REGION=${BOOTWEAVER_MEMORY_LOG_REGION:-UNSET} TASKRX=${KERNEL_TASK_REGEX:-UNSET}"
EOF2
chmod +x "$AR/envq"
RGX='\[[0-9]+:([A-Za-z0-9_]+)\]'
printf '\n%s\n' "$RGX" > "$WS/kernel_task_regex.txt"
KE="$AR/artifact_env"
WS="$WS" DEST="$KE" QEMU="$AR/envq" MACHINE=mt_synth SURFACE=none FAMILY=mediatek bash "$EXPORT" >"$AR/ke.log" 2>&1
KR1=$(cd "$KE" && BOOTWEAVER_MEMORY_LOG_REGION=stale KERNEL_TASK_REGEX='' alarm bash run.sh 2>&1)
chk "the artifact exports the planned region (not a stale environment value) and the first non-empty line of kernel_task_regex.txt" \
    "$(printf '%s\n' "$KR1" | grep -cF "ENVQ REGION=0x50100000:0x4000 TASKRX=$RGX")" "1"
chk "an explicit KERNEL_TASK_REGEX wins over the file" "$(cd "$KE" && KERNEL_TASK_REGEX='X(y)' alarm bash run.sh 2>&1 | grep -cF 'TASKRX=X(y)')" "1"
printf '%s\n' '([' > "$KE/scripts/kernel_task_regex.txt"
KR3=$(cd "$KE" && KERNEL_TASK_REGEX='' alarm bash run.sh 2>&1)
chk "an invalid expression is not exported, is reported, and does not stop the region" \
    "$(printf '%s\n' "$KR3" | grep -cF 'TASKRX=UNSET')/$(printf '%s\n' "$KR3" | grep -c 'warning: kernel_task_regex.txt')/$(printf '%s\n' "$KR3" | grep -cF 'REGION=0x50100000:0x4000 ')" "1/1/1"
NW=$(artifact_ws env_noplan 'int x;'); NK="$AR/artifact_env_noplan"
WS="$NW" DEST="$NK" QEMU="$AR/envq" MACHINE=mt_synth SURFACE=none bash "$EXPORT" >/dev/null 2>&1
chk "an artifact without a plan sets no region and clears a stale one" "$(cd "$NK" && BOOTWEAVER_MEMORY_LOG_REGION=stale alarm bash run.sh 2>&1 | grep -cF 'ENVQ REGION=UNSET ')" "1"

hdr "ANALYSIS.md rotation keeps the facts the provenance checks read"

cat > "$AR/rot.py" <<'PY'
"""rot.py <scripts_dir> <outdir>: rotate_analysis.py on synthetic ANALYSIS.md records; prints key=value lines."""
import json
import os
import subprocess
import sys

S, OUT = sys.argv[1], sys.argv[2]
sys.path[:0] = [os.path.join(S, "analysis"), os.path.join(S, "verify")]
import count_new_findings as findings   # noqa: E402
import check_provenance as provenance   # noqa: E402

HEAD = ("# Static analysis\n\n## Boot Hangs\n\n"
        "| Signature | Observation | Mechanism (evidence) | Owner fixer | Change to try |\n|---|---|---|---|---|\n"
        "| `main_row` | observation | evidence | `boot-flow-fixer` | change |\n")
HASH_ROW = "| hash_engine | hardware | digest function 0x1234, SMC id 0x82000001 |\n"
HASH_SOFT = "| hash_engine | software | the compression rounds are inside function 0x4010 |\n"
WINDOWS = ("#### address windows\n\n"
           "| base | size | name | source | model | phase | kind | evidence | bypass | security_effect |\n"
           "|---|---|---|---|---|---|---|---|---|---|\n"
           "| 0x10000000 | 0x1000 | win_a | derived | stub | boot | read | 0x1234 | 3 | false |\n"
           "| 0x10001000 | 0x1000 | win_b | derived | stub | boot | read | 0x1238 | 4 | |\n")


def sub(n, body=""):
    prose = "".join("evidence sentence %d %d\n" % (n, i) for i in range(60))
    return "\n### Iteration %d re-analysis\n\n%s%s" % (n, prose, body)


def stop_row(name, fixer):
    return "| `%s` | observation | evidence | `%s` | change |\n" % (name, fixer)


def workdir(name, text):
    wd = os.path.join(OUT, name)
    os.makedirs(wd, exist_ok=True)
    with open(os.path.join(wd, "ANALYSIS.md"), "w", encoding="utf-8") as fh:
        fh.write(text)
    return wd


def probe(wd):
    path = os.path.join(wd, "ANALYSIS.md")
    with open(path, encoding="utf-8") as fh:
        text = fh.read()
    state = provenance.hash_engine_state(wd)
    tables = provenance.address_window_tables(text)
    return {"hash": [state["status"], state["value"], state["evidence"], state["conflict"], state["rows"]],
            "tables": len(tables), "windows": sum(len(t["rows"]) for t in tables),
            "stop": [r["signature"] for r in findings.parse_table(path)]}


def rotate(wd):
    proc = subprocess.run([sys.executable, os.path.join(S, "analysis", "rotate_analysis.py"), wd,
                           "--keep", "1", "--max-bytes", "2000"],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    try:
        return json.loads(proc.stdout)
    except ValueError:
        return {"rotated": False, "error": proc.stderr.strip()[-200:]}


def out(key, value):
    print("%s=%s" % (key, value))


wd = workdir("a", HEAD + sub(1, stop_row("old_row", "machine-file-fixer")) + sub(2, HASH_ROW) + "\n" + WINDOWS + sub(3) + sub(4))
before = probe(wd)
result = rotate(wd)
after = probe(wd)
out("a_rotated", result.get("rotated"))
out("a_hash_before", before["hash"][0])
out("a_hash_same", before["hash"] == after["hash"])
out("a_tables_same", (before["tables"], before["windows"]) == (after["tables"], after["windows"]))
out("a_stop_same", before["stop"] == after["stop"] and "old_row" in after["stop"])
with open(os.path.join(wd, "notes", "static_archive.md"), encoding="utf-8") as fh:
    out("a_archive_has_prose", "evidence sentence 2 0" in fh.read())
with open(os.path.join(wd, "ANALYSIS.md"), "a", encoding="utf-8") as fh:
    fh.write(sub(5, stop_row("old_row2", "boot-flow-fixer")) + sub(6))
before2 = probe(wd)
rotate(wd)
after2 = probe(wd)
out("a2_hash_same", before2["hash"] == after2["hash"])
out("a2_rows", "%d/%d/%d" % (after2["hash"][4], after2["tables"], after2["windows"]))

wd = workdir("b", HEAD + sub(1, HASH_ROW) + sub(2) + sub(3, HASH_SOFT))
before = probe(wd)
rotate(wd)
after = probe(wd)
out("b_newest_wins", after["hash"][1] == "software" and before["hash"] == after["hash"] and after["hash"][3])

wd = workdir("d", HEAD + sub(1, "```\n" + HASH_ROW + "```\n") + sub(2) + sub(3))
rotate(wd)
out("d_after", probe(wd)["hash"][0])
PY
ROT=$(python3 "$AR/rot.py" "$S" "$AR/rot" 2>&1)
rot() { printf '%s\n' "$ROT" | sed -n "s/^$1=//p"; }
chk "rotation really happens and the hash_engine row in an old subsection is still read as hardware" "$(rot a_rotated)/$(rot a_hash_before)" "True/hardware"
chk "the hash_engine state and the address-window tables are the same before and after" "$(rot a_hash_same)/$(rot a_tables_same)" "True/True"
chk "boot-hang rows are promoted to the main table and the evidence prose goes to the archive" "$(rot a_stop_same)/$(rot a_archive_has_prose)" "True/True"
chk "a second rotation does not carry facts twice (one row, one table with two windows)" "$(rot a2_hash_same)/$(rot a2_rows)" "True/1/1/2"
chk "the newest of two hash_engine rows wins and the conflict is kept" "$(rot b_newest_wins)" "True"
chk "a row quoted inside a code fence never becomes a fact" "$(rot d_after)" "absent"

parts_finish
