#!/usr/bin/env bash
# Contracts between areas: what boot_stages.py writes is what verify.py and trace_filter.py read, merged stage maps,
# executed-versus-mentioned stage entries in the trace, silent-stage milestones, and the UART harness with --surface none.
# All values are synthetic.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

IT="$ROOT/stage_contracts"; rm -rf "$IT"; mkdir -p "$IT"

stage_qemu() {   # <console file> <trace file>: a QEMU that prints the console on stdout and writes the trace to -D
    cat > "$BIN/fake-qemu" <<FQ
#!/usr/bin/env bash
LOG=""
while [ \$# -gt 0 ]; do
  case "\$1" in -D) LOG="\$2"; shift 2;; *) shift;; esac
done
[ -n "\$LOG" ] && cat "$2" > "\$LOG"
cat "$1"
FQ
    chmod +x "$BIN/fake-qemu"
}

hdr "stage map consumers: verify.py and trace_filter.py derive the same stage-entry PCs from a boot_stages.py map"
# synthetic AArch64 image (two stubs, no encryption)
python3 - "$IT/a64.bin" <<'PYGEN'
import random, struct, sys
def stub():
    return (struct.pack("<I", 0x14000001) + struct.pack("<I", 0x10000000) +
            struct.pack("<I", 0xD5384241) + struct.pack("<I", 0xD51EC000))
def plain(n):
    b = bytearray()
    while len(b) < n: b += struct.pack("<I", 0xA9BF7BFD)
    return bytes(b[:n])
open(sys.argv[1], "wb").write(stub() + plain(0x8000 - 16) + stub() + plain(0x8000 - 16))
PYGEN
python3 "$S/analysis/boot_stages.py" "$IT/a64.bin" --out "$IT/sm.json" --quiet >/dev/null 2>&1
chk "boot_stages.py writes a v2 map (stages, entry_pc, arch, origin)" \
    "$(jeval "$IT/sm.json" 'all(all(k in s for k in ("entry_pc","arch","origin","confidence","anchors","entered_by","container")) for s in d["stages"])')" "True"
# A synthetic arm64 image without anchors has no base (so entry_pc is null); the comparison uses a copy with values filled in.
python3 - "$IT/sm.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for s in d["stages"]:
    if s.get("state") == "exec":
        s["base"] = {"load_base": 0x40000000}
        s["entry_pc"] = hex(0x40000000 + s["file_range"][0] + (s.get("entry_pc_file_offset") or 0))
json.dump(d, open(sys.argv[1], "w"))
PY
WATCH_V=$(python3 "$S/verify/verify.py" "$IT" --boot-stages "$IT/sm.json" --watch-list)
WATCH_T=$(python3 - "$S" "$IT/sm.json" <<'PY'
import sys
sys.path[:0] = [sys.argv[1] + "/" + d for d in ("analysis", "build", "run", "repair", "verify", "records")]
import trace_filter as tf
print(",".join(w["pc"] for w in tf.stage_watch(sys.argv[2])))
PY
)
chk "verify.py --watch-list and trace_filter.stage_watch give the same list" "$WATCH_V" "$WATCH_T"
chk "  the list is not empty" "$([ -n "$WATCH_V" ] && echo yes || echo no)" "yes"
# A v1 map (no entry_pc, base is a dict) yields the same values on both sides.
python3 - "$IT/sm.json" "$IT/sm_v1.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for s in d["stages"]:
    s.pop("entry_pc", None)
    if s.get("state") == "exec":
        s["base"] = {"load_base": 0x40000000 + s["file_range"][0]}
json.dump(d, open(sys.argv[2], "w"))
PY
V1A=$(python3 "$S/verify/verify.py" "$IT" --boot-stages "$IT/sm_v1.json" --watch-list)
V1B=$(python3 - "$S" "$IT/sm_v1.json" <<'PY'
import sys
sys.path[:0] = [sys.argv[1] + "/" + d for d in ("analysis", "build", "run", "repair", "verify", "records")]
import trace_filter as tf
print(",".join(w["pc"] for w in tf.stage_watch(sys.argv[2])))
PY
)
chk "a v1 map gives the same result on both sides (load_base + entry offset)" "$V1A" "$V1B"

hdr "boot_stages.py --merge (maps made per image are merged in chain order)"
python3 - "$IT/b64.bin" <<'PYGEN'
import struct, sys
def stub():
    return (struct.pack("<I", 0x14000001) + struct.pack("<I", 0x10000000) +
            struct.pack("<I", 0xD5384241) + struct.pack("<I", 0xD51EC000))
