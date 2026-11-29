#!/usr/bin/env bash
# One iteration end to end (run_iteration.sh, run_emulator.sh) against fake QEMU processes: milestones,
# self-injection detection, fault execution states, UART input harness, storage observation, run-failure verdicts.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

iter() {   # iter <workdir> <machine> <n> <goal> <goals> <container> [input] [surface] -> execution record JSON on stdout
  QEMU="${QEMU:-$BIN/fake-qemu}" bash "$S/run/run_iteration.sh" "$@" 2>/dev/null
}

hdr "iteration: milestones and self-injection"

WD=$(new_ws shell_reached)
printf 'static void w(void){ qemu_chr_fe_write_all(s->chr,b,1); }\n' > "$WD/emulator/emulator.c"
printf 'S-BOOT # help\nFollowing commands are supported\n' > "$ROOT/con1.txt"
printf 'no exceptions here\n0x9021f3dc: stp x29,x30\n' > "$ROOT/trc1.txt"
make_qemu "$ROOT/con1.txt" "$ROOT/trc1.txt"
printf 'S-BOOT # \x00Following commands are supported\x00help\x00' > "$WD/bl3.bin"
printf '| shell_func | 0x9021f3dc | prompt xref |\n' > "$WD/ANALYSIS.md"
printf 'shell\tS-BOOT # \n' > "$WD/milestone_tokens.txt"
iter "$WD" bootweaver-test 1 shell "shell" "$WD/bl3.bin" help > "$ROOT/obs1.json"
chk "observed milestone is shell"           "$(jget "$ROOT/obs1.json" milestone)" "shell"
chk "console is not flagged as injected"    "$(jget "$ROOT/obs1.json" injected)"  "False"
chk "run is not a stop and run_ok is true"  "$(jget "$ROOT/obs1.json" stop run_ok)" "False True"

WD1B=$(new_ws shell_no_tokens)
cp "$WD/emulator/emulator.c" "$WD1B/emulator/"; cp "$WD/bl3.bin" "$WD/ANALYSIS.md" "$WD1B/"
iter "$WD1B" bootweaver-test 1 shell "shell" "$WD1B/bl3.bin" help > /dev/null
chk "without a derived token file the shell milestone is not credited" \
    "$(jget "$WD1B/execution_state.json" milestone surface_not_credited)" "none no derived token file"

WD2=$(new_ws injected)
printf 'static const char*p="S-BOOT # ";\nqemu_chr_fe_write_all(c,b,1);\n' > "$WD2/emulator/emulator.c"
cp "$WD/bl3.bin" "$WD2/bl3.bin"; cp "$WD/milestone_tokens.txt" "$WD2/"
iter "$WD2" bootweaver-test 1 shell "shell" "$WD2/bl3.bin" help > "$ROOT/obs2.json"
chk "an emulator that holds the prompt string is not credited and is flagged" \
    "$(jget "$ROOT/obs2.json" milestone injected)" "none True"

WD3=$(new_ws abort)
printf 'int x;\n' > "$WD3/emulator/emulator.c"; : > "$ROOT/con3.txt"
printf 'Taking exception 4 [Data Abort]\nFAR 0x12860010\nELR 0xf48343a4\nTaking exception 4 [Data Abort]\n' > "$ROOT/trc3.txt"
make_qemu "$ROOT/con3.txt" "$ROOT/trc3.txt"
cp "$WD/bl3.bin" "$WD3/bl3.bin"
iter "$WD3" bootweaver-test 1 shell "shell" "$WD3/bl3.bin" help > "$ROOT/obs3.json"
chk "FAR stays a hex string and exceptions are counted" "$(jget "$ROOT/obs3.json" far exceptions)" "0x12860010 2"

hdr "iteration: kernel milestone list"

