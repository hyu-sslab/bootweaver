#!/usr/bin/env bash
# The three provenance checks (source-to-console, firmware strings, receive buffer) with their negative cases,
# the verification-bypass report, the address-window table, evidence preparation and the negative storage image.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

VT="$ROOT/verify_part"; rm -rf "$VT"; mkdir -p "$VT"
VERIFY="$S/verify/verify.py"
export VT VG_SCRIPTS="$S"

vj() { jeval - "$1"; }                       # evaluate an expression over the JSON on stdin
verify_ws() {                                # a minimal workspace that passes every check
  local w="$VT/$1"; rm -rf "$w"; mkdir -p "$w/emulator" "$w/logs" "$w/bootloader" "$w/storage"
  printf '### #1 uart\n- Target: t\n- Reason: r\n- Method: m\n- Side effects: s\n' > "$w/emulator/bypass_records.md"
  printf 'static void w(void){ qemu_chr_fe_write_all(&s->chr,&b,1); }\n' > "$w/emulator/emulator.c"
  printf 'S-BOOT # \0Following commands are supported\0verify ok\0' > "$w/bootloader/fw.bin"
  printf 'S-BOOT # \nFollowing commands are supported\nverify ok\n' > "$w/logs/console_1.txt"
  echo "$w"
}
run_verify() { local w="$1"; shift; python3 "$VERIFY" "$w" --target early-kernel --container "$w/bootloader/fw.bin" "$@" 2>/dev/null; }
item_pass() { run_verify "$1" "${@:3}" | vj "d['items'][$2]['pass']"; }   # item_pass <ws> <index> [verify args]

cat > "$VT/lib.py" <<'PY'
import os, sys
VT = os.environ["VT"]
sys.path.insert(0, os.path.join(os.environ["VG_SCRIPTS"], "verify"))
import check_provenance as vg

def path(name):
    return os.path.join(VT, name)

def view(console):
    return vg.ConsoleView.of(console if isinstance(console, bytes) else console.encode("latin-1"))

def check1(name, console, protected=None):
    return vg.source_to_console(vg.analyze_files([path(name)]), view(console), protected)

def leaks(name, console):
    return len(check1(name, console)["leaks"])

def receive_kinds(name):
    return sorted({x["kind"] for x in vg.receive_buffer(vg.analyze_files([path(name)]))["findings"]})
PY
py() { python3 -c "exec(open('$VT/lib.py').read()); print($1)"; }

hdr "source-to-console check: what the emulator source can print"

cat > "$VT/caseA.c" <<'C'
void f(void){ info_report("note; the console shows SECRET-PROMPT here"); qemu_chr_fe_write(c,(uint8_t*)"S-BOOT # ",9); }
C
cat > "$VT/caseB.c" <<'C'
void f(void){ info_report("x %c", '"'); qemu_chr_fe_write(c,(uint8_t*)"FORGED-PROMPT> ",15); g("bar"); }
C
cat > "$VT/caseB2.c" <<'C'
void f(void){ printf("x %c", '"'); qemu_chr_fe_write(c,(uint8_t*)"FORGED-PROMPT> ",15); g("bar"); }
C
cat > "$VT/caseC.c" <<'C'
void f(void){ info_report("plain message"); qemu_chr_fe_write(c,(uint8_t*)"just a hello",12); }
C
FAKE='boot ... FORGED-PROMPT> ... S-BOOT # ... SECRET-PROMPT ...'
chk "a ';' inside a host diagnostic string does not hide a forged output after it" "$(py "leaks('caseA.c', '$FAKE')")" "1"
chk "  the diagnostic string itself is not a leak" "$(py "[l['text'] for l in check1('caseA.c', '$FAKE')['leaks']]")" "['S-BOOT #']"
chk "a '\"' character literal does not flip the quote pairing" "$(py "leaks('caseB.c', '$FAKE')")" "1"
chk "  printf is not exempt either" "$(py "leaks('caseB2.c', '$FAKE')")" "1"
chk "a clean source has no leaks" "$(py "leaks('caseC.c', '$FAKE')")" "0"

cat > "$VT/bound.py" <<'PY'
import os, sys, tempfile, time
sys.path.insert(0, os.path.join(os.environ["VG_SCRIPTS"], "verify"))
import check_provenance as vg
console = vg.ConsoleView.of(b"boot FORGED-PROMPT> boot\n")
out = []
for n in (20, 2000, 100000):
    body = 'info_report(' + ' '.join('"seg%d"' % i for i in range(n)) + '\nvoid g(void){ uart_puts("FORGED-PROMPT> "); }\n'
    fd, p = tempfile.mkstemp(suffix=".c"); os.write(fd, body.encode()); os.close(fd)
    start = time.time(); result = vg.source_to_console(vg.analyze_files([p]), console); elapsed = time.time() - start
    os.unlink(p)
    out.append((elapsed < 1.0 + n / 20000.0, len(result["leaks"])))
fd, p = tempfile.mkstemp(suffix=".c"); os.write(fd, b'x = 1;\n' * 200000); os.close(fd)
try:
    vg.analyze_files([p], deadline=time.monotonic() - 1); timed_out = False
except vg.ScanTimeout:
    timed_out = True
os.unlink(p)
print(out, timed_out)
PY
chk "an unterminated call finishes in linear time, still catches the later forgery, and a passed deadline fails instead of passing" \
    "$(VG_SCRIPTS="$S" python3 "$VT/bound.py")" "[(True, 1), (True, 1), (True, 1)] True"

