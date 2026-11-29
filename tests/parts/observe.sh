#!/usr/bin/env bash
# Memory-log observer (memory_log_observer.py) and the observation channels of one iteration: monitor-socket
# dumps of a wrapping ring, region derivation, token channels, host/guest separation, reset signal, watched
# stage-entry PCs, stall judgement. The fake QEMU below answers `pmemsave` over a unix-socket monitor with a
# synthetic ring and emits UART lines, host lines and a trace; every address and string is made up.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

OB_PYPATH="$S/analysis:$S/build:$S/run:$S/repair:$S/verify:$S/records"
ob_get() { jeval "$1" "' '.join(map(str, ($2,)))"; }   # ob_get <file> <expr[, expr...]>: values as print() would show them
OB="$ROOT/observe"; mkdir -p "$OB"
FQ="$OB/fakeqemu.py"
cat > "$FQ" <<'PYEOF'
import os
import re
import signal
import socket
import sys
import threading
import time


class Ring:
    """A console ring inside a larger region (offset zone_off, zone bytes), wrapping like pstore."""

    def __init__(self, size, zone, zone_off=0x40, pad=0):
        self.size, self.zone, self.zone_off, self.pad = size, zone, zone_off, pad
        self.buf = bytearray(zone)
        self.pos = 0
        self.t = 0.0
        self.n = 0
        self.lock = threading.Lock()

    def emit(self, text, dt=0.1):
        if self.pad:                    # fixed-size lines: none ever straddles the wrap
            text = text.ljust(self.pad - 16)
        with self.lock:
            for b in b"[%12.6f] %s\n" % (self.t, text.encode()):
                self.buf[self.pos] = b
                self.pos = (self.pos + 1) % self.zone
            self.t += dt
            self.n += 1

    def emit_many(self, count, task="[1:swapper/0]", dt=0.1):
        for _ in range(count):
            self.emit("<0>.(0)%smsg %d" % (task, self.n), dt)

    def image(self):
        with self.lock:
            mem = bytearray(self.size)
            mem[self.zone_off:self.zone_off + self.zone] = self.buf
            return bytes(mem)


class Monitor(threading.Thread):
    """HMP over a unix socket: banner + prompt, `pmemsave ADDR SIZE "FILE"`."""
    PROMPT = b"(qemu) "

    def __init__(self, path, base, ring, on_dump=None):
        super().__init__(daemon=True)
        self.path, self.base, self.ring, self.on_dump = path, base, ring, on_dump
        self.dumps = 0
        self.srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        if os.path.exists(path):
            os.unlink(path)
        self.srv.bind(path)
        self.srv.listen(4)

    def run(self):
        while True:
            try:
                conn, _ = self.srv.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(conn,), daemon=True).start()

    def serve(self, conn):
        conn.sendall(b"QEMU monitor - type 'help' for more information\r\n" + self.PROMPT)
        buf = b""
        try:
            while True:
                data = conn.recv(4096)
                if not data:
                    return
                buf += data
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    conn.sendall(line + b"\r\n" + self.handle(line.decode().strip()) + self.PROMPT)
        except OSError:
            return
        finally:
            conn.close()

    def handle(self, cmd):
        m = re.match(r'pmemsave\s+(\S+)\s+(\d+)\s+"(.*)"$', cmd)
        if not m:
            return b"unknown command: '%s'\r\n" % cmd.encode()
        addr, size, path = int(m.group(1), 0), int(m.group(2)), m.group(3)
        if addr != self.base or size != self.ring.size:
            return b"Invalid parameter 'addr'\r\n"
        if self.on_dump:
            self.on_dump(self)
        with open(path, "wb") as fh:
            fh.write(self.ring.image())
        self.dumps += 1
        return b""


def main(argv):
    mon_path = fifo = None
    i = 0
    while i < len(argv):
        if argv[i] == "-monitor" and argv[i + 1].startswith("unix:"):
            mon_path = argv[i + 1][5:].split(",")[0]
            i += 1
        elif argv[i] == "-D":
            fifo = argv[i + 1]
            i += 1
        i += 1
    env = os.environ.get
    with open(env("FAKE_ARGS_OUT", os.devnull), "w") as fh:
        fh.write(" ".join(argv) + "\n")
    # what the QEMU process was given in its environment (the emulator reads these)
    with open(env("FAKE_ENV_OUT", os.devnull), "w") as fh:
        fh.write("BOOTWEAVER_MEMORY_LOG_REGION=%s\n" % os.environ.get("BOOTWEAVER_MEMORY_LOG_REGION", "<unset>"))

    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    ring = Ring(int(env("FAKE_SIZE", "16384"), 0), int(env("FAKE_ZONE", "4096"), 0),
                pad=int(env("FAKE_PAD", "0")))
    base = int(env("FAKE_BASE", "0x50100000"), 0)
    adv = int(env("FAKE_ADV", "10"))
    task = env("FAKE_TASK", "[1:swapper/0]")

    bare = int(env("FAKE_BARE", "0"))
    bare_text = env("FAKE_BARE_TEXT", "boot stage")

    def on_dump(mon):
        if mon.dumps == 0:
            # the bootloader's own lines in a shared ring: a timestamp, and no task at all
            for i in range(bare):
                ring.emit("%s %d ready" % (bare_text, i), 0.1)
        if mon.dumps == 0 and env("FAKE_BANNER", "1") == "1":
            ring.emit("<0>-(0)[0:swapper]Linux version 9.9.9-test", 0.1)
        ring.emit_many(adv, task=task)

    if mon_path:
        Monitor(mon_path, base, ring, on_dump).start()

    out, err = sys.stdout, sys.stderr
    out.write("[BLDR] boot start\n")
    out.flush()
    time.sleep(float(env("FAKE_JUMP_AFTER", "0.3")))
    out.write("[LK]jump to K64 0x40080000\n")
    out.flush()
    t_jump = time.time()
    for extra in (env("FAKE_STDOUT_EXTRA") or "").split("|"):
        if extra:
            out.write(extra + "\n")
            out.flush()
    if env("FAKE_NO_HOST") != "1":
        err.write("qemu-system-aarch64: info: fake-emulator: image attached\n")
        err.flush()
    reset_after = env("FAKE_RESET_AFTER")
    reset_done = reset_after is None

    storm = int(env("FAKE_EXC", "0"))
    trace_lines = [x for x in (env("FAKE_TRACE") or "").split("|") if x]
    tf = open(fifo, "w") if (fifo and (storm or trace_lines)) else None
    if tf:
        for x in trace_lines:
            tf.write(x + "\n")
        tf.flush()
        if not storm:
            tf.close()
            tf = None

    t_end = time.time() + float(env("FAKE_RUN", "30"))
    while time.time() < t_end:
        if not reset_done and time.time() - t_jump >= float(reset_after):
            err.write("qemu-system-aarch64: info: fake-emulator: %s\n" %
                      env("FAKE_RESET_LINE", "UNMODELLED read 0xfeed0010"))
            err.flush()
            reset_done = True
        if tf:
            try:
                for _ in range(2000):
                    tf.write("Taking exception 4 [Data Abort]\nFAR 0x1000\n")
                tf.flush()
                storm -= 1
                if storm <= 0:
                    tf.close()
                    tf = None
            except (BrokenPipeError, ValueError, OSError):
                tf = None
        else:
            time.sleep(0.05)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PYEOF

mkdir -p "$OB/bin"
printf '#!/usr/bin/env bash\nexec python3 "%s" "$@"\n' "$FQ" > "$OB/bin/fake-qemu"
chmod +x "$OB/bin/fake-qemu"
MO="$S/run/memory_log_observer.py"