b = bytearray(stub())
while len(b) < 0x4000: b += struct.pack("<I", 0xA9BF7BFD)
open(sys.argv[1], "wb").write(bytes(b))
PYGEN
python3 "$S/analysis/boot_stages.py" "$IT/b64.bin" --origin storage --partition second --out "$IT/sm_b.json" --quiet >/dev/null 2>&1
python3 - "$IT/sm_b.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for s in d["stages"]:
    if s.get("state") == "exec":
        s["base"] = {"load_base": 0x48000000}
        s["entry_pc"] = hex(0x48000000 + (s.get("entry_pc_file_offset") or 0))
json.dump(d, open(sys.argv[1], "w"))
PY
python3 "$S/analysis/boot_stages.py" --merge "$IT/sm.json" "$IT/sm_b.json" --out "$IT/merged.json" --quiet >/dev/null 2>&1
chk "the merged map has as many stages as all inputs together" \
    "$(jeval "$IT/merged.json" 'len(d["stages"])')" "$(( $(jeval "$IT/sm.json" 'len(d["stages"])') + $(jeval "$IT/sm_b.json" 'len(d["stages"])') ))"
chk "  the origin and partition of the later image are preserved" "$(jeval "$IT/merged.json" '(d["stages"][-1]["origin"], d["stages"][-1].get("partition"))')" "('storage', 'second')"
chk "  both consumers get the same PCs from the merged map" \
    "$(python3 "$S/verify/verify.py" "$IT" --boot-stages "$IT/merged.json" --watch-list | tr ',' '\n' | grep -c .)" \
    "$(jeval "$IT/merged.json" 'sum(1 for s in d["stages"] if s["state"]=="exec" and s.get("entry_pc"))')"
printf 'not json' > "$IT/bad.json"
python3 "$S/analysis/boot_stages.py" --merge "$IT/sm.json" "$IT/bad.json" --out "$IT/m2.json" >/dev/null 2>&1
chk "an unreadable input exits 2 and writes no file" "$?:$([ -f "$IT/m2.json" ] && echo wrote || echo none)" "2:none"

hdr "trace: a stage entry counts only on an executed instruction line (a PC named in a FAR line is not an entry)"
printf 'IN: f\n0x0000000040080000:  d53800a0  mrs x0, mpidr_el1\nTaking exception 3 [Data Abort]\n  FAR 0x0000000048200000\n0x0000000048200000:  e59f0000  ldr r0, [pc]\n' \
  | python3 "$S/run/trace_filter.py" --out "$IT/tf.log" --stats "$IT/tf.json" --watch 0x40080000,0x48200000
chk "the loose sighting also counts FAR lines (both)" "$(jeval "$IT/tf.json" '[e["pc"] for e in d["stage_entries_seen"]]')" "['0x40080000', '0x48200000']"
chk "  the executed sighting uses instruction lines only, in order (the line number is that of the instruction, not of the FAR line)" "$(jeval "$IT/tf.json" '[(e["pc"], e["line"]) for e in d["stage_entries_executed"]]')" "[('0x40080000', 2), ('0x48200000', 5)]"
printf 'Taking exception 3\n  FAR 0x0000000048200000\n  ELR 0x0000000048200000\n' \
  | python3 "$S/run/trace_filter.py" --out "$IT/tf2.log" --stats "$IT/tf2.json" --watch 0x48200000
chk "a PC that appears only in a FAR/ELR line is not an executed sighting" "$(jeval "$IT/tf2.json" '(len(d["stage_entries_seen"]), len(d["stage_entries_executed"]))')" "(1, 0)"

hdr "a silent stage credits its entry milestone by executed PC (stage_milestones.json, run_emulator.sh)"
RW=$(new_ws pcmilestone)
cat > "$RW/boot_stages.json" <<'JSON'
{"schema_version": 2, "arch": "arm64", "stages": [
 {"index": 0, "name": "alpha", "state": "exec", "entry_pc": "0x40080000", "arch": "aarch64", "origin": "container",
  "file_range": [0, 4096], "base": {"load_base": 1074266112}, "entry_pc_file_offset": 0},
 {"index": 1, "name": "beta",  "state": "exec", "entry_pc": "0x48200000", "arch": "aarch64", "origin": "container",
  "file_range": [4096, 8192], "base": {"load_base": 1209008128}, "entry_pc_file_offset": 4096},
 {"index": 2, "name": "gamma", "state": "exec", "entry_pc": "0x50100000", "arch": "aarch64", "origin": "container",
  "file_range": [8192, 12288], "base": {"load_base": 1343225856}, "entry_pc_file_offset": 8192}]}