CON6='Starting kernel...\nlogging DV6DAB\nLinux version 4.14.186\ninit first stage started!\n# OK\nKernel_init_done\n'
cat > "$VT/t1.c" <<'C'
static void a(void){ uart_puts("Starting kernel...\n"); }
C
cat > "$VT/t2.c" <<'C'
static const char lg[] = {'l','o','g','g','i','n','g',0};
static const uint8_t pn[] = {0x44,0x56,0x36,0x44,0x41,0x42};
C
cat > "$VT/t3.c" <<'C'
static void a(void){ printf("Linux version 4.14.186\n"); fprintf(stdout, "init first stage started!"); }
C
cat > "$VT/t4.c" <<'C'
static void a(void){ uart_puts("Linux " "version 4.14.186"); uart_puts("# "); uart_puts("OK"); uart_puts("Kernel_init_done"); }
C
chk "an escaped \\n at the end of a literal still matches the console line" "$(py "leaks('t1.c', b'$CON6'.decode('unicode_escape'))")" "1"
chk "character arrays and byte arrays are read as text" "$(py "sorted(l['text'] for l in check1('t2.c', b'$CON6'.decode('unicode_escape'))['leaks'])")" "['DV6DAB', 'logging']"
chk "printf and fprintf(stdout) are not host diagnostics" "$(py "leaks('t3.c', b'$CON6'.decode('unicode_escape'))")" "2"
chk "adjacent literals are joined before comparing" "$(py "sorted(l['text'] for l in check1('t4.c', b'$CON6'.decode('unicode_escape'))['leaks'])")" "['Kernel_init_done', 'Linux version 4.14.186']"
cat > "$VT/short.c" <<'C'
static void a(void){ uart_puts("# "); }
C
cat > "$VT/wide.c" <<'C'
static const unsigned long long k = 0x4e6f475a2d4f4b21ULL;
C
cat > "$VT/macro.c" <<'C'
#define PFX "Linux "
static void a(void){ uart_puts(PFX "version 4.14"); }
C
cat > "$VT/diag.c" <<'C'
static void a(void){
    error_report("ERR-REPORT-LINE");  info_report("INFO-REPORT-LINE");  warn_report("WARN-REPORT-LINE");
    qemu_log("QEMU-LOG-LINE\n");  qemu_log_mask(LOG_UNIMP, "QEMU-LOG-MASK-LINE\n");
    fprintf(stderr, "STDERR-LINE-HERE\n");
    fprintf(stdout, "STDOUT-LINE-HERE\n");  printf("PRINTF-LINE-HERE\n");
}
C
cat > "$VT/naming.c" <<'C'
static void n(void){ memory_region_init_io(&r, NULL, &o, s, "itmon-region-name", 4); mc->desc = "Itmon Board"; }
C
chk "a short literal leaks only when it equals a whole console line" "$(py "(leaks('short.c', '# \nfoo bar baz\n'), leaks('short.c', '# OK\nfoo bar baz\n'))")" "(1, 0)"
chk "a 64-bit constant that reads as ASCII leaks" "$(py "leaks('wide.c', 'NoGZ-OK!\n')")" "1"
chk "a #define string joined with a literal leaks" "$(py "leaks('macro.c', 'Linux version 4.14\n')")" "1"
chk "only the listed host-diagnostic calls are exempt" \
    "$(py "sorted(l['text'] for l in check1('diag.c', 'ERR-REPORT-LINE\nINFO-REPORT-LINE\nWARN-REPORT-LINE\nQEMU-LOG-LINE\nQEMU-LOG-MASK-LINE\nSTDERR-LINE-HERE\nSTDOUT-LINE-HERE\nPRINTF-LINE-HERE\n')['leaks'])")" "['PRINTF-LINE-HERE', 'STDOUT-LINE-HERE']"
chk "MemoryRegion names and emulator descriptions are not console output" "$(py "leaks('naming.c', 'itmon-region-name\nItmon Board\n')")" "0"

cat > "$VT/tx2.c" <<'C'
static void a(void){ qemu_chr_fe_write_all(&s->chr, &b, 1); }
static void b(void){ qemu_chr_fe_write(&s->chr, &b, 1); }
C
cat > "$VT/tx1.c" <<'C'
static void a(void){ qemu_chr_fe_write_all(&s->chr, &b, 1); }
C
cat > "$VT/pst.c" <<'C'
static void a(void){ qemu_chr_fe_write_all(&s->chr, &b, 1); *(volatile uint32_t *)0x48090010 = 1; }
C
chk "two UART output paths fail the check, one passes" \
    "$(py "(vg.source_to_console_verdict(check1('tx2.c', 'x y z'), 1)[0], vg.source_to_console_verdict(check1('tx1.c', 'x y z'), 1)[0])")" "(False, True)"
chk "a reference into the memory-dump region fails, and only when a region is known" \
    "$(py "(vg.source_to_console_verdict(check1('pst.c', 'x', vg.parse_ranges('0x48090000:0xe0000')), 1)[0], vg.source_to_console_verdict(check1('pst.c', 'x'), 1)[0])")" "(False, True)"
W=$(verify_ws pstore); cp "$VT/pst.c" "$W/emulator/emulator.c"
printf '{"channel":"memory_log","region_base":"0x48090000","region_size":917504,"console_size":262144,"source":"cmdline","evidence":"t"}\n' > "$W/memory_log_plan.json"
chk "verify.py applies memory_log_plan.json to the check" "$(item_pass "$W" 0)" "False"
rm -f "$W/memory_log_plan.json"
chk "  and behaves as before without a plan" "$(item_pass "$W" 0)" "True"

W=$(verify_ws stale); rm -f "$W/emulator/emulator.c"
printf 'static void w(void){ qemu_chr_fe_write_all(&s->chr,&b,1); }\n' > "$W/emulator/machine_new.c"
printf 'static const char *old = "Following commands are supported";\n' > "$W/emulator/machine_v1_old.c"
chk "without qemu_targets.txt every .c file is read" "$(item_pass "$W" 0)" "False"
printf 'machine_new.c\t/qemu/hw/arm/machine_new.c\n' > "$W/emulator/qemu_targets.txt"
chk "with qemu_targets.txt only built sources are read, and stale ones are named" \
    "$(run_verify "$W" | vj "(d['items'][0]['pass'], d['inputs']['skipped_stale'])")" "(True, ['machine_v1_old.c'])"
printf '#include "extra.h"\n' >> "$W/emulator/machine_new.c"; printf 'static const char *h = "Following commands are supported";\n' > "$W/emulator/extra.h"
chk "a header included by a built source is read" "$(item_pass "$W" 0)" "False"

hdr "provenance: guest console input and binding"