hdr "observer: sampling interval"
OB_R=$(PYTHONPATH="$OB_PYPATH" python3 - <<'PY'
import memory_log_observer as m
cap = 262144
p = m.IntervalPlanner(cap, floor=3, ceiling=12, initial=5)
a = p.update(0, 5)                                       # no data yet: initial value
p2 = m.IntervalPlanner(cap, 3, 12, 5); p2.update(1000, 5); b = p2.update(10, 100)
p3 = m.IntervalPlanner(cap, 3, 12, 5); c = p3.update(500000, 5)    # fast: floor
p4 = m.IntervalPlanner(cap, 3, 12, 5); d = p4.update(100000, 5)    # 20000 B/s -> 0.5*cap/rate
p5 = m.IntervalPlanner(cap, 3, 12, 5); p5.update(500000, 5); e = p5.update(0, 5)   # a burst is not averaged
p6 = m.IntervalPlanner(cap, 1, 12, 5); f = p6.update(100, 4, overrun=True)         # overrun: treated as a full ring
print(a, b, c, round(d, 2), e, f)
PY
)
chk "interval: initial before data, ceiling when quiet, floor when fast, half of capacity/rate in between, bursts are not averaged, an overrun counts as a full ring" \
    "$OB_R" "5.0 12.0 3.0 6.55 3.0 2.0"

hdr "observer: merging snapshots"
OB_R=$(PYTHONPATH="$OB_PYPATH" python3 - <<'PY'
import memory_log_observer as m
A = (b"\0\0[   1.000000] <0>.(0)[1:init]alpha\n[   2.000000] <0>.(0)[1:init]beta\n"
     b"[   3.000000] <0>.(0)[1:init]gam")                      # line cut at the end of the dump
B = (b"[   2.000000] <0>.(0)[1:init]beta\n[   3.000000] <0>.(0)[1:init]gamma\n"
     b"[   4.000000] dump: [0x10] = 0x1\n\r[   5.000000] after-cr\n"
     b"[   6.000000] ab\n[   6.000000] abc\n")
merged = m.merge_parsed([m.parse_snapshot(A), m.parse_snapshot(B)])
print("|".join("%g %s" % (t, x.split("]", 1)[-1]) for t, x in merged))
gaps = m.find_gaps([(0, ""), (1, ""), (2.6, ""), (4.0, ""), (10.0, "")])
print(len(gaps), round(sum(g[2] for g in gaps), 2))
rep = m.gap_report([(0.0, ""), (1.0, ""), (2.6, ""), (4.0, ""), (10.0, "")])
print(rep["count"], rep["total_s"], rep["span_s"])
PY
)
chk "merge: a cut line is dropped when a whole copy exists, complete short lines are kept, only hex-dump lines are dropped, and lines starting with \\r survive" \
    "$(echo "$OB_R" | sed -n 1p)" "1 alpha|2 beta|3 gamma|5 after-cr|6 ab|6 abc"
chk "suspected loss: only gaps over 1.5 s (1.6 s, 6.0 s) are counted" "$(echo "$OB_R" | sed -n 2p)" "2 7.6"
chk "the loss report carries the total and the overall length" "$(echo "$OB_R" | sed -n 3p)" "2 7.6 10.0"

hdr "observer: dumps over the monitor socket"
OB_PLAN="$OB/plan.json"
cat > "$OB_PLAN" <<'EOF'
{"channel":"memory_log","region_base":"0x50100000","region_size":16384,"console_size":2048,"source":"cmdline","evidence":"synthetic"}
EOF
ob_serve() {   # <socket> <lines added per dump> <server lifetime in seconds>
    rm -f "$1"
    FAKE_BASE=0x50100000 FAKE_SIZE=16384 FAKE_ZONE=2048 FAKE_PAD=64 FAKE_ADV="$2" FAKE_RUN="$3" \
        python3 "$FQ" -monitor "unix:$1,server,nowait" >/dev/null 2>&1 &
    OB_SRV=$!
    local i=0; while [ ! -S "$1" ] && [ $i -lt 60 ]; do sleep 0.05; i=$((i+1)); done
}
# The ring holds 32 lines of 64 bytes; 12 new lines per dump keep the dumps overlapping, so nothing is lost.
ob_serve "$OB/m1.sock" 12 8
python3 "$MO" watch --plan "$OB_PLAN" --socket "$OB/m1.sock" --snap-dir "$OB/s1" \
    --out "$OB/k1.log" --stats "$OB/k1.json" --deadline 1.0 --final-margin 0.2 \
    --floor 0.05 --ceiling 0.15 --initial 0.1 >/dev/null 2>&1
kill "$OB_SRV" 2>/dev/null; wait "$OB_SRV" 2>/dev/null
OB_N=$(ob_get "$OB/k1.json" "d['snapshots']")
chk "several dumps were taken" "$([ "${OB_N:-0}" -ge 3 ] && echo yes || echo no)" "yes"
chk "the union loses no line although the ring wraps (12 lines per dump + 1 banner)" \
    "$(ob_get "$OB/k1.json" "d['lines']")" "$((1 + 12 * ${OB_N:-0}))"
chk "overlapping dumps leave no suspected gap" "$(ob_get "$OB/k1.json" "d['gaps']['count']")" "0"
chk "raw snapshots are kept" "$(find "$OB/s1" -name 'ps_*.bin' | wc -l | tr -d ' ')" "$OB_N"
chk "the merged log is one '<kernel seconds> <text>' line per entry in time order" \
    "$(python3 - "$OB/k1.log" <<'PY'
import sys
ts = []
for l in open(sys.argv[1], encoding="latin1"):
    head, _, text = l.rstrip("\n").partition(" ")
    ts.append(float(head))
print("sorted" if ts == sorted(ts) and ts else "bad")
PY
)" "sorted"
chk "region and source come from the plan only and appear in the statistics" \
    "$(ob_get "$OB/k1.json" "d['region']['base'], d['region']['size'], d['region']['source']")" "0x50100000 16384 cmdline"

# 50 lines between dumps (ring of 32) are overwritten; that must be reported as loss, not silence.
ob_serve "$OB/m2.sock" 50 8
python3 "$MO" watch --plan "$OB_PLAN" --socket "$OB/m2.sock" --snap-dir "$OB/s2" \
    --out "$OB/k2.log" --stats "$OB/k2.json" --deadline 0.8 --final-margin 0.2 \
    --floor 0.05 --ceiling 0.15 --initial 0.1 >/dev/null 2>&1
kill "$OB_SRV" 2>/dev/null; wait "$OB_SRV" 2>/dev/null
chk "an overwritten stretch counts as suspected loss (over 1.5 s)" \
    "$(ob_get "$OB/k2.json" "'yes' if d['gaps']['count']>=1 and d['gaps']['total_s']>=1.5 else 'no'")" "yes"
chk "overruns are counted separately" "$(ob_get "$OB/k2.json" "'yes' if d['overruns']>=1 else 'no'")" "yes"
chk "fast filling shrinks the interval to the floor" "$(ob_get "$OB/k2.json" "d['interval']['min_used']")" "0.05"

# Start signal: nothing is dumped before the console prints the jump line.
ob_serve "$OB/m3.sock" 12 8
: > "$OB/con3.txt"
python3 "$MO" watch --plan "$OB_PLAN" --socket "$OB/m3.sock" --snap-dir "$OB/s3" \
    --out "$OB/k3.log" --stats "$OB/k3.json" --deadline 1.8 --final-margin 0.2 \
    --floor 0.05 --ceiling 0.15 --initial 0.1 \
    --console "$OB/con3.txt" --start-token "jump to K64" >/dev/null 2>&1 &