JSON
cat > "$RW/stage_milestones.json" <<'JSON'
{"schema": 1, "milestones": [
 {"milestone": "alpha_entry", "stage": "alpha", "index": 0, "entry_pc": "0x40080000"},
 {"milestone": "beta_entry",  "stage": "beta",  "index": 1, "entry_pc": "0x48200000"},
 {"milestone": "gamma_entry", "stage": "gamma", "index": 2, "entry_pc": "0x50100000"}]}
JSON
printf 'alpha_entry\tALPHA-BANNER\n' > "$RW/milestone_tokens.txt"
printf 'x' > "$RW/bl.bin"
printf 'ALPHA-BANNER\n' > "$ROOT/it_con.txt"
# beta executes as an instruction line; gamma appears only in a FAR line
printf 'IN: f\n0x0000000048200000:  d503201f  nop\nTaking exception 3\n  FAR 0x0000000050100000\n' > "$ROOT/it_trc.txt"
stage_qemu "$ROOT/it_con.txt" "$ROOT/it_trc.txt"
QEMU="$BIN/fake-qemu" bash "$S/run/run_emulator.sh" "$RW" m "$RW/bl.bin" help 1 shell "alpha_entry,beta_entry,gamma_entry" >/dev/null 2>&1
chk "a milestone with a token is credited by token, one without by executed PC" "$(jeval "$RW/execution_state.json" 'sorted(d["milestones_reached"])')" "['alpha_entry', 'beta_entry']"
chk "  a stage seen only in a FAR line (gamma) is not credited" "$(jeval "$RW/execution_state.json" '"gamma_entry" in d["milestones_reached"]')" "False"
chk "  the highest milestone is reported" "$(jeval "$RW/execution_state.json" 'd["milestone"]')" "beta_entry"
# An emulator source holding the token cancels every milestone, PC-credited ones included (injection takes priority).
printf 'static const char *x = "ALPHA-BANNER";\n' > "$RW/emulator/emulator.c"
QEMU="$BIN/fake-qemu" bash "$S/run/run_emulator.sh" "$RW" m "$RW/bl.bin" help 2 shell "alpha_entry,beta_entry,gamma_entry" >/dev/null 2>&1
chk "when the source check trips, PC-credited milestones are not credited either" "$(jeval "$RW/execution_state.json" '(d["milestones_reached"], d["source_check"]["injected"])')" "([], True)"
rm -f "$RW/emulator/emulator.c"
# The first stage is where the emulator places the CPU, so its entry is not credited by PC alone.
printf '' > "$RW/milestone_tokens.txt"
printf 'IN: f\n0x0000000040080000:  d503201f  nop\n0x0000000048200000:  d503201f  nop\n' > "$ROOT/it_trc2.txt"
stage_qemu "$ROOT/it_con.txt" "$ROOT/it_trc2.txt"
QEMU="$BIN/fake-qemu" bash "$S/run/run_emulator.sh" "$RW" m "$RW/bl.bin" help 4 shell "alpha_entry,beta_entry,gamma_entry" >/dev/null 2>&1
chk "the first stage (alpha) is not credited by PC, the next one (beta) is" "$(jeval "$RW/execution_state.json" 'd["milestones_reached"]')" "['beta_entry']"
stage_qemu "$ROOT/it_con.txt" "$ROOT/it_trc.txt"
# When the token file has a line for the milestone, the string decides and the PC does not credit it.
printf 'alpha_entry\tALPHA-BANNER\nbeta_entry\tNEVER-PRINTED\n' > "$RW/milestone_tokens.txt"
QEMU="$BIN/fake-qemu" bash "$S/run/run_emulator.sh" "$RW" m "$RW/bl.bin" help 3 shell "alpha_entry,beta_entry,gamma_entry" >/dev/null 2>&1
chk "a milestone with its own token is not credited by PC when the token is not seen" "$(jeval "$RW/execution_state.json" 'd["milestones_reached"]')" "['alpha_entry']"