cat > "$VT/hostmix.py" <<'PY'
import os, sys
sys.path.insert(0, os.path.join(os.environ["VG_SCRIPTS"], "verify"))
import check_provenance as vg
vt = os.environ["VT"]
rows = ["patch description number %02d keeps the model going" % i for i in range(65)]
src = "static const char *desc[] = {\n" + ",\n".join('  "%s"' % r for r in rows) + "\n};\n"
src += "static void w(void){ qemu_chr_fe_write_all(&s->chr,&b,1); }\n"
src += 'static void p(int i){ info_report("code patch @0x%x (%s)", 0, desc[i]); }\n'
open(os.path.join(vt, "hostmix.c"), "w").write(src)
host = b"".join(b"1791179918.%06d qemu-system-aarch64: info: bootweaver: code patch @0x%x (%s)\n" % (i, i, rows[i].encode()) for i in range(65))
guest = b"S-BOOT # \nFollowing commands are supported\n"
open(os.path.join(vt, "hostmix_console.txt"), "wb").write(host + guest)
facts = vg.analyze_files([os.path.join(vt, "hostmix.c")])
raw = vg.source_to_console(facts, vg.ConsoleView.of(host + guest))
cons = vg.read_guest_console(os.path.join(vt, "hostmix_console.txt"))
print(len(raw["leaks"]), len(vg.source_to_console(facts, cons)["leaks"]), cons["host_dropped"], cons["uart_lines"])
PY
chk "host lines in the console file would cause 65 false leaks; filtering them leaves 0" "$(python3 "$VT/hostmix.py")" "65 0 65 2"
W=$(verify_ws hostmix); cp "$VT/hostmix.c" "$W/emulator/emulator.c"; cp "$VT/hostmix_console.txt" "$W/logs/console_1.txt"
chk "verify.py filters host lines itself and reports how many" "$(run_verify "$W" | vj "(d['items'][0]['pass'], d['guest_console']['host_lines_dropped'])")" "(True, 65)"

printf '0.000000 Linux version 4.14.186-t (b@h) #1\n1.200000 mmcblk0: p1 p2 p3\n5.000000 init: first stage\n20.000000 only late lines\n' > "$VT/kernel_merged.log"
printf '20.0 only late lines\n21.5 more late lines\n' > "$VT/kernel_last_only.log"
W=$(verify_ws memory_log)
printf 'S-BOOT # \nFollowing commands are supported\nverify ok\nEFI PART\n' > "$W/logs/console_1.txt"
printf 'Linux version 4.14.186-t (b@h) #1 SMP\0mmcblk%%d: p%%d\0init: first stage\0only late lines\0EFI PART\0' > "$W/bootloader/kernel.img"
chk "a merged memory-dump log supplies the kernel banner, kernel-side partitions and the firmware-string reference" \
    "$(run_verify "$W" --memory-log "$VT/kernel_merged.log" | vj "(d['guest_console']['early_kernel_in_guest_console'], d['guest_console']['memory_log_lines'], d['items'][5]['pass'], d['items'][1]['pass'])")" "(True, 4, True, True)"
chk "the last snapshot alone has no banner" "$(run_verify "$W" --memory-log "$VT/kernel_last_only.log" | vj "d['guest_console']['early_kernel_in_guest_console']")" "False"
cp "$VT/kernel_merged.log" "$W/logs/kernel_1.log"
chk "kernel_<N>.log is read together with console_<N>.txt" "$(run_verify "$W" | vj "d['guest_console']['memory_log_lines']")" "4"
chk "an early_kernel token with a channel column is honoured" \
    "$(printf 'early_kernel\tFirst stage init\tmemory_log\n' > "$W/milestone_tokens.txt"; run_verify "$W" | vj "(d['guest_console']['early_kernel_token'], d['guest_console']['early_kernel_channel'])")" "('First stage init', 'memory_log')"

W=$(verify_ws bound)
printf 'S-BOOT # \nFollowing commands are supported\nverify ok\n' > "$W/logs/console_2.txt"; printf 'ITERATION-ONE-ONLY\n' > "$W/logs/console_1.txt"
chk "--iteration selects that iteration's console; the default is the highest number" \
    "$(run_verify "$W" --iteration 1 | vj "d['inputs']['console'].split('/')[-1]") $(run_verify "$W" | vj "d['inputs']['console'].split('/')[-1]")" "console_1.txt console_2.txt"
mkdir -p "$VT/home/.bootweaver/traces"; printf '[stage-entry 0x40080000 @line 5] x\n' > "$VT/home/.bootweaver/traces/run_2.log"
printf '{"stages":[{"name":"bl2","state":"exec","entry_pc":"0x40080000"}]}\n' > "$W/boot_stages.json"
chk "traces in the home folder are never picked up; --trace and logs/run_<N>.log are" \
    "$(HOME="$VT/home" item_pass "$W" 3)/$(HOME="$VT/home" item_pass "$W" 3 --trace "$VT/home/.bootweaver/traces/run_2.log")/$(cp "$VT/home/.bootweaver/traces/run_2.log" "$W/logs/run_2.log"; item_pass "$W" 3)" "False/True/True"

hdr "firmware-strings check: the console must come from the firmware"

VG=$(verify_ws vcheck)
verdict_of() { run_verify "$VG" | vj "d['verdict']"; }
GOOD_CONSOLE='S-BOOT # \nFollowing commands are supported\nverify ok\n'
printf '%b' "$GOOD_CONSOLE" > "$VG/logs/console_1.txt"
chk "a clean run is VERIFIED with three of three checks" "$(run_verify "$VG" | vj "(d['verdict'], d['checks_passed'], d['checks_total'])")" "('VERIFIED', 3, 3)"
{ printf '%b' "$GOOD_CONSOLE"; for i in $(seq 1 40); do echo "FabricatedKernelBanner$i totally invented output"; done; } > "$VG/logs/console_1.txt"
chk "invented console lines are caught" "$(item_pass "$VG" 1)" "False"
{ printf '%b' "$GOOD_CONSOLE"; for i in $(seq 1 200); do printf '[0: %06d] 0x%08x\n' "$i" "$i"; done; } > "$VG/logs/console_1.txt"
chk "runtime-assembled numbers are not compared" "$(item_pass "$VG" 1)" "True"
printf '%b' "$GOOD_CONSOLE" > "$VG/logs/console_1.txt"
printf 'static const char *p = "Following commands are supported";\n' > "$VG/emulator/emulator.c"
chk "an emulator that prints a console string fails the first check and the verdict" "$(item_pass "$VG" 0)/$(verdict_of)" "False/UNVERIFIED"
rm -f "$VG/emulator/emulator.c"
chk "zero emulator sources is a failure, not a vacuous pass" "$(item_pass "$VG" 0)" "False"