OB_W=$!
sleep 0.6
OB_T0=$(python3 -c "import time;print('%.6f'%time.time())")
printf 'boot\n[LK]jump to K64 0x1\n' >> "$OB/con3.txt"
wait "$OB_W"
kill "$OB_SRV" 2>/dev/null; wait "$OB_SRV" 2>/dev/null
chk "dumping starts after the start signal" \
    "$(python3 - "$OB/s3/ps_1.time" "$OB_T0" <<'PY'
import sys
print("after" if float(open(sys.argv[1]).read()) >= float(sys.argv[2]) else "before")
PY
)" "after"
chk "the statistics record kernel_handoff as the start trigger" "$(ob_get "$OB/k3.json" "d['started']")" "kernel_handoff"

# Without a monitor (QEMU did not start) it ends with an empty log and a reason.
python3 "$MO" watch --plan "$OB_PLAN" --socket "$OB/none.sock" --snap-dir "$OB/s4" \
    --out "$OB/k4.log" --stats "$OB/k4.json" --deadline 1 --socket-wait 0.3 >/dev/null 2>&1
chk "without a monitor the reason is recorded" "$(ob_get "$OB/k4.json" "d['ended']")" "no_monitor"
chk "an unobserved channel leaves an empty log (distinct from a missing file)" "$(wc -l < "$OB/k4.log" | tr -d ' ')" "0"

# On SIGTERM it merges the snapshots it has and ends.
ob_serve "$OB/m5.sock" 12 8
python3 "$MO" watch --plan "$OB_PLAN" --socket "$OB/m5.sock" --snap-dir "$OB/s5" \
    --out "$OB/k5.log" --stats "$OB/k5.json" --floor 0.05 --ceiling 0.15 --initial 0.1 >/dev/null 2>&1 &
OB_W=$!
sleep 0.8; kill -TERM "$OB_W" 2>/dev/null; wait "$OB_W" 2>/dev/null
kill "$OB_SRV" 2>/dev/null; wait "$OB_SRV" 2>/dev/null
chk "the merged log remains after SIGTERM" "$(ob_get "$OB/k5.json" "'yes' if d['lines']>0 and d['ended']=='signal' else 'no'")" "yes"

# Without a usable region plan the channel stays off.
printf '{"channel":"memory_log","region_base":"zz","region_size":10}\n' > "$OB/bad_plan.json"
printf '{"channel":"uart","region_base":"0x1000","region_size":4096}\n' > "$OB/wrong_ch.json"
printf '{"channel":"memory_log","region_base":"0x1000","region_size":4096}\n' > "$OB/no_console.json"
python3 "$MO" check-plan "$OB_PLAN" 2>/dev/null; chk "a valid plan passes" "$?" "0"
python3 "$MO" check-plan "$OB/nope.json" 2>/dev/null; chk "no plan: channel off" "$?" "1"
python3 "$MO" check-plan "$OB/bad_plan.json" 2>/dev/null; chk "a non-numeric region is rejected" "$?" "1"
python3 "$MO" check-plan "$OB/wrong_ch.json" 2>/dev/null; chk "a channel other than memory_log is rejected" "$?" "1"
python3 "$MO" check-plan "$OB/no_console.json" 2>/dev/null; chk "a plan without console_size is usable (capacity assumed to be the whole region)" "$?" "0"


hdr "observer: region derivation"
cat > "$OB/bl.log" <<'EOF'
1791000000.100000 [0100] boot stage start
1791000000.200000 [0200] reserve-R[3].start: 0x50100000, size: 0x40000 map:0 name:pstore
1791000000.300000 RAM_CONSOLE pstore_addr:0x50100000, pstore_size:0x40000, pstore_console_size:0x20000, pstore_pmsg_size:0x8000
1791000000.400000 [0300] reserve-R[4].start: 0x60000000, size: 0x100000 map:0 name:other
EOF
python3 "$MO" derive --bootloader-log "$OB/bl.log" > "$OB/derived_lk.json" 2>/dev/null
chk "the region is derived from the bootloader log (start, size, console_size)" \
    "$(ob_get "$OB/derived_lk.json" "d['region_base'], d['region_size'], d['console_size'], d['source']")" \
    "0x50100000 262144 131072 lk_log"
chk "the original line is returned as evidence" \
    "$(ob_get "$OB/derived_lk.json" "'yes' if 'name:pstore' in d['evidence'] and 'pstore_console_size' in d['evidence'] else 'no'")" "yes"
chk "the channel name is memory_log" "$(ob_get "$OB/derived_lk.json" "d['channel']")" "memory_log"

python3 "$MO" derive --cmdline 'console=ttyS0 ramoops.mem_address=0x50100000 ramoops.mem_size=0x40000 ramoops.console_size=0x20000 quiet' \
    > "$OB/derived_cl.json" 2>/dev/null
chk "the region is derived from a command-line token" \
    "$(ob_get "$OB/derived_cl.json" "d['region_base'], d['region_size'], d['console_size'], d['source']")" \
    "0x50100000 262144 131072 cmdline"
python3 "$MO" derive --cmdline 'ramoops.mem_address=0x50100000 ramoops.mem_size=256K ramoops.console_size=128K' \
    > "$OB/derived_k.json" 2>/dev/null
chk "K and M suffixes are understood" "$(ob_get "$OB/derived_k.json" "d['region_size'], d['console_size']")" "262144 131072"

python3 "$MO" derive --bootloader-log "$OB/bl.log" \
    --cmdline 'ramoops.mem_address=0x50100000 ramoops.mem_size=0x40000 ramoops.console_size=0x20000' \
    --out "$OB/plan_out.json" >/dev/null 2>&1
chk "two agreeing sources are merged and a plan file is written" \
    "$(ob_get "$OB/plan_out.json" "d['source'], d['region_base']")" "cmdline 0x50100000"
python3 "$MO" check-plan "$OB/plan_out.json" 2>/dev/null
chk "the derived plan is readable by watch as it is" "$?" "0"

python3 "$MO" derive --bootloader-log "$OB/bl.log" \
    --cmdline 'ramoops.mem_address=0x70000000 ramoops.mem_size=0x40000' >/dev/null 2>&1
chk "disagreeing sources fail instead of guessing" "$?" "1"
printf 'nothing about rings here\n' > "$OB/bl_none.log"
python3 "$MO" derive --bootloader-log "$OB/bl_none.log" >/dev/null 2>&1
chk "no line naming a region fails" "$?" "1"
python3 "$MO" derive --cmdline 'ramoops.mem_address=0x50100000' >/dev/null 2>&1
chk "a start without a size fails (no guessing from one half)" "$?" "1"

hdr "observer: token channels and the strict early_kernel judgement"
printf 'early_kernel\tLinux version\tmemory_log\nshell\tprompt$\nrootfs\tfoo\tuart\npartitions_up\tmmcblk\\d+: p\\d+\tmemory_log\n' > "$OB/tok.txt"
chk "without a third column the channel is uart" \
    "$(PYTHONPATH="$OB_PYPATH" python3 -c "
import memory_log_observer as m
print(','.join(c for _,_,c in m.read_tokens('$OB/tok.txt')))")" "memory_log,uart,uart,memory_log"