hdr "harness: --surface none sends no input, and waiting for input is reported from observation only"
cat > "$IT/fq_parked.py" <<'PY'
import sys, time
# prints one line, then goes quiet while the receive-poll counter keeps growing
sys.stdout.write("boot line\n"); sys.stdout.flush()
p = 0; t0 = time.time()
while time.time() - t0 < 30:
    p += 1000000
    sys.stderr.write("qemu-system-aarch64: info: BOOTWEAVER-RX s=0 e=%d p=%d q=0\n" % (p, p)); sys.stderr.flush()
    time.sleep(0.25)
PY
cat > "$IT/fq_chatty.py" <<'PY'
import sys, time
p = 0; t0 = time.time()
while time.time() - t0 < 30:
    p += 1000000
    sys.stdout.write("still printing %d\n" % p); sys.stdout.flush()
    sys.stderr.write("BOOTWEAVER-RX s=0 e=%d p=%d q=0\n" % (p, p)); sys.stderr.flush()
    time.sleep(0.25)
PY
cat > "$IT/fq_flat.py" <<'PY'
import sys, time
sys.stdout.write("boot line\n"); sys.stdout.flush()
sys.stderr.write("BOOTWEAVER-RX s=0 e=1 p=1 q=0\n"); sys.stderr.flush()
time.sleep(30)
PY
cat > "$IT/fq_mute.py" <<'PY'
import sys, time
sys.stdout.write("boot line\n"); sys.stdout.flush()
time.sleep(30)
PY
hrun() {   # $1 = fake qemu, $2 = surface -> summary json path
    local out
    out="$IT/hs_$(basename "$1" .py)_$2.json"
    python3 "$S/run/uart_harness.py" --console "$IT/hc.txt" --input-log "$IT/hi.txt" --summary "$out" \
        --timeout 5 --surface "$2" -- python3 "$1" >/dev/null 2>&1
    echo "$out"
}
J=$(hrun "$IT/fq_parked.py" none)
chk "no surface: not one byte of input is sent (input_offered=false, bytes_sent=0)" "$(jeval "$J" '(d["input_offered"], d["bytes_sent"], d["supply_attempts"])')" "(False, 0, 0)"
chk "  polling that keeps growing after the console went quiet gives waiting_for_input=true" "$(jeval "$J" 'd["waiting_for_input"]')" "True"
J=$(hrun "$IT/fq_chatty.py" none)
chk "a console that keeps moving gives waiting_for_input=false even when polling grows" "$(jeval "$J" 'd["waiting_for_input"]')" "False"
J=$(hrun "$IT/fq_flat.py" none)
chk "polling that does not grow gives waiting_for_input=false" "$(jeval "$J" 'd["waiting_for_input"]')" "False"
J=$(hrun "$IT/fq_mute.py" none)
chk "an emulator that reports no RX activity gives null (unknown)" "$(jeval "$J" 'd["waiting_for_input"]')" "None"
J=$(hrun "$IT/fq_parked.py" shell)
chk "with a surface but no input plan no pattern is sent: source absent, with a reason (no default)" \
    "$(jeval "$J" '(d["input_offered"], d["bytes_sent"], d["source"], d.get("plan_note"))')" "(False, 0, 'absent', 'no input_plan.json')"
printf '{"autoboot_interrupt": {"bytes": "\\r", "count": 3}}\n' > "$IT/hplan.json"
python3 "$S/run/uart_harness.py" --console "$IT/hc.txt" --input-log "$IT/hi.txt" --summary "$IT/hs_plan.json" --plan "$IT/hplan.json" \
    --timeout 5 --surface shell -- python3 "$IT/fq_parked.py" >/dev/null 2>&1
chk "  with a derived input plan its pattern is sent (source derived)" \
    "$(jeval "$IT/hs_plan.json" '(d["input_offered"], d["source"], d["count"])')" "(True, 'derived', 3)"
RP=$(new_ws parked); printf 'x' > "$RP/bl.bin"
cat > "$BIN/fake-qemu-parked" <<EOF
#!/usr/bin/env bash
exec python3 "$IT/fq_parked.py"
EOF
chmod +x "$BIN/fake-qemu-parked"
TIMEOUT=5 TIMEOUT_PROBE=0 QEMU="$BIN/fake-qemu-parked" bash "$S/run/run_iteration.sh" "$RP" m 1 autoboot "autoboot" "$RP/bl.bin" help none > "$IT/obs_parked.json" 2>/dev/null
chk "execution_record.json carries the harness verdict for waiting_for_input" "$(jeval "$IT/obs_parked.json" '(d["waiting_for_input"], d["input_offered"], d["input_starved"], d["rx_reported"])')" "(True, False, False, True)"

parts_finish