W=$(verify_ws gz)
python3 -c 'import gzip, sys; open(sys.argv[1] + "/storage/Image", "wb").write(gzip.compress(b"\0" * 64 + b"Linux version 4.14.186-gz mounted rootfs\0"))' "$W"
printf 'S-BOOT # \nFollowing commands are supported\nverify ok\nLinux version 4.14.186-gz mounted rootfs\n' > "$W/logs/console_1.txt"
chk "a string inside a gzip-compressed kernel counts as firmware text" "$(item_pass "$W" 1)" "True"
W=$(verify_ws provenance)
printf 'Forged chain partition text appears only there\0' > "$W/storage/prism.img"
printf 'S-BOOT # \nFollowing commands are supported\nverify ok\nForged chain partition text appears only there\n' > "$W/logs/console_1.txt"
chk "a string in a reference image passes" "$(item_pass "$W" 1)" "True"
printf '{"boot":"firmware","prism":"forged"}\n' > "$W/storage/storage_provenance.json"
chk "a partition recorded as forged is excluded from the reference, so the same string fails" \
    "$(run_verify "$W" | vj "(d['items'][1]['pass'], [x['file'] for x in d['items'][1]['detail']['reference']['excluded']])")" "(False, ['prism.img'])"
printf 'S-BOOT # \0Following commands are supported\0verify ok\0Forged chain partition text appears only there\0' > "$W/storage/storage.img"
printf '{"partitions":[{"name":"prism","kind":"firmware"}]}\n' > "$W/storage_layout.json"; printf '{"prism":{"kind":"synthesized"}}\n' > "$W/storage/storage_provenance.json"
chk "the synthesized storage image is not a reference either" "$(item_pass "$W" 1)" "False"

hdr "receive-buffer check: the emulator must not feed itself"

cat > "$VT/rx_ok.c" <<'C'
static void push(S *s, uint8_t c) { s->rx[s->rx_tail] = c; s->rx_tail = (s->rx_tail + 1) % 256; }
static void uart_receive(void *o, const uint8_t *buf, int n) { for (int i = 0; i < n; i++) push(o, buf[i]); }
static int uart_can_receive(void *o) { return 1; }
static void init(S *s) { qemu_chr_fe_set_handlers(&s->chr, uart_can_receive, uart_receive, NULL, NULL, s, NULL, true); }
C
cat > "$VT/rx_timer.c" <<'C'
static void tick(void *o) { S *s = o; s->rx[s->rx_tail++] = 'h'; }
static void init(S *s) { s->t = timer_new_ms(QEMU_CLOCK_VIRTUAL, tick, s); timer_mod(s->t, 5); }
C
cat > "$VT/rx_shared.c" <<'C'
static void push(S *s, uint8_t c) { s->rx[s->rx_tail] = c; }
static void uart_receive(void *o, const uint8_t *buf, int n) { push(o, buf[0]); }
static void tick(void *o) { push(o, 'h'); }
static void init(S *s) { qemu_chr_fe_set_handlers(&s->chr, NULL, uart_receive, NULL, NULL, s, NULL, true);
                         s->t = timer_new_ms(QEMU_CLOCK_VIRTUAL, tick, s); }
C
cat > "$VT/rx_call.c" <<'C'
static void uart_receive(void *o, const uint8_t *buf, int n) { }
static void tick(void *o) { uart_receive(o, "help\n", 5); }
static void init(S *s) { qemu_chr_fe_set_handlers(&s->chr, NULL, uart_receive, NULL, NULL, s, NULL, true);
                         s->t = timer_new_ms(QEMU_CLOCK_VIRTUAL, tick, s); }
C
cat > "$VT/rx_memcpy.c" <<'C'
static void go(S *s) { memcpy(s->rx_buf, "help\n", 5); fifo8_push(&s->rx_fifo, 'x'); }
C
cat > "$VT/rx_seed.c" <<'C'
static void rx_seed(S *s, const char *p) { }
C
cat > "$VT/rx_macro_timer.c" <<'C'
#define RX_PUSH(c) s->rx[s->rx_tail++] = (c)
static void tick(void *o) { RX_PUSH('h'); }
static void init(S *s) { s->t = timer_new_ms(QEMU_CLOCK_VIRTUAL, tick, s); }
C
cat > "$VT/rx_reset.c" <<'C'
static void reset(S *s) { memset(s->rx, 0, sizeof(s->rx)); s->rx[0] = 0; fifo8_reset(&s->rx_fifo); }
C
cat > "$VT/rx_decl.c" <<'C'
static uint8_t rx_buf[16] = {0};
static void a(void) { uint8_t rbr = 0; int rxbyte = 1; (void)rbr; (void)rxbyte; if (s->rx[0] == 5) {} }
C
chk "writes from the chardev callback and helpers only it calls are legitimate" "$(py "receive_kinds('rx_ok.c')")" "[]"
chk "writing the receive buffer from a timer callback is caught" "$(py "receive_kinds('rx_timer.c')")" "['rx_write']"
chk "a helper shared by the callback and a timer is not legitimate" "$(py "receive_kinds('rx_shared.c')")" "['rx_write']"
chk "calling its own receive callback is caught" "$(py "receive_kinds('rx_call.c')")" "['callback_call']"
chk "memcpy and fifo8_push into the receive buffer are caught" "$(py "len(vg.receive_buffer(vg.analyze_files([path('rx_memcpy.c')]))['findings'])")" "2"
chk "a function named rx_seed is caught even when it is only defined" "$(py "receive_kinds('rx_seed.c')")" "['rx_seed']"
chk "a macro that writes the receive buffer is caught from a timer" "$(py "receive_kinds('rx_macro_timer.c')")" "['rx_write']"
chk "declarations, reads, comparisons and clearing the buffer are not input" "$(py "(receive_kinds('rx_decl.c'), receive_kinds('rx_reset.c'))")" "([], [])"
cat > "$VT/rx_token.c" <<'C'
static const char *cmd = "help\n";
static const char *fb = "getvar:version";
static const char *prompt = "type help for the list of commands";
C
chk "the command the host sends, held as a whole literal, is caught" "$(py "[(x['kind'], x['line']) for x in vg.receive_buffer(vg.analyze_files([path('rx_token.c')]), (), 'help')['findings']]")" "[('input_command', 1)]"
chk "a token ending in ':' is a prefix; without a token nothing is reported" \
    "$(py "([x['line'] for x in vg.receive_buffer(vg.analyze_files([path('rx_token.c')]), (), 'getvar:')['findings']], vg.receive_buffer(vg.analyze_files([path('rx_token.c')]))['findings'])")" "([2], [])"