cat > "$OB/k_ok.log" <<'EOF'
0.000000 <0>-(0)[0:swapper]Linux version 9.9.9-test (x@y)
0.100000 <0>.(0)[1:swapper/0]some line
5.000000 <0>.(0)[4:kworker/0:0] mmcblk0: p1 p2 p3
EOF
python3 "$MO" scan --tokens "$OB/tok.txt" --log "$OB/k_ok.log" > "$OB/scan_ok.json"
chk "only memory_log tokens are evaluated (uart tokens are left alone)" "$(ob_get "$OB/scan_ok.json" "' '.join(d['reached'])")" "early_kernel partitions_up"
chk "early_kernel evidence carries kernel time, task and banner" \
    "$(ob_get "$OB/scan_ok.json" "d['alive_evidence']['kernel_time'], d['alive_evidence']['task'], d['alive_evidence']['banner'], d['alive_evidence']['via']")" \
    "0.0 swapper True banner"
chk "a backslash token is a regular expression" "$(ob_get "$OB/scan_ok.json" "d['hits']['partitions_up']['matched']")" "mmcblk0: p1"

# A matching string without a task prefix is not a running kernel.
cat > "$OB/k_notask.log" <<'EOF'
0.000000 Linux version 9.9.9-test pasted by someone
1.000000 another line without a task
EOF
python3 "$MO" scan --tokens "$OB/tok.txt" --log "$OB/k_notask.log" > "$OB/scan_nt.json"
chk "lines without a task prefix do not count as early_kernel" "$(ob_get "$OB/scan_nt.json" "'early_kernel' in d['reached']")" "False"
# A single line shows no continuity.
printf '0.000000 <0>-(0)[0:swapper]Linux version 9.9.9-test\n' > "$OB/k_one.log"
python3 "$MO" scan --tokens "$OB/tok.txt" --log "$OB/k_one.log" > "$OB/scan_one.json"
chk "a single task line is rejected with a reason" \
    "$(ob_get "$OB/scan_one.json" "('early_kernel' in d['reached'], len(d['hits'].get('early_kernel_rejected', [])))")" "(False, 1)"

# Fallback token: when the banner was overwritten in the ring, the record must say 'banner not observed'.
printf 'early_kernel\tFreeing unused kernel memory\tmemory_log\n' > "$OB/tok_alt.txt"
cat > "$OB/k_alt.log" <<'EOF'
96.000000 <0>.(0)[1:swapper/0]Freeing unused kernel memory: 5632K
97.000000 <0>.(0)[1:init]init: first stage
EOF
python3 "$MO" scan --tokens "$OB/tok_alt.txt" --log "$OB/k_alt.log" > "$OB/scan_alt.json"
chk "a verdict by fallback token records 'banner not observed'" \
    "$(ob_get "$OB/scan_alt.json" "(d['alive_evidence']['via'], d['alive_evidence']['banner'], 'banner not observed' in d['alive_evidence']['note'])")" \
    "('alternate', False, True)"

# Provenance: the same string in the emulator source means we wrote it.
mkdir -p "$OB/src"; printf 'static const char *s = "Linux version";\n' > "$OB/src/m.c"
python3 "$MO" scan --tokens "$OB/tok.txt" --log "$OB/k_ok.log" --src-dir "$OB/src" > "$OB/scan_inj.json"
chk "a token found in the emulator source is judged self-injected" "$(ob_get "$OB/scan_inj.json" "d['injected'], d['injected_token']")" "True Linux version"


hdr "observer: host and guest line separation"
printf 'guest one\r\n1791000000.5 qemu-system-aarch64: info: x\nqemu-system-aarch64: warning: y\nguest two\n' > "$OB/con_h.txt"
python3 "$MO" split-host --console "$OB/con_h.txt" --host "$OB/host_h.txt" >/dev/null
chk "the console keeps guest lines only, byte for byte" "$(od -An -c "$OB/con_h.txt" | tr -s ' \n' ' ')" \
    "$(printf 'guest one\r\nguest two\n' | od -An -c | tr -s ' \n' ' ')"
chk "host lines (with and without a timestamp) go to the host file" "$(wc -l < "$OB/host_h.txt" | tr -d ' ')" "2"
printf 'only guest\n' > "$OB/con_g.txt"; cp "$OB/con_g.txt" "$OB/con_g.before"
python3 "$MO" split-host --console "$OB/con_g.txt" --host "$OB/host_g.txt" >/dev/null
chk "without host lines the console file is untouched" "$(cmp -s "$OB/con_g.txt" "$OB/con_g.before" && echo same)" "same"
chk "without host lines no host file is created" "$([ -e "$OB/host_g.txt" ] && echo made || echo none)" "none"

hdr "observer: guest reset signal"
OB_R=$(PYTHONPATH="$OB_PYPATH" python3 - <<'PY'
import memory_log_observer as m
host = [(100.0, "qemu-system-aarch64: info: m: warm start"),
        (101.4, "qemu-system-aarch64: info: m: UNMODELLED read 0xfeed0010"),
        (None, "qemu-system-aarch64: info: m: UNMODELLED read 0xfeed0010")]
pats = ["UNMODELLED read 0xfeed0010"]
r = lambda **kw: m.guest_reset(**kw)
a = r(host_lines=host, kernel_handoff_epoch=100.5, patterns=pats, window_s=5)     # 0.9 s later
b = r(host_lines=host, kernel_handoff_epoch=90.0, patterns=pats, window_s=5)      # 11.4 s later: outside the window
c = r(host_lines=host, kernel_handoff_epoch=102.0, patterns=pats, window_s=5)     # the line precedes the jump
d = r(host_lines=[host[2]], kernel_handoff_epoch=100.5, patterns=pats, window_s=5) # a line without a timestamp
e = r(host_lines=host, kernel_handoff_epoch=None, patterns=pats, window_s=5)      # jump not observed
f = r(host_lines=host, kernel_handoff_epoch=100.5, patterns=[], window_s=5)       # no pattern
g = r(host_lines=host, kernel_handoff_epoch=100.5, patterns=["UNMODELLED read 0x[0-9a-f]+"], window_s=5)
print(a["signal"], b["signal"], c["signal"], d["signal"], e["signal"], f["signal"], g["signal"], a["delta_s"])
PY
)
chk "true inside the window; false outside it, before the jump, without a timestamp, without a jump or without patterns; regular expressions are allowed" \
    "$OB_R" "True False False False False False True 0.9"