kernel_tokens() {
  printf 'userspace\tRun /init\nlink_up\tufshcd\npower_mode\tPower mode change\nscsi_attach\tAttached SCSI disk\nrootfs\terofs\npartitions_up\tsda: sda\n' \
    > "$1/milestone_tokens.txt"
}
kernel_ws() {   # kernel_ws <name> <emulator_kernel.c content>
  local w; w=$(new_ws "$1"); kernel_tokens "$w"
  printf 'Run /init\x00ufshcd\x00Power mode change\x00Attached SCSI disk\x00erofs\x00' > "$w/fw.bin"
  printf '%s\n' "$2" > "$w/emulator/emulator_kernel.c"; touch "$w/storage/Image.patched"
  echo "$w"
}
WD4=$(kernel_ws kernel_milestones 'int y;')
printf 'Run /init\nscsi host0: ufshcd\nPower mode change(0): M(1)G(3)\n[sda] Attached SCSI disk\n' > "$ROOT/con4.txt"
printf 'kernel trace\n' > "$ROOT/trc4.txt"; make_qemu "$ROOT/con4.txt" "$ROOT/trc4.txt"
iter "$WD4" test-kernel 1 link_up "userspace,link_up,power_mode,scsi_attach,partitions_up" "$WD4/fw.bin" > "$ROOT/obs4.json"
chk "highest observed milestone wins" "$(jget "$ROOT/obs4.json" milestone)" "scsi_attach"

WD4B=$(kernel_ws kernel_injected 'qemu_log("Run /init");')
iter "$WD4B" test-kernel 1 link_up "userspace,link_up,power_mode,scsi_attach" "$WD4B/fw.bin" > "$ROOT/obs4b.json"
chk "one injected milestone voids the higher milestones too" "$(jget "$ROOT/obs4b.json" milestone injected)" "none True"

WD4C=$(kernel_ws kernel_off_milestones 'int q;')
printf 'Run /init\nerofs: (device dm-0): mounted\n' > "$ROOT/con4c.txt"; make_qemu "$ROOT/con4c.txt" "$ROOT/trc4.txt"
iter "$WD4C" test-kernel 1 userspace "userspace,link_up,power_mode" "$WD4C/fw.bin" > "$ROOT/obs4c.json"
chk "a milestone outside the milestone list does not hide the milestone inside it" \
    "$(jget "$ROOT/obs4c.json" milestone)/$(jeval "$ROOT/obs4c.json" '",".join(d["milestones_reached"])')" "userspace/userspace,rootfs"

GW=$(new_ws grades); printf 'int g;\n' > "$GW/emulator/emulator.c"
printf 'S-BOOT # help\nFollowing commands\nreset: OK\nautoboot aborted..\n' > "$ROOT/cong.txt"
make_qemu "$ROOT/cong.txt" "$ROOT/trc3.txt"
printf 'shell\tFollowing commands\ncommands\treset: OK\nautoboot\tautoboot aborted\n' > "$GW/milestone_tokens.txt"
printf 'x' > "$GW/bl.bin"
iter "$GW" bl-test 1 shell "shell,commands,autoboot" "$GW/bl.bin" help shell > "$ROOT/obsg.json"
chk "every credited milestone is listed and the top one is reported" \
    "$(jeval "$ROOT/obsg.json" '",".join(d["milestones_reached"])')/$(jget "$ROOT/obsg.json" milestone)" "shell,commands,autoboot/autoboot"

FB=$(new_ws fastboot); printf 'int q;\n' > "$FB/emulator/emulator.c"
printf 'fastboot_init()\nfastboot: processing commands\n' > "$ROOT/confb.txt"; make_qemu "$ROOT/confb.txt" "$ROOT/trc3.txt"
printf 'x' > "$FB/lk.bin"
iter "$FB" mtk-bootloader 1 fastboot "fastboot" "$FB/lk.bin" help fastboot > "$ROOT/obsfb.json"
chk "a fastboot surface milestone is recognised" "$(jget "$ROOT/obsfb.json" milestone)" "fastboot"

hdr "iteration: execution state, run failures, QEMU arguments"

OW=$(new_ws origin); printf 'int o;\n' > "$OW/emulator/emulator.c"; : > "$ROOT/cono.txt"
{
  printf 'Taking exception 4 [Data Abort] on CPU 0\n...from EL1 to EL1\n...with ESR 0x25/0x96000046\n'
  printf '...with FAR 0xf4865914\n...with ELR 0xf4801204\n'
  for f in f4444810 f44447f0 f4444770; do
    printf 'Taking exception 4 [Data Abort] on CPU 0\n...with FAR 0x%s\n...with ELR 0xf4801204\n' "$f"
  done
} > "$ROOT/trco.txt"
make_qemu "$ROOT/cono.txt" "$ROOT/trco.txt"; printf 'x' > "$OW/bl.bin"
iter "$OW" bootweaver-test 1 shell "shell" "$OW/bl.bin" help > "$ROOT/obso.json"
chk "the execution state uses the first exception, not the last FAR of a fault storm" \
    "$(jget "$ROOT/obso.json" origin_far origin_esr far)" "0xf4865914 0x25/0x96000046 0xf4444770"