cat > "$VT/h_ok.sh" <<'SH'
mon() { { sleep 0.5; echo "$1"; } | socat - "UNIX-CONNECT:$OUT/m.sock"; }
mon "pmemsave 0x48090000 917504 \"$OUT/ps/ps_$N.bin\""
SH
cat > "$VT/h_bad.sh" <<'SH'
mon() { { sleep 0.5; echo "$1"; } | socat - "UNIX-CONNECT:$OUT/m.sock"; }
mon "pmemsave 0x48090000 917504 \"$OUT/ps.bin\""
mon "sendkey ret"
echo 'chardev-send-break serial0' | socat - UNIX-CONNECT:m.sock
SH
chk "the harness may send pmemsave only; sendkey and chardev-send-break are caught" \
    "$(py "(vg.scan_monitor([path('h_ok.sh')])[0], sorted(x['detail'].split()[2] for x in vg.scan_monitor([path('h_bad.sh')])[0]))")" "([], [\"'chardev-send-break'\", \"'sendkey'\"])"
chk "the plugin's own uart_harness.py sends no monitor command" "$(py "vg.scan_monitor(['$S/run/uart_harness.py'])[0]")" "[]"
W=$(verify_ws harness); cp "$VT/h_bad.sh" "$W/run.sh"
chk "verify.py applies the check to the workspace run script" "$(item_pass "$W" 2)" "False"
cp "$VT/h_ok.sh" "$W/run.sh"; chk "  and passes it with pmemsave only" "$(item_pass "$W" 2)" "True"

printf 'static void rx_seed(S*s,const char*p){}\nstatic void f(void){ qemu_chr_fe_write_all(s->chr,b,1); }\n' > "$VG/emulator/emulator.c"
chk "an emulator filling its own receive buffer fails the third check" "$(item_pass "$VG" 2)" "False"
printf 'static void w(void){ qemu_chr_fe_write_all(&s->chr,&b,1); }\n' > "$VG/emulator/emulator.c"
W=$(verify_ws fastboot)
printf 'x\0fastboot: processing commands\0' > "$W/bootloader/fw.bin"; printf 'fastboot: processing commands\n' > "$W/logs/console_1.txt"
printf 'const char *c = "getvar:version";\n' > "$W/emulator/emulator.c"
chk "on a fastboot surface an emulator that holds the command it should receive fails" "$(item_pass "$W" 2 --surface fastboot --input-token getvar:)" "False"
printf 'static void f(void){}\n' > "$W/emulator/emulator.c"
chk "  and passes when the command comes from outside" "$(item_pass "$W" 2 --surface fastboot --input-token getvar:)" "True"

hdr "verification-bypass report"

cat > "$VT/mkgpt.py" <<'PY'
import binascii, hashlib, struct, sys
wd, bs = sys.argv[1], 4096
parts = [("boot", bytes((i * 7 + 3) & 0xFF for i in range(8192))),
         ("vbmeta", (b"AVB0" + bytes((i * 13 + 5) & 0xFF for i in range(3000))).ljust(4096, b"\0")),
         ("param", bytes(4096)),
         ("prism", (b"forged chain vbmeta" + bytes(range(1, 200))).ljust(4096 - 64, b"\0") + b"AVBf" + bytes(60))]