OB_R=$(BOOTWEAVER_RESET_PATTERNS='[ "a b", "c" ]' PYTHONPATH="$OB_PYPATH" python3 -c "
import memory_log_observer as m
print(m.reset_patterns(None))")
chk "patterns come from the environment (JSON list)" "$OB_R" "['a b', 'c']"
OB_R=$(BOOTWEAVER_RESET_PATTERNS=$'x y\nz' PYTHONPATH="$OB_PYPATH" python3 -c "
import memory_log_observer as m
print(m.reset_patterns(None))")
chk "patterns come from the environment (one per line)" "$OB_R" "['x y', 'z']"
printf '{"channel":"memory_log","region_base":"0x1000","region_size":4096,"reset_patterns":["from-plan"],"reset_window_s":2.5}\n' > "$OB/plan_rp.json"
OB_R=$(BOOTWEAVER_RESET_WINDOW_S='' PYTHONPATH="$OB_PYPATH" python3 -c "
import memory_log_observer as m
print(m.reset_patterns('$OB/plan_rp.json', env={}), m.reset_window('$OB/plan_rp.json', env={}),
      m.reset_window('$OB/plan_rp.json', env={'BOOTWEAVER_RESET_WINDOW_S': '7'}), m.reset_window(None, env={}))")
chk "patterns and window come from the plan, the environment overrides the window, and there is no built-in list" "$OB_R" "['from-plan'] 2.5 7.0 10.0"
chk "without patterns the list is empty (no built-in device values)" "$(PYTHONPATH="$OB_PYPATH" python3 -c "
import memory_log_observer as m
print(m.reset_patterns(None, env={}))")" "[]"


hdr "observer: watched stage-entry PCs"
cat > "$OB/sm_v2.json" <<'EOF'
{"stages":[
 {"index":0,"name":"s0","state":"exec","arch":"aarch32","origin":"container","entry_pc":"0x60000000","base":{"load_base":1610612736},"file_range":[0,4096],"entry_pc_file_offset":0},
 {"index":1,"name":"s1","state":"exec","arch":"aarch64","origin":"storage","entry_pc":"0x60400000"},
 {"index":2,"name":"s2","state":"encrypted","entry_pc":"0x60800000"},
 {"index":3,"name":"s3","state":"exec","entry_pc":null}]}
EOF
cat > "$OB/sm_v1.json" <<'EOF'
{"stages":[
 {"index":0,"name":"bl1","state":"exec","file_range":[4096,8192],"entry_pc_file_offset":4352,"base":{"load_base":3221225472,"confidence":"x"}},
 {"index":1,"name":"bl2","state":"exec","file_range":[8192,16384],"entry_pc_file_offset":null,"base":{"load_base":3221233664}},
 {"index":2,"name":"enc","state":"encrypted","file_range":[0,4096],"entry_pc_file_offset":0}]}
EOF
OB_R=$(PYTHONPATH="$OB_PYPATH" python3 - "$OB" <<'PY'
import json, sys
import trace_filter as t
ob = sys.argv[1]
v2 = t.stage_watch(ob + "/sm_v2.json")
v1 = t.stage_watch(ob + "/sm_v1.json")
print(",".join(x["pc"] for x in v2), "|", ",".join(x["from"] for x in v2))
print(",".join(x["pc"] for x in v1), "|", ",".join(x["from"] for x in v1))
print(t.stage_watch(ob + "/missing.json"), t.stage_watch(ob + "/plan.json"))
PY
)
chk "v2: entry_pc is used (AArch64 included); non-runnable stages and stages without an entry are left out" "$(echo "$OB_R" | sed -n 1p)" "0x60000000,0x60400000 | entry_pc,entry_pc"
chk "v1: load_base + (entry offset - range start) from the base dict" "$(echo "$OB_R" | sed -n 2p)" "0xc0000100 | base+entry_offset"
chk "no map or no stage gives an empty list (not a failure)" "$(echo "$OB_R" | sed -n 3p)" "[] []"
if OB_V=$(PYTHONPATH="$OB_PYPATH" python3 - "$OB" <<'PY' 2>/dev/null
import os, shutil, sys, tempfile
import verify
ob = sys.argv[1]
d = tempfile.mkdtemp()
shutil.copy(ob + "/sm_v1.json", d + "/boot_stages.json")
print(",".join(hex(s["pc"]) for s in verify.stage_entries(d)))
shutil.rmtree(d)
PY
); then
    chk "the watch value equals the entry PC that verify.py item 4 looks for (v1)" "$OB_V" "0xc0000100"
fi

# Filter: zero-padded notation, longer numbers, hits inside a block, early exit
{
    echo "Taking exception 4 [Data Abort]"
    echo "...ESR 0x25/0x96000046 FAR 0x12860010 ELR 0x00000000c0000100"
    echo "0x00000000c0000100:  nop"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14; do echo "0x9100000$i:  nop"; done
    echo "0x1c0000100:  nop"
    echo "0x0000000060400000:  nop"
    echo "0xc0000100:  nop"
} > "$OB/trace_a.log"
python3 "$S/run/trace_filter.py" --out "$OB/trace_a.out" --stats "$OB/trace_a.json" \
    --boot-stages "$OB/sm_v1.json" --watch 0x60400000 < "$OB/trace_a.log"
# The first sighting is the ELR of the exception line (line 2); 0x1c0000100 (line 18) is a longer address with the same prefix.
chk "a zero-padded PC is caught, a longer number (0x1c0000100) is not, and only the first sighting counts" \
    "$(ob_get "$OB/trace_a.json" "','.join('%s@%d' % (e['pc'], e['line']) for e in d['stage_entries_seen'])")" \
    "0xc0000100@2,0x60400000@19"
chk "the union of --watch and --boot-stages (no duplicates)" "$(ob_get "$OB/trace_a.json" "d['watch']")" "['0x60400000', '0xc0000100']"
chk "a hit inside an exception block is marked after the block (the block is not split)" \
    "$(awk '/Taking exception/{b=1} b&&n<12{n++; if (/stage-entry/) bad=1} END{print bad?"split":"intact"}' "$OB/trace_a.out")" "intact"
chk "the marker keeps the 0x notation verify.py looks for" "$(grep -c '^\[stage-entry 0xc0000100 ' "$OB/trace_a.out")" "1"
( . "$S/run/execution_state.sh"; state_origin "$OB/trace_a.out" "$OB/origin_a.txt"; echo "$STATE_ORIGIN_TYPE|$STATE_ORIGIN_FAR|$STATE_ORIGIN_ELR" ) > "$OB/orig_a.txt"
chk "first-exception extraction is unaffected by the markers" "$(cat "$OB/orig_a.txt")" "Data Abort|0x12860010|0x00000000c0000100"

{ for i in $(seq 1 30); do echo "Taking exception 4 [Data Abort]"; echo "FAR 0x1000"; done; } > "$OB/trace_b.log"
python3 "$S/run/trace_filter.py" --out "$OB/trace_b.out" --stats "$OB/trace_b.json" < "$OB/trace_b.log"
chk "without an exception limit there is no early exit" "$(ob_get "$OB/trace_b.json" "d['early_exit']")" "None"
rm -f "$OB/stop.flag"
python3 "$S/run/trace_filter.py" --out "$OB/trace_c.out" --stats "$OB/trace_c.json" \
    --max-exceptions 10 --stop-file "$OB/stop.flag" < "$OB/trace_b.log"
chk "beyond the limit a stop file is created and the reason recorded" \
    "$([ -e "$OB/stop.flag" ] && echo flag || echo none) $(ob_get "$OB/trace_c.json" "d['early_exit']['limit']")" "flag 10"
chk "the input is read to the end after the early-exit signal so exceptions are still counted" "$(ob_get "$OB/trace_c.json" "d['exceptions']")" "30"


hdr "observer: stall judgement with the kernel channel"
ob_sc_row() {   # <iteration> <state_kernel_last> <state_kernel_unique> (empty: no kernel fields) [<effect>]
    local r="{\"iteration\":$1,\"state_exceptions\":0,\"state_far\":\"none\",\"state_elr\":\"none\",\"state_origin_esr\":\"none\",\"state_origin_far\":\"none\",\"state_origin_elr\":\"none\",\"state_milestone\":\"kernel_handoff\",\"state_console_bytes\":45,\"state_console_unique\":2"
    [ -n "$2" ] && r="$r,\"state_kernel_last\":$2,\"state_kernel_unique\":$3"
    [ -n "${4:-}" ] && r="$r,\"effect\":\"$4\""
    echo "$r}"
}
ob_sc_run() { python3 "$S/run/stop_conditions.py" "$1" --milestones kernel_handoff,early_kernel 2>/dev/null; }
mkdir -p "$OB/sc1" "$OB/sc2" "$OB/sc3" "$OB/sc4" "$OB/sc5"
{ ob_sc_row 1 "" ""; ob_sc_row 2 "" ""; ob_sc_row 3 "" ""; } > "$OB/sc1/iterations.jsonl"
OB_J=$(ob_sc_run "$OB/sc1")
chk "records without kernel fields stall as before (stall 2)" "$(echo "$OB_J" | jget - stall_count kernel_moving)" "2 False"
chk "without kernel fields best_progress has no kernel entry" "$(echo "$OB_J" | jeval - '"kernel_uniq" in d["best_progress"]')" "False"
{ ob_sc_row 1 26 3000; ob_sc_row 2 140 9000; ob_sc_row 3 390 40000; } > "$OB/sc2/iterations.jsonl"
OB_J=$(ob_sc_run "$OB/sc2")
chk "a deepening kernel log is not a stall even when the UART execution state is unchanged" "$(echo "$OB_J" | jget - stall_count kernel_moving)" "0 True"
chk "best_progress carries the kernel depth" "$(echo "$OB_J" | jget - best_progress.kernel_uniq best_progress.kernel_last_time best_progress.kernel_iteration)" "40000 390.0 3"
{ ob_sc_row 1 390 40000; ob_sc_row 2 396 40800; ob_sc_row 3 388 39500; } > "$OB/sc3/iterations.jsonl"
OB_J=$(ob_sc_run "$OB/sc3")
chk "a few percent of jitter on the same plateau is not progress (the stall accumulates)" "$(echo "$OB_J" | jget - stall_count kernel_moving)" "2 False"
{ ob_sc_row 1 "" ""; ob_sc_row 2 "" ""; ob_sc_row 3 26 3000; } > "$OB/sc4/iterations.jsonl"
OB_J=$(ob_sc_run "$OB/sc4")
chk "the iteration where the kernel log first appears counts as movement" "$(echo "$OB_J" | jget - stall_count kernel_moving)" "0 True"
# A change that left the UART unchanged but deepened the kernel log was not futile.
{ ob_sc_row 1 390 40000 applied; ob_sc_row 2 1500 120000; } > "$OB/sc5/iterations.jsonl"
OB_J=$(ob_sc_run "$OB/sc5")
chk "a change that deepened the kernel log is not counted as futile" "$(echo "$OB_J" | jget - futile_changes)" "0"
{ ob_sc_row 1 390 40000 applied; ob_sc_row 2 392 40100; } > "$OB/sc5/iterations.jsonl"
OB_J=$(ob_sc_run "$OB/sc5")
chk "a change that moved neither UART nor kernel is futile" "$(echo "$OB_J" | jget - futile_changes)" "1"


hdr "observer: one iteration with a monitor socket on the fake QEMU"
ob_ws() {   # <name> -> workdir
    local wd="$OB/$1"; mkdir -p "$wd/emulator" "$wd/logs" "$wd/storage"
    printf '### bypass 1\n- Target: t\n- Reason: r\n- Method: m\n- Side effects: s\n' > "$wd/emulator/bypass_records.md"
    printf 'static int unrelated;\n' > "$wd/emulator/emulator.c"
    printf 'container' > "$wd/bl.bin"
    printf 'kernel_handoff\tjump to K64\nearly_kernel\tLinux version\tmemory_log\nuserspace\tmsg 5\tmemory_log\n' > "$wd/milestone_tokens.txt"
    echo "$wd"
}
ob_iteration() {   # <workdir> <iteration> <milestone list>; environment variables are set by the caller
    QEMU="$OB/bin/fake-qemu" TRACE_DIR="$OB/traces" MEMORY_LOG_FLOOR=0.2 MEMORY_LOG_CEILING=0.5 FAKE_PAD=64 \
        bash "$S/run/run_iteration.sh" "$1" fakem "$2" early_kernel "$3" "$1/bl.bin" help shell > "$1/obs_$2.json" 2> "$1/err_$2.txt"
}
cat > "$OB/plan_e2e.json" <<'EOF'
{"channel":"memory_log","region_base":"0x50100000","region_size":16384,"console_size":4096,"source":"cmdline","evidence":"synthetic","reset_patterns":["UNMODELLED read 0xfeed0010"],"reset_window_s":5}
EOF
python3 - "$OB" <<'PY'
import json, sys
ob = sys.argv[1]
json.dump({"stages": [
    {"index": 0, "name": "s0", "state": "exec", "arch": "aarch32", "entry_pc": "0x60000000"},
    {"index": 1, "name": "s1", "state": "exec", "arch": "aarch64", "entry_pc": "0x60400000"}]},
    open(ob + "/sm_e2e.json", "w"))
PY

# With a plan: the monitor attaches, host lines are separated, the kernel log fills the milestones.
OBW1=$(ob_ws e2e_on); cp "$OB/plan_e2e.json" "$OBW1/memory_log_plan.json"; cp "$OB/sm_e2e.json" "$OBW1/boot_stages.json"
TIMEOUT=4 TIMEOUT_PROBE=0 FAKE_RUN=30 FAKE_RESET_AFTER=0.4 FAKE_ARGS_OUT="$OB/args_on.txt" \
    FAKE_ENV_OUT="$OB/env_on.txt" BOOTWEAVER_MEMORY_LOG_REGION=0x1:0x2 \
    FAKE_TRACE='0x0000000060000000:  nop|0x60400000:  nop' \
    FAKE_STDOUT_EXTRA='qemu-system-aarch64: info: leaked into stdout|S-BOOT guest line' \
    ob_iteration "$OBW1" 1 "kernel_handoff,early_kernel,userspace"
OB_O="$OBW1/obs_1.json"
chk "[plan] QEMU gets a monitor socket" "$(grep -c -- '-monitor unix:.*,server,nowait' "$OB/args_on.txt")" "1"
chk "[plan] the console holds guest lines only (host lines removed, guest lines kept)" \
    "$(grep -c 'qemu-system' "$OBW1/logs/console_1.txt") $(grep -c 'S-BOOT guest line' "$OBW1/logs/console_1.txt")" "0 1"
chk "[plan] host lines go to host_1.txt (timestamped lines plus lines moved from the console)" \
    "$(grep -c 'qemu-system' "$OBW1/logs/host_1.txt") $(grep -c 'leaked into stdout' "$OBW1/logs/host_1.txt") $(grep -c '^[0-9]*\.[0-9]* qemu-system' "$OBW1/logs/host_1.txt")" "3 1 2"
chk "[plan] kernel_1.log has '<seconds> <text>' lines" "$(head -1 "$OBW1/logs/kernel_1.log" | grep -c '^0.000000 .*Linux version')" "1"
chk "[plan] memory_log tokens reach early_kernel and userspace (and the uart token kernel_handoff)" \
    "$(ob_get "$OB_O" "','.join(d['milestones_reached'])")" "kernel_handoff,early_kernel,userspace"
chk "[plan] the highest milestone is userspace" "$(ob_get "$OB_O" "d['milestone']")" "userspace"
chk "[plan] early_kernel evidence (banner, task, kernel time)" \
    "$(ob_get "$OB_O" "d['early_kernel_evidence']['via'], d['early_kernel_evidence']['task'], d['early_kernel_evidence']['kernel_time']")" "banner swapper 0.0"
chk "[plan] channels: UART bytes, kernel lines, host lines" \
    "$(ob_get "$OB_O" "'yes' if d['channels']['uart_bytes']>0 and d['channels']['kernel_lines']>=20 and d['channels']['host_lines']==3 else d['channels']")" "yes"
chk "[plan] a reset host line right after the jump raises guest_reset_signal" "$(ob_get "$OB_O" "d['guest_reset_signal']")" "True"
chk "[plan] kernel depth metrics (last time, distinct lines)" "$(ob_get "$OB_O" "'yes' if d['kernel_last_time']>=1 and d['kernel_uniq']>=20 else 'no'")" "yes"
chk "[plan] watched PCs: v2 entry PCs (zero-padded too) are found in the trace" \
    "$(ob_get "$OBW1/logs/trace_1.json" "','.join(e['pc'] for e in d['stage_entries_seen'])")" "0x60000000,0x60400000"
chk "[plan] raw snapshots remain in the trace folder" "$(find "$OB/traces/memory_log_1" -name 'ps_*.bin' | wc -l | tr -d ' ' | awk '{print ($1>=3)?"yes":"no"}')" "yes"
chk "[plan] the execution state carries channels and kernel" "$(ob_get "$OBW1/execution_state.json" "'channels' in d and d['kernel']['enabled']")" "True"
chk "[plan] run_ok" "$(ob_get "$OB_O" "d['run_ok']")" "True"
# The emulator's write guard is armed from the plan - the range the host reads (16384 = 0x4000)
chk "[plan] the QEMU process gets BOOTWEAVER_MEMORY_LOG_REGION=<base>:<size> from the plan, not the stale environment value" \
    "$(cat "$OB/env_on.txt")" "BOOTWEAVER_MEMORY_LOG_REGION=0x50100000:0x4000"
chk "[plan] the protected region is announced on the iteration stderr" "$(grep -c 'BOOTWEAVER_MEMORY_LOG_REGION=0x50100000:0x4000' "$OBW1/err_1.txt")" "1"
# Where the channel logs are
chk "[plan] the execution record names kernel_log and host_log (this iteration, files exist)" \
    "$(ob_get "$OB_O" "d['kernel_log'].endswith('/logs/kernel_1.log') and d['host_log'].endswith('/logs/host_1.txt')") $([ -f "$OBW1/logs/kernel_1.log" ] && [ -f "$OBW1/logs/host_1.txt" ] && echo files)" \
    "True files"

# Without a plan: no monitor, no new files, the console as is, the execution-state keys as before.
OBW2=$(ob_ws e2e_off); cp "$OB/sm_e2e.json" "$OBW2/boot_stages.json"
TIMEOUT=4 TIMEOUT_PROBE=0 FAKE_RUN=1 FAKE_ARGS_OUT="$OB/args_off.txt" \
    FAKE_ENV_OUT="$OB/env_off.txt" BOOTWEAVER_MEMORY_LOG_REGION=0x1:0x2 BOOTWEAVER_RESET_PATTERNS='' \
    FAKE_STDOUT_EXTRA='qemu-system-aarch64: info: leaked into stdout|S-BOOT guest line' \
    ob_iteration "$OBW2" 1 "kernel_handoff,early_kernel,userspace"
OB_O="$OBW2/obs_1.json"
chk "[no plan] QEMU gets no monitor socket" "$(grep -c -- '-monitor' "$OB/args_off.txt")" "0"
chk "[no plan] no kernel log, memory_log or reset file is created" \
    "$(find "$OBW2/logs" \( -name 'kernel_*' -o -name 'memory_log_*' -o -name 'reset_*' \) | wc -l | tr -d ' ')" "0"

# A broken plan: the channel stays off and no protected region is given.
OBW8=$(ob_ws e2e_badplan); cp "$OB/sm_e2e.json" "$OBW8/boot_stages.json"; cp "$OB/bad_plan.json" "$OBW8/memory_log_plan.json"
TIMEOUT=3 TIMEOUT_PROBE=0 FAKE_RUN=1 FAKE_ARGS_OUT="$OB/args_bad.txt" FAKE_ENV_OUT="$OB/env_bad.txt" ob_iteration "$OBW8" 1 "kernel_handoff"
chk "[broken plan] no monitor socket, no protected region, and the iteration is fine" \
    "$(grep -c -- '-monitor' "$OB/args_bad.txt") $(cat "$OB/env_bad.txt") $(ob_get "$OBW8/obs_1.json" "d['run_ok'], d['kernel_log']")" \
    "0 BOOTWEAVER_MEMORY_LOG_REGION=<unset> True None"
chk "[broken plan] the plan is announced as unusable" "$(grep -c 'memory_log_plan.json is unusable' "$OBW8/err_1.txt")" "1"

# Kernel task-line shape: when the target kernel does not print [pid:comm], the analyzer writes the shape to a file.
# The fake kernel prints "{comm=init}"; with the default shape there is no task line and early_kernel is not credited.
ob_rx_ws() {   # <name> -> workdir (with a plan, memory_log tokens only)
    local wd; wd=$(ob_ws "$1"); cp "$OB/plan_e2e.json" "$wd/memory_log_plan.json"; cp "$OB/sm_e2e.json" "$wd/boot_stages.json"
    printf 'kernel_handoff\tjump to K64\nearly_kernel\tmsg\tmemory_log\n' > "$wd/milestone_tokens.txt"
    echo "$wd"
}
ob_rx_iteration() {   # <workdir>; environment variables are set by the caller
    TIMEOUT=4 TIMEOUT_PROBE=0 FAKE_RUN=30 FAKE_BANNER=0 FAKE_TASK='{comm=init}' ob_iteration "$1" 1 "kernel_handoff,early_kernel"
}
OBW9=$(ob_rx_ws e2e_rx_file); printf '\\{comm=([a-z]+)\\}\n' > "$OBW9/kernel_task_regex.txt"
KERNEL_TASK_REGEX='' ob_rx_iteration "$OBW9"
chk "[task shape] kernel_task_regex.txt makes early_kernel credited (the task name is the first group)" \
    "$(ob_get "$OBW9/obs_1.json" "d['milestone'], d['early_kernel_evidence']['task']")" "early_kernel init"
chk "[task shape] the scan report names the shape that decided (not the default)" \
    "$(ob_get "$OBW9/logs/memory_log_scan_1.json" "d['task_regex']['custom'], d['task_regex']['pattern']")" 'True \{comm=([a-z]+)\}'
chk "[task shape] stderr names the file the shape came from" "$(grep -c 'kernel_task_regex.txt' "$OBW9/err_1.txt")" "1"
OBW10=$(ob_rx_ws e2e_rx_env); printf '\\{comm=([a-z]+)\\}\n' > "$OBW10/kernel_task_regex.txt"
KERNEL_TASK_REGEX='\{nomatch=([a-z]+)\}' ob_rx_iteration "$OBW10"
chk "[task shape] KERNEL_TASK_REGEX in the environment wins over the file (a non-matching shape does not credit)" \
    "$(ob_get "$OBW10/obs_1.json" "d['milestone']") $(ob_get "$OBW10/logs/memory_log_scan_1.json" "d['task_regex']['pattern']")" 'kernel_handoff \{nomatch=([a-z]+)\}'
OBW11=$(ob_rx_ws e2e_rx_bad); printf '(\n' > "$OBW11/kernel_task_regex.txt"
KERNEL_TASK_REGEX='' ob_rx_iteration "$OBW11"
chk "[task shape] a broken expression is reported and the default shape is used (the iteration is fine, nothing credited)" \
    "$(grep -c 'kernel_task_regex.txt holds no valid regex' "$OBW11/err_1.txt") $(ob_get "$OBW11/obs_1.json" "d['run_ok'], d['milestone']") $(ob_get "$OBW11/logs/memory_log_scan_1.json" "d['task_regex']['custom']")" \
    "1 True kernel_handoff False"



# task-regex: 0 when valid, 1 when it does not compile, 3 when it compiles but is too loose (it still prints the value).
OB_R=""
for v in '\{comm=([a-z]+)\}' '(' '\w+' '.' '[a-z]+ [a-z]+' 'a|bcdef' 'boot|jump|stage' 'x*' '\[\w+\]'; do
    python3 "$MO" task-regex --value "$v" >/dev/null 2>&1; OB_R="$OB_R$? "
done
chk "task-regex: valid 0, broken 1, loose 3 (\\w+, ., classes only, a poor branch, matches lines without a task, empty match, two fixed characters)" "$OB_R" "0 1 3 3 3 3 3 3 3 "
printf '\\w+\n' > "$OB/rx_loose.txt"
chk "task-regex: a loose shape is printed as written (so the caller passes it on and the rejection is reported) with the reason on stderr" \
    "$(python3 "$MO" task-regex --file "$OB/rx_loose.txt" 2>"$OB/rx_loose.err"; echo " rc=$?") $(grep -c 'too loose\|not used for the verdict' "$OB/rx_loose.err")" '\w+ rc=3 1'

hdr "observer: region string, task-shape file, ERE to Python"
printf '{"channel":"memory_log","region_base":"0x50100000","region_size":"256K","console_size":4096}\n' > "$OB/plan_k.json"
printf '{"channel":"memory_log","region_base":"0xffffffffffffff00","region_size":256}\n' > "$OB/plan_wrap.json"
printf '{"channel":"memory_log","region_base":"0xfffffffffffffe00","region_size":256}\n' > "$OB/plan_edge.json"
chk "region: the plan region as <base>:<size> in hex" "$(python3 "$MO" region "$OB_PLAN" 2>/dev/null)" "0x50100000:0x4000"
chk "region: K and M suffixes are expanded to hex (the emulator reads C integers only)" "$(python3 "$MO" region "$OB/plan_k.json" 2>/dev/null)" "0x50100000:0x40000"
chk "region: a missing or broken plan fails and prints nothing" \
    "$(python3 "$MO" region "$OB/nope.json" 2>/dev/null; echo "rc=$?") $(python3 "$MO" region "$OB/bad_plan.json" 2>/dev/null; echo "rc=$?")" "rc=1 rc=1"
chk "region: a region beyond 64 bits is refused first, the largest fitting one is accepted" \
    "$(python3 "$MO" region "$OB/plan_wrap.json" >/dev/null 2>&1; echo "rc=$?") $(python3 "$MO" region "$OB/plan_edge.json" 2>/dev/null)" "rc=1 0xfffffffffffffe00:0x100"

printf '\xef\xbb\xbf\r\n   \r\n\\{comm=([a-z]+)\\}  \r\nsecond line\r\n' > "$OB/rx_crlf.txt"
chk "task-regex: skips a BOM and blank lines, takes the first line as written (only a trailing CR is stripped)" \
    "$(python3 "$MO" task-regex --file "$OB/rx_crlf.txt" 2>/dev/null | od -An -c | tr -s ' ' | tr -d '\n')" \
    "$(printf '\\{comm=([a-z]+)\\}  ' | od -An -c | tr -s ' ' | tr -d '\n')"
: > "$OB/rx_empty.txt"; printf '  \n\r\n' > "$OB/rx_blank.txt"; printf '(unclosed\n' > "$OB/rx_bad.txt"
chk "task-regex: an empty, blank, non-compiling or missing file fails" \
    "$(for f in rx_empty rx_blank rx_bad rx_nofile; do python3 "$MO" task-regex --file "$OB/$f.txt" >/dev/null 2>&1; printf '%s ' "$?"; done)" "1 1 1 1 "
chk "task-regex: --value is checked the same way (a valid value is printed as is)" \
    "$(python3 "$MO" task-regex --value '<[[:digit:]]+\|([[:alpha:]_]+)>' 2>/dev/null) $(python3 "$MO" task-regex --value '(' >/dev/null 2>&1; echo "rc=$?")" \
    '<[[:digit:]]+\|([[:alpha:]_]+)> rc=1'

OB_R=$(PYTHONPATH="$OB_PYPATH" python3 - <<'PY'
import re
import memory_log_observer as m
conv = m.ere_to_python
print(conv(r"[[:digit:]]+"), conv(r"[^]a]"), conv(r"[[:alpha:][:digit:]_]"), conv(r"[[]x"), conv(r"\[[[:space:]]*"))
print(re.search(conv(r"<[[:digit:]]+\|([[:alpha:]_]+)>"), "<12|worker_x>").group(1))
print(bool(re.search(conv(r"[[:punct:]]"), "a")), bool(re.search(conv(r"[[:punct:]]"), "a_")), bool(re.search(conv(r"^[[:xdigit:]]+$"), "09afAF")))
PY
)
chk "ERE to Python: only POSIX classes are rewritten ([[:digit:]] is not misread as the set '[:digit')" \
    "$(echo "$OB_R" | sed -n 1p)" '[0-9]+ [^\]a] [a-zA-Z0-9_] [\[]x \[[ \t\n\r\f\v]*'
chk "ERE to Python: the rewritten expression matches (classes, punctuation, hex)" "$(echo "$OB_R" | sed -n 2,3p | tr '\n' ' ')" "worker_x False True True "

OB_R=$(cd "$S/run" && KERNEL_TASK_REGEX='' python3 - <<'PY'
import memory_log_observer as m
print(m.task_of("<0>.(0)[1:swapper/0]x"), m.task_of("<0>.(0){comm=init}x"), m.TASK_REGEX_CUSTOM)
PY
)
chk "task shape: without the environment variable the default [pid:comm] shape is used" "$OB_R" "swapper/0 None False"
OB_R=$(cd "$S/run" && KERNEL_TASK_REGEX='\{comm=([a-z]+)\}' python3 - <<'PY'
import memory_log_observer as m
print(m.task_of("<0>.(0)[1:swapper/0]x"), m.task_of("<0>.(0){comm=init}x"), m.TASK_REGEX_CUSTOM)
PY
)
chk "task shape: KERNEL_TASK_REGEX replaces the shape" "$OB_R" "None init True"
OB_R=$(cd "$S/run" && KERNEL_TASK_REGEX='<[[:digit:]]+\|([[:alpha:]_]+)>' python3 - <<'PY' 2>/dev/null
import memory_log_observer as m
print(m.task_of("<0>.(0)<12|worker_x>x"), m.task_of("<0>.(0)<12|1234>x"), m.TASK_REGEX_CUSTOM)
PY
)
chk "task shape: POSIX classes written as an ERE mean the same from the environment and from the file" "$OB_R" "worker_x None True"
OB_R=$(cd "$S/run" && KERNEL_TASK_REGEX='(' python3 - <<'PY' 2>"$OB/rx_import.err"
import memory_log_observer as m
print(m.task_of("<0>.(0)[1:swapper/0]x"), m.TASK_REGEX_CUSTOM)
PY
)
chk "task shape: a broken KERNEL_TASK_REGEX kills no subcommand, is reported, and the default shape is used" \
    "$OB_R $(grep -c 'KERNEL_TASK_REGEX invalid regex' "$OB/rx_import.err")" "swapper/0 False 1"
KERNEL_TASK_REGEX='\{comm=([a-z]+)\}' python3 "$MO" scan --tokens "$OB/tok.txt" --log "$OB/k_ok.log" > "$OB/scan_rx.json"
chk "scan: the report names the shape used (custom=False for the default)" \
    "$(ob_get "$OB/scan_ok.json" "d['task_regex']['custom']") $(ob_get "$OB/scan_rx.json" "d['task_regex']['custom'], 'early_kernel' in d['reached']")" "False True False"

parts_finish