chk "the summary opens with the first exception" "$(grep -c 'first exception' "$OW/logs/run_1.summary.txt")" "1"

NW=$(new_ws qemu_dead); printf 'int n;\n' > "$NW/emulator/emulator.c"; printf 'x' > "$NW/bl.bin"
printf '#!/usr/bin/env bash\necho "qemu: could not open kernel file" >&2\nexit 1\n' > "$BIN/fake-qemu-dead"; chmod +x "$BIN/fake-qemu-dead"
QEMU="$BIN/fake-qemu-dead" iter "$NW" m 1 shell "shell" "$NW/bl.bin" help > "$ROOT/obsn.json"
chk "a QEMU that never ran is reported as run_ok=false with a reason" \
    "$(jget "$ROOT/obsn.json" run_ok)/$(jeval "$ROOT/obsn.json" '"exit code" in d["run_error"]')" "False/True"
QEMU=/nonexistent/qemu iter "$NW" m 1 shell "shell" "$NW/bl.bin" help > "$ROOT/obsf.json"
chk "a missing QEMU binary is reported honestly" "$(jget "$ROOT/obsf.json" run_ok)" "False"

FV="$ROOT/verdict"; mkdir -p "$FV"
printf 'qemu: block/io.c:2006: Assertion `child->perm & BLK_PERM_WRITE` failed.\n' > "$FV/err.txt"
printf 'trace\n' > "$FV/log.txt"; : > "$FV/empty.log"
verdict() {   # verdict <rc> <console_bytes> [trace file] -> "<run_failed> <emulator_fault>"
  ( . "$S/run/execution_state.sh"
    state_run_verdict "$1" "${3:-$FV/log.txt}" "$2" "$FV/err.txt"
    echo "$STATE_RUN_FAILED ${STATE_RUN_FAULT:-0}" )
}
chk "a clean exit is neither a failure nor a fault"        "$(verdict 0 1000)"   "0 0"
chk "a timeout (124) is not a failure"                      "$(verdict 124 1000)" "0 0"
chk "an assert after console output is an emulator fault"     "$(verdict 250 596865)" "0 1"
chk "no console and no trace means QEMU never ran"          "$(verdict 250 0 "$FV/empty.log")" "1 0"
chk "a trace alone proves QEMU ran"                         "$(verdict 250 0)" "0 1"

ZW=$(new_ws zero_initrd); : > "$ZW/storage/initramfs.cpio.gz"; touch "$ZW/storage/Image.patched"
printf 'int z;\n' > "$ZW/emulator/emulator_kernel.c"
cat > "$BIN/fake-qemu-args" <<EOF
#!/usr/bin/env bash
echo "\$@" > "$ROOT/qemu_args_seen.txt"
exit 0
EOF
chmod +x "$BIN/fake-qemu-args"
QEMU="$BIN/fake-qemu-args" bash "$S/run/run_emulator.sh" "$ZW" test-kernel 1 >/dev/null 2>&1
chk "a zero-byte initramfs is not passed to QEMU" "$(grep -c -- '-initrd' "$ROOT/qemu_args_seen.txt")" "0"

DW=$(new_ws disk_guard); printf 'x' > "$DW/bl.bin"; make_qemu "$ROOT/con1.txt" "$ROOT/trc1.txt"
MIN_FREE_MB=999999999 QEMU="$BIN/fake-qemu" bash "$S/run/run_emulator.sh" "$DW" m "$DW/bl.bin" help 1 shell >/dev/null 2>&1
chk "too little free disk refuses to start (exit 3)" "$?" "3"

hdr "iteration: external input harness"

# A fake QEMU that needs `count` carriage returns on its console before it prints the prompt.
cat > "$BIN/fake-qemu-gate" <<'PYEOF'
#!/usr/bin/env python3
import os, sys
need = int(os.environ.get("GATE_CR", "3"))
sys.stdout.write("booting...\n"); sys.stdout.flush()
count = 0
while True:
    b = sys.stdin.buffer.read(1)
    if not b:
        sys.exit(0)
    if b == b"\r":
        count += 1
        if count >= need:
            break
    else:
        count = 0