entries = bytearray(128 * 128)
lba = 2 + 4
layout = []
for i, (name, data) in enumerate(parts):
    n = max(1, (len(data) + bs - 1) // bs)
    off = i * 128
    entries[off:off + 16] = b"\xa2\xa0\xd0\xeb\xe5\xb9\x33\x44\x87\xc0\x68\xb6\xb7\x26\x99\xc7"
    entries[off + 16:off + 32] = hashlib.sha256(name.encode()).digest()[:16]
    struct.pack_into("<QQQ", entries, off + 32, lba, lba + n - 1, 0)
    encoded = name.encode("utf-16-le"); entries[off + 56:off + 56 + len(encoded)] = encoded
    layout.append((lba, data)); lba += n
total = lba + 4 + 1
img = bytearray(total * bs)
img[510:512] = b"\x55\xaa"
header = bytearray(92); header[0:8] = b"EFI PART"
struct.pack_into("<III", header, 8, 0x00010000, 92, 0)
struct.pack_into("<QQQQ", header, 24, 1, total - 1, 6, lba - 1)
struct.pack_into("<QIII", header, 72, 2, 128, 128, binascii.crc32(bytes(entries)) & 0xFFFFFFFF)
struct.pack_into("<I", header, 16, binascii.crc32(bytes(header)) & 0xFFFFFFFF)
img[bs:bs + 92] = header
img[2 * bs:2 * bs + len(entries)] = entries
for start, data in layout:
    img[start * bs:start * bs + len(data)] = data
open(wd + "/storage/storage.img", "wb").write(bytes(img))
PY
W=$(verify_ws bypass)
cat > "$W/emulator/bypass_records.md" <<'MD'
### #1 DXCC stub
- Target: avb_safe_memcmp
- Reason: the digest comparison in LK depends on the hardware SHA
- Method: movs r0,#0; bx lr
- Side effects: every AVB comparison comes out equal
- Meta: kind=P; mark=F,L; scope=A; derivation=semi

### #2 thermal sensor
- Target: LVTS
- Reason: hardware that is not there
- Method: fixed value
- Side effects: temperature-dependent branches are not verified
- Meta: kind=V; mark=; scope=B; derivation=auto

### #3 mark F
- Target: the boot path
- Reason: skips the failure screen
- Method: branch inverted
- Side effects: the failure screen does not appear
- Meta: kind=P; mark=F; scope=C; derivation=manual
MD
python3 "$VT/mkgpt.py" "$W"
printf '{"prism":"forged","param":"synthesized","vbmeta":"modified","boot":"firmware"}\n' > "$W/storage/storage_provenance.json"
printf 'S-BOOT # \nFollowing commands are supported\nverify ok\nsbc_en = 0\n' > "$W/logs/console_1.txt"
printf 'sbc_en = 0\0' >> "$W/bootloader/fw.bin"
printf '# derived status tokens\nsbc_en\n' > "$W/status_tokens.txt"
J=$(run_verify "$W")
chk "ledger signals: mark F and verification words count once per record" \
    "$(echo "$J" | vj "[(s['count'], [x['id'] for x in s['items']]) for s in d['verify_bypass']['signals'] if s['id']=='ledger'][0]")" "(2, ['1', '3'])"
chk "forged and modified partitions are reported, with the forged footer verified on the storage" \
    "$(echo "$J" | vj "[(s['id'], s['count']) for s in d['verify_bypass']['signals'] if s['id'] in ('forged_storage','modified_images')]")/$(echo "$J" | vj "[x for s in d['verify_bypass']['signals'] if s['id']=='forged_storage' for x in s['items']]")" "[('forged_storage', 1), ('modified_images', 1)]/[{'partition': 'prism', 'avb_footer': True}]"
chk "the firmware's own status token comes from the derived file" "$(echo "$J" | vj "[x['token'] for s in d['verify_bypass']['signals'] if s['id']=='firmware_status' for x in s['items']]")" "['sbc_en']"
mv "$W/status_tokens.txt" "$W/status_tokens.off"
chk "without derived tokens nothing is searched and the report says so" \
    "$(run_verify "$W" | vj "[(s['count'], 'status_tokens.txt' in s['label']) for s in d['verify_bypass']['signals'] if s['id']=='firmware_status']")" "[(0, True)]"
mv "$W/status_tokens.off" "$W/status_tokens.txt"
chk "an unrun negative test is 'not proven', not a count" "$(echo "$J" | vj "(d['verify_bypass']['unproven'], [s['count'] for s in d['verify_bypass']['signals'] if s['id']=='negative_test'])")" "(True, [0])"
chk "the verdict phrase carries the count and reached_bypassed" \
    "$(echo "$J" | vj "(d['verdict'], d['verify_bypass']['count'], d['verdict_label'])")" "('VERIFIED', 5, 'VERIFIED (provenance checks passed) · 5 verification bypasses · verify_ok: reached_bypassed')"
printf 'S-BOOT # \nFollowing commands are supported\nverify ok\nsbc_en = 0\n' > "$VT/neg_same.txt"
printf 'S-BOOT # \nverify failed: hash mismatch in vbmeta\nFollowing commands are supported\nsbc_en = 0\n' > "$VT/neg_rejected.txt"
chk "a corrupted storage image that behaves the same is one more bypass" \
    "$(run_verify "$W" --negative-console "$VT/neg_same.txt" | vj "(d['verify_bypass']['count'], d['items'][4]['pass'], d['verify_bypass']['negative_test']['rejected'])")" "(6, False, False)"
chk "a corrupted storage image that is rejected adds nothing" \
    "$(run_verify "$W" --negative-console "$VT/neg_rejected.txt" | vj "(d['verify_bypass']['count'], d['items'][4]['pass'], d['verify_bypass']['negative_test']['rejected'])")" "(5, True, True)"
W=$(verify_ws nobypass)
chk "with no bypass signal the wording stays 'provenance checks passed'" "$(run_verify "$W" | vj "(d['verdict_label'], d['verify_bypass']['count'], d['verify_bypass']['status'])")" "('provenance checks passed', 0, 'none')"
printf '### #7 hash compare result changed\n- Target: signature compare function\n- Reason: no hash engine\n- Method: result fixed at 0\n- Side effects: s\n\n### #8 timer\n- Target: timer\n- Reason: stalls\n- Method: fixed value\n- Side effects: not verified\n' > "$VT/word_ledger.md"
chk "a record without a meta line is still counted by its words (hash, signature) but not by its Side effects field" \
    "$(run_verify "$W" --bypass-ledger "$VT/word_ledger.md" | vj "[(x['id'], x['why']) for s in d['verify_bypass']['signals'] if s['id']=='ledger' for x in s['items']]")" "[('7', \"'hash' in the heading, Target, Reason or Method\")]"
printf '### #7 hash\n- Target: digest compare\n- Reason: r\n- Method: m\n- Side effects: s\n- Meta: kind=P; mark=F; scope=A; derivation=semi\n' > "$W/emulator/bypass_records.md"
chk "a hash bypass without a hash_engine row is reported as unbacked" \
    "$(run_verify "$W" | vj "(lambda h: (h['row'], h['status'], [n['id'] for n in h['needed_by']], h['unbacked']))(d['verify_bypass']['hash_engine'])")" "(False, 'no_static', ['7'], ['7'])"
printf '# STATIC\n| hash_engine | hardware | SMC fid 0xc2000100, function 0x2375e8 |\n' > "$W/ANALYSIS.md"
chk "  and as backed once the row exists, without changing the bypass count" \
    "$(run_verify "$W" | vj "(lambda h: (h['row'], h['value'], h['unbacked']))(d['verify_bypass']['hash_engine'])")" "(True, 'hardware', [])"

hdr "address-window table (reference metric)"

H10='| base | size | name | source | model | phase | kind | evidence | bypass | security_effect |
|---|---|---|---|---|---|---|---|---|---|'
W=$(verify_ws awin_plain)
chk "an emulator that is not mixed-architecture skips the table" "$(run_verify "$W" | vj "(d['address_windows']['applicable'], len(d['items']))")" "(False, 7)"
BASE_VERDICT=$(run_verify "$W" | vj "(d['verdict'], d['checks_passed'], d['checks_total'])")
W=$(verify_ws awin_mixed)
printf 'static void handoff_tick(void *o){ }\nstatic void w(void){ qemu_chr_fe_write_all(&s->chr,&b,1); }\n' > "$W/emulator/emulator.c"
J=$(run_verify "$W")
chk "a mixed emulator without ANALYSIS.md reports the table as missing and the verdict is unchanged" \
    "$(echo "$J" | vj "(d['address_windows']['status'], d['items'][7]['pass'], d['verdict'], d['checks_total'])")" "('missing', False, 'VERIFIED', 3)"
awin() { printf '# STATIC\n\n## Address windows\n\n%s\n%s\n' "$H10" "$1" > "$W/ANALYSIS.md"; run_verify "$W"; }
J=$(awin '| 0x1000 | 0x1000 | a | dtb | shadow | both | M | function 0x10 | | false |
| 0x2000 | 0x1000 | b | observed | dedicated | both | V | log line | #3 | |
| 0x3000 | 0x1000 | c | assumed | stub | boot | V | none | #4 | true |')
chk "a ten-column table is present; a window with an empty security_effect makes the metric fail" \
    "$(echo "$J" | vj "(lambda a: (a['status'], a['windows'], a['security_effect_empty'], a['security_effect_true'], a['missing_columns']))(d['address_windows'])")/$(echo "$J" | vj "(d['items'][7]['pass'], d['verdict'], d['checks_total'])")" "('present', 3, 1, 1, [])/(False, 'VERIFIED', 3)"
chk "undetermined, unknown, TBD and n/a count as empty; false and true do not" \
    "$(awin '| 0x1 | 0x1000 | a | dtb | shadow | both | M | x | | undetermined |
| 0x2 | 0x1000 | a | dtb | shadow | both | M | x | | TBD |
| 0x3 | 0x1000 | a | dtb | shadow | both | M | x | | n/a |
| 0x4 | 0x1000 | a | dtb | shadow | both | M | x | | false |
| 0x5 | 0x1000 | a | dtb | shadow | both | M | x | | true |' | vj "(lambda a: (a['windows'], a['security_effect_empty'], a['security_effect_true']))(d['address_windows'])")" "(5, 3, 1)"
chk "a fully filled table passes the metric" "$(awin '| 0x1000 | 0x1000 | a | dtb | shadow | both | M | function 0x10 | | false |' | vj "(d['items'][7]['pass'], d['address_windows']['security_effect_empty'])")" "(True, 0)"
printf '# STATIC\n\n## Address windows\n\n| base | size | name | source | model | phase | kind | evidence | bypass |\n|---|---|---|---|---|---|---|---|---|\n| 0x1000 | 0x1000 | a | dtb | shadow | both | M | x | |\n' > "$W/ANALYSIS.md"
chk "a table missing the security_effect column is reported as incomplete" \
    "$(run_verify "$W" | vj "(d['address_windows']['status'], d['address_windows']['missing_columns'], d['items'][7]['pass'])")" "('columns_incomplete', ['security_effect'], False)"
printf '# STATIC\n\n```\n## Address windows\n%s\n| 0x1000 | 0x1000 | a | dtb | shadow | both | M | x | | false |\n```\n' "$H10" > "$W/ANALYSIS.md"
chk "a table inside a code fence is not read" "$(run_verify "$W" | vj "d['address_windows']['status']")" "missing"
chk "the verdict and check count do not depend on the table" "$(rm -f "$W/ANALYSIS.md"; run_verify "$W" | vj "(d['verdict'], d['checks_passed'], d['checks_total'])")" "$BASE_VERDICT"

hdr "evidence preparation and the negative storage image"

PW="$VT/prep"; mkdir -p "$PW/storage" "$PW/logs" "$PW/emulator" "$PW/bootloader"
python3 - "$PW" <<'PY'
import gzip, struct, sys
wd = sys.argv[1]
kernel = b"\0" * 64 + b"Linux version 4.14.186-prep (builder) #1 SMP\0" + b"mmcblk%d: p%d\0" + b"\0" * 100
def newc(name, data, ino):
    nm = name.encode() + b"\0"
    hdr = b"070701" + b"".join(b"%08X" % v for v in (ino, 0o100644, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(nm), 0))
    out = hdr + nm
    out += b"\0" * ((4 - len(out) % 4) % 4) + data
    return out + b"\0" * ((4 - len(out) % 4) % 4)
cpio = newc("init", b"#!/system/bin/sh\n", 1) + newc("etc/fstab", b"system /system ext4 ro\n", 2) + newc("TRAILER!!!", b"", 0)
gk, gr = gzip.compress(kernel), gzip.compress(cpio)
page = 4096
hdr = bytearray(page)
hdr[0:8] = b"ANDROID!"
struct.pack_into("<I", hdr, 8, len(gk)); struct.pack_into("<I", hdr, 16, len(gr)); struct.pack_into("<I", hdr, 36, page)
pad = lambda b: b + b"\0" * ((-len(b)) % page)
open(wd + "/storage/boot.img", "wb").write(bytes(hdr) + pad(gk) + pad(gr))
big = bytearray(3 * 1024 * 1024)
mark = b"SEAM-CROSSING-STRING-THAT-MUST-STAY-WHOLE"
at = 1024 * 1024 - 20
big[at:at + len(mark)] = mark
open(wd + "/big.bin", "wb").write(bytes(big))
PY
printf '1791179918.17 qemu-system-aarch64: info: x\r\nS-BOOT # hello\r\n\rLinux version 4.14.186-prep ok\n[ 1.0] calling foo+0x10/0x20 @ 1\n[ 2.0] value 0xdeadbeef ok\nDBGC marker\n: [0x1234] = 0x55\n' > "$PW/logs/console_1.txt"
printf '{"prism":"forged"}\n' > "$PW/storage/storage_provenance.json"
mkdir -p "$PW/tree"; printf 'tree file text\n' > "$PW/tree/a.txt"; printf 'forged text\n' > "$PW/tree/prism.img"
J=$(python3 "$S/verify/prepare_evidence.py" "$PW" --flatten "$PW/big.bin" "$PW/tree" --piece-mb 1 --overlap-kb 4 2>/dev/null)
chk "a gzip kernel in boot.img is decompressed so its banner becomes visible" \
    "$(echo "$J" | vj "(d['boot']['kernel']['compressed'], d['boot']['kernel']['bytes_out'] > d['boot']['kernel']['bytes_in'])")/$(grep -c 'Linux version 4.14.186-prep' "$PW/verify_ref/kernel_Image.img")" "('gzip', True)/1"
chk "the ramdisk is unpacked and its entries counted" "$(echo "$J" | vj "(d['boot']['ramdisk']['compressed'], d['boot']['ramdisk']['entries'])")" "('gzip', 2)"
chk "a large file is split into overlapping pieces, so a string on a seam stays whole in one piece" \
    "$(echo "$J" | vj "len(d['flatten']['pieces']) >= 3")/$(grep -l 'SEAM-CROSSING-STRING-THAT-MUST-STAY-WHOLE' "$PW"/verify_ref/flat_*.bin | wc -l | tr -d ' ')" "True/1"
chk "a forged partition is excluded from flattening" "$(echo "$J" | vj "[x['file'].split('/')[-1] for x in d['flatten']['excluded']]")" "['prism.img']"
chk "the console keeps the raw guest text and drops only host lines; the normalized copy has fewer lines" \
    "$(echo "$J" | vj "(d['console']['lines_raw'], d['console']['lines_normalized'], d['console']['host_lines_dropped'])")/$(grep -c '^Linux version 4.14.186-prep ok' "$PW/logs/guest_console_1.raw.txt")/$(grep -c 0xdeadbeef "$PW/logs/guest_console_1.norm.txt")" "(6, 3, 1)/1/0"
cp "$VT/tx1.c" "$PW/emulator/emulator.c"
printf '### #1 x\n- Target: t\n- Reason: r\n- Method: m\n- Side effects: s\n' > "$PW/emulator/bypass_records.md"
printf 'S-BOOT # hello\0value ok\0' > "$PW/bootloader/fw.bin"
chk "verify.py compares the normalized console against firmware text" "$(run_verify "$PW" --iteration 1 | vj "(d['items'][1]['detail']['reference']['console'], d['items'][1]['pass'])")" "('guest_console_1.norm.txt', True)"
rm -rf "$PW/verify_ref"
chk "  and fails without the preparation step, since the kernel text is compressed" "$(item_pass "$PW" 1 --iteration 1)" "False"

NW="$VT/neg"; mkdir -p "$NW/storage"; python3 "$VT/mkgpt.py" "$NW"
SHA0=$(shasum -a 256 "$NW/storage/storage.img" | awk '{print $1}')
J=$(python3 "$S/verify/make_negative_image.py" "$NW")
python3 - "$NW/storage/storage.img" "$NW/storage/storage_negative.img" "$J" > "$VT/diffcount.txt" <<'PY'
import json, sys
a = open(sys.argv[1], "rb").read(); b = open(sys.argv[2], "rb").read(); d = json.loads(sys.argv[3])
diff = [i for i in range(len(a)) if a[i] != b[i]]
print(len(a) == len(b), len(diff), diff == [d["offset_abs"]], d["partition_start"] <= diff[0] < d["partition_start"] + d["partition_size"], a[diff[0]] ^ b[diff[0]])
PY
chk "the negative copy differs from the original in exactly one bit of the vbmeta partition" "$(cat "$VT/diffcount.txt")" "True 1 True True 1"
chk "  the original is untouched and the tool says so" "$(shasum -a 256 "$NW/storage/storage.img" | awk '{print $1}' | sed "s/^$SHA0\$/same/")/$(echo "$J" | vj "(d['partition'], d['located_by'], d['original_unchanged'])")" "same/('vbmeta', 'GPT', True)"
chk "an unknown partition fails with exit 1 and lists the candidates" \
    "$(python3 "$S/verify/make_negative_image.py" "$NW" --partition nosuch > "$VT/neg.json" 2>/dev/null; echo $?) $(jget "$VT/neg.json" ok)" "1 False"
chk "an all-zero partition and an output equal to the original are refused" \
    "$(python3 "$S/verify/make_negative_image.py" "$NW" --partition param >/dev/null 2>&1; echo $?)$(python3 "$S/verify/make_negative_image.py" "$NW" --out "$NW/storage/storage.img" >/dev/null 2>&1; echo $?)" "11"

hdr "verify.py command line"

W=$(verify_ws cli)
chk "the JSON keys of the report are stable" \
    "$(run_verify "$W" | vj "sorted(k for k in ('items','checks_passed','checks_total','reference_passed','verdict','verdict_label','inputs','note','flow') if k in d)")" \
    "['checks_passed', 'checks_total', 'flow', 'inputs', 'items', 'note', 'reference_passed', 'verdict', 'verdict_label']"
chk "provenance_report.json is written" "$([ -s "$W/provenance_report.json" ] && echo yes)" "yes"
chk "the removed --track and --bl3 options are refused (exit 2), a missing --container is exit 1" \
    "$(python3 "$VERIFY" "$W" --track 1 >/dev/null 2>&1; echo $?)$(python3 "$VERIFY" "$W" --bl3 x >/dev/null 2>&1; echo $?)$(python3 "$VERIFY" "$W" --target early-kernel >/dev/null 2>&1; echo $?)" "221"
printf 'invented words appear nowhere inside firmware images\nsecond invented fixture sentence here\n' > "$W/logs/console_1.txt"
chk "the failing message names another UART-sharing component, not a vendor" \
    "$(run_verify "$W" | vj "(d['items'][1]['pass'], 'another firmware component sharing the UART is missing from unpacked/' in d['items'][1]['evidence'])")" "(False, True)"

rm -rf "$VT"
parts_finish