sys.stdout.write("S-BOOT # \n"); sys.stdout.flush()
line = b""
while True:
    b = sys.stdin.buffer.read(1)
    if not b:
        sys.exit(0)
    if b != b"\r":
        line += b
        continue
    if not line:
        sys.stdout.write("S-BOOT # \n"); sys.stdout.flush()
        continue
    sys.stdout.write("Following commands are supported\n" if line == b"help" else "?\n")
    sys.stdout.flush()
    break
PYEOF
chmod +x "$BIN/fake-qemu-gate"

harness_ws() {   # harness_ws <name> <input_plan json or empty>
  local w; w=$(new_ws "$1"); printf 'int h;\n' > "$w/emulator/emulator.c"
  printf 'shell\tS-BOOT # \ncommands\tFollowing commands are supported\n' > "$w/milestone_tokens.txt"
  printf 'x' > "$w/bl.bin"
  [ -z "$2" ] || printf '%s\n' "$2" > "$w/input_plan.json"
  echo "$w"
}
HW=$(harness_ws harness '{"autoboot_interrupt":{"bytes":"\r","count":3,"contiguous":true,"empty_poll_budget":0,"evidence":"synthetic"}}')
TIMEOUT=6 QEMU="$BIN/fake-qemu-gate" iter "$HW" t 1 shell "shell,commands" "$HW/bl.bin" help shell > "$ROOT/obsh.json"
chk "the derived interrupt burst passes the autoboot gate and the command is answered" \
    "$(jget "$ROOT/obsh.json" milestone injected)" "commands False"
chk "the input that was sent is logged" "$(grep -c 'autoboot interrupt attempt' "$HW/logs/input_1.txt")" "1"

HW2=$(harness_ws harness_five '{"autoboot_interrupt":{"bytes":"\r","count":5,"contiguous":true,"empty_poll_budget":0,"evidence":"gate @0x1234"}}')
GATE_CR=5 TIMEOUT=6 QEMU="$BIN/fake-qemu-gate" iter "$HW2" t 1 shell "shell" "$HW2/bl.bin" help shell > /dev/null
chk "the burst length comes from the derived plan" \
    "$(jget "$HW2/execution_record.json" milestone)/$(jget "$HW2/input_summary.json" count contiguous empty_poll_budget source)" "shell/5 True 0 derived"
chk "the command is sent only after the prompt was seen" \
    "$(jget "$HW2/input_summary.json" prompt_seen command_sent command_blind)" "True True False"
chk "the execution record carries the input-path facts" \
    "$(jget "$HW2/execution_record.json" prompt_seen input_offered input_starved)" "True True False"

HW3=$(harness_ws harness_no_plan '')
TIMEOUT=4 QEMU="$BIN/fake-qemu-gate" iter "$HW3" t 1 shell "shell" "$HW3/bl.bin" help shell > /dev/null
chk "without an input plan nothing is sent and the source is absent" \
    "$(jget "$HW3/input_summary.json" source bytes_sent input_offered)/$(jget "$HW3/execution_record.json" milestone)" "absent 0 False/none"

hdr "iteration: partition table observation"

cat > "$BIN/fake-qemu-pit" <<'PYEOF'
#!/usr/bin/env python3
import os, sys, time
def say(t):
    sys.stdout.write(t); sys.stdout.flush()
say("UFS link established\n")
if os.environ.get("PIT_OK") == "1":
    say("pit_check_integrity: pit is valid\n")
else:
    say("pit_check_integrity: invalid pit.(0x0)\nupdate_guid_partition_table: There is no pit binary.\n")
say("autoboot aborted..\nS-BOOT # ")
time.sleep(1.2)
PYEOF
chmod +x "$BIN/fake-qemu-pit"
PW=$(new_ws pit); printf 'int p;\n' > "$PW/emulator/emulator.c"; printf 'x' > "$PW/bl.bin"
printf 'shell\tS-BOOT # \n' > "$PW/milestone_tokens.txt"
printf 'missing\tThere is no pit binary\nmissing\tpit_check_integrity: invalid pit.\nok\tpit_check_integrity: pit is valid\n' > "$PW/storage_tokens.txt"
TIMEOUT=3 QEMU="$BIN/fake-qemu-pit" iter "$PW" t 1 shell "shell" "$PW/bl.bin" help shell > /dev/null
chk "a missing partition table is observed, with its evidence token, and the surface is unaffected" \
    "$(jget "$PW/execution_record.json" storage_partition_table milestone)/$(jeval "$PW/execution_record.json" 'bool(d["storage_token"])')" "missing shell/True"
PIT_OK=1 TIMEOUT=3 QEMU="$BIN/fake-qemu-pit" iter "$PW" t 2 shell "shell" "$PW/bl.bin" help shell > /dev/null
chk "a valid table is observed as ok" "$(jget "$PW/execution_record.json" storage_partition_table)" "ok"
rm -f "$PW/storage_tokens.txt"
TIMEOUT=3 QEMU="$BIN/fake-qemu-pit" iter "$PW" t 3 shell "shell" "$PW/bl.bin" help shell > /dev/null
chk "silence is unknown, never missing" "$(jget "$PW/execution_record.json" storage_partition_table)" "unknown"

hdr "iteration: trace filter and emulator sync"

TF="$ROOT/trace_filter"; mkdir -p "$TF"
python3 - "$TF/big.log" <<'PYGEN'
import sys
with open(sys.argv[1], "w") as w:
    w.write("Taking exception 4 [Data Abort]\n...ESR 0x25/0x96000046 FAR 0x12860010 ELR 0x9021f3dc\n")
    w.write("0xc9000000:  stp x29, x30, [sp, #-16]!\n")
    for i in range(20000):
        w.write("0x%x:  nop\n" % (0x91000000 + i * 4))
    w.write("0x02100000:  mrs x1, currentel\n")
    for i in range(20000):
        w.write("0x%x:  nop\n" % (0x92000000 + i * 4))
    w.write("Taking exception 4 [Data Abort]\n...FAR 0x12869999 ELR 0x90210000\n")
PYGEN
python3 "$S/run/trace_filter.py" --out "$TF/small.log" --stats "$TF/st.json" --watch 0xc9000000,0x02100000 < "$TF/big.log"
chk "the filtered trace is under 1% of the input" \
    "$([ "$(wc -c < "$TF/small.log")" -lt $(( $(wc -c < "$TF/big.log") / 100 )) ] && echo yes)" "yes"
chk "the exception count covers the whole input and watched PCs keep their order" \
    "$(jget "$TF/st.json" exceptions)/$(jeval "$TF/st.json" '",".join(e["pc"] for e in d["stage_entries_seen"])')" "2/0xc9000000,0x02100000"
( . "$S/run/execution_state.sh"; state_origin "$TF/small.log" "$TF/origin.txt"; echo "$STATE_ORIGIN_TYPE|$STATE_ORIGIN_ESR|$STATE_ORIGIN_FAR" ) > "$TF/orig.txt"
chk "the first exception survives filtering" "$(cat "$TF/orig.txt")" "Data Abort|0x25/0x96000046|0x12860010"
chk "the last FAR survives in the tail" "$(grep -c '0x12869999' "$TF/small.log")" "1"
printf '' | python3 "$S/run/trace_filter.py" --out "$TF/empty.log" --stats "$TF/e.json"
chk "empty input yields an empty file (a zero-byte trace means QEMU never ran)" "$(wc -c < "$TF/empty.log" | tr -d ' ')" "0"

SW=$(new_ws sync); printf 'int v1;\n' > "$SW/emulator/emulator.c"
QROOT="$ROOT/qemu_fake"; mkdir -p "$QROOT/hw/arm"; printf 'int old;\n' > "$QROOT/hw/arm/bootweaver_test.c"
bash "$S/build/sync_emulator.sh" "$SW" bootweaver-test "$QROOT" >/dev/null 2>&1
chk "the emulator source is copied into the QEMU tree" "$(cat "$QROOT/hw/arm/bootweaver_test.c")" "int v1;"
printf 'int v2;\n' > "$SW/emulator/emulator.c"
bash "$S/build/sync_emulator.sh" "$SW" bootweaver-test "$QROOT" >/dev/null 2>&1
chk "a later edit is propagated" "$(cat "$QROOT/hw/arm/bootweaver_test.c")" "int v2;"
UW=$(new_ws sync_unknown); printf 'int z;\n' > "$UW/emulator/emulator.c"
bash "$S/build/sync_emulator.sh" "$UW" no-such-emulator "$QROOT" >/dev/null 2>&1
chk "an unknown emulator target fails (exit 3)" "$?" "3"

parts_finish
