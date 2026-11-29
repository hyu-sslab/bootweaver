#!/usr/bin/env bash
# Boot-stage derivation (boot_stages.py: arm32/arm64 maps, anchors, --detect-arch), the boot-image fallback parser
# and staging script (extract_boot_assets.sh) and the family-dependent carve check (disassemble.py).
# Every image is synthesized here; addresses and offsets deliberately differ from any real device.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

SMA="$ROOT/boot_stages_part"; rm -rf "$SMA"; mkdir -p "$SMA"

hdr "boot stages: synthetic images"
python3 - "$SMA" <<'PYGEN'
import os, random, struct, sys
out = sys.argv[1]
LK_BASE = 0x80c00000
PL_LOAD, PL_GFH, PL_JUMP = 0x00101c10, 0x400, 0x80
LK_HDR, PL_HDR = 0x300, 0x400

def w32(buf, off, v): struct.pack_into("<I", buf, off, v & 0xFFFFFFFF)
def b_(src, dst): return 0xEA000000 | (((dst - (src + 8)) // 4) & 0xFFFFFF)
def ldr_(rd, src, lit):
    d = lit - (src + 8)
    return (0xE59F0000 if d >= 0 else 0xE51F0000) | (rd << 12) | abs(d)

def mtk_header(psize):
    h = bytearray(b"\xff" * LK_HDR)
    struct.pack_into("<II", h, 0, 0x58881688, psize)
    h[8:40] = b"lk".ljust(32, b"\0")
    struct.pack_into("<II", h, 0x28, 0xffffffff, 0xffffffff)
    struct.pack_into("<III", h, 0x30, 0x58891689, LK_HDR, 1)
    return bytes(h)

def gfh(load, jump, file_len=0x100):
    g = bytearray(0x38)
    g[0:4] = b"MMM\x01"
    struct.pack_into("<HH", g, 4, 0x38, 0)
    g[8:20] = b"FILE_INFO\0\0\0"
    struct.pack_into("<I", g, 0x14, 1)
    struct.pack_into("<HBB", g, 0x18, 1, 5, 5)
    struct.pack_into("<IIIIII", g, 0x1c, load, file_len, 0x80000, jump, 0x20, jump)
    struct.pack_into("<I", g, 0x34, 0xc2600001)
    return bytes(g)

def lk_payload(base, N=0x6000, stub=True, ptr_skew=0, gfh_load=None, nstr=24, nfun=16):
    p = bytearray(N)
    for i in range(8):
        w32(p, 4 * i, b_(4 * i, 0x100 + 8 * i))
        w32(p, 0x100 + 8 * i, b_(0x100 + 8 * i, 0x100 + 8 * i))
    if stub:                                   # mov r0,pc; sub r0,r0,#0x48; ldr r1,[pc,..]; cmp; beq ...
        code = [0xE1A0000F, 0xE2400048, ldr_(1, 0x48, 0x74), 0xE1500001,
                0x0A000000 | (((0x80 - (0x50 + 8)) // 4) & 0xFFFFFF),
                ldr_(2, 0x54, 0x78), 0xE4903004, 0xE4813004, 0xE1510002,
                0x1A000000 | (((0x58 - (0x64 + 8)) // 4) & 0xFFFFFF),
                ldr_(0, 0x68, 0x7c), 0xE12FFF10]
        for k, c in enumerate(code):
            w32(p, 0x40 + 4 * k, c)
        w32(p, 0x74, base)
        w32(p, 0x78, base + N - 0x40)
        w32(p, 0x7c, base + 0x80)
    rnd = random.Random(7)
    stroff, pos = [], 0x1000
    for i in range(nstr):
        s = ("Little Kernel boot %02d: fastboot mode %s" % (i, "ready" * (1 + rnd.randrange(3)))).encode()
        p[pos:pos + len(s)] = s
        stroff.append(pos); pos += len(s) + 1
    funcs, pos = [], 0x2000
    for j in range(nfun):                      # irregular function spacing: with regular spacing a wrong base would land on another function
        funcs.append(pos); pos += 0x30 + 4 * rnd.randrange(0, 9)
    for j in range(nfun):                      # push {r4,lr}; ldr; ldr; pop {r4,pc}; two literals
        f = funcs[j]
        w32(p, f, 0xE92D4010)
        w32(p, f + 4, ldr_(0, f + 4, f + 0x20))
        w32(p, f + 8, ldr_(1, f + 8, f + 0x24))
        w32(p, f + 12, 0xE8BD8010)
        w32(p, f + 0x20, base + stroff[j % nstr] + ptr_skew)
        w32(p, f + 0x24, base + funcs[(j + 1) % nfun] + ptr_skew)
    if gfh_load is not None:                   # a GFH inside the payload claiming another load base
        p[0x1c00:0x1c00 + 0x38] = gfh(gfh_load, 0x40)
    return bytes(p)

def lk_image(base, size_skew=0, **kw):
    p = lk_payload(base, **kw)
    return mtk_header(len(p) + size_skew) + p + b"\xff" * 0x1000

def pl_image(load, ptr_shift=0, size=0x8000):
    pay = bytearray(size)
    pay[0:8] = b"BRLYT\0\0\0"
    struct.pack_into("<II", pay, 8, 1, 0x800)
    pay[PL_GFH:PL_GFH + 0x38] = gfh(load, PL_JUMP)
    entry = PL_GFH + PL_JUMP
    crt0 = entry + 0x20
    w32(pay, entry + 4, b_(entry + 4, crt0))
    for k, c in enumerate([0xE10F0000, 0xE3C0001F, 0xE38000D3, 0xE129F000, 0xE51FF004]):
        w32(pay, crt0 + 4 * k, c)              # mrs/bic/orr/msr cpsr; ldr pc,[pc,#-4]
    func, base = PL_GFH + 0x400, load - PL_GFH
    w32(pay, crt0 + 20, (base + func + ptr_shift) | 1)
    for o in range(func - 8, func + 0x40, 2):
        pay[o:o + 2] = b"\x00\xbf"             # nop
    pay[func:func + 2] = b"\xf0\xb5"           # push {r4-r7, lr}
    hdr = bytearray(b"\xff" * PL_HDR)
    hdr[0:12] = b"EMMC_BOOT\0\0\0"
    struct.pack_into("<II", hdr, 0xc, 1, PL_HDR)
    return bytes(hdr) + bytes(pay) + b"\xff" * 0x1000

def put(name, data):
    open(os.path.join(out, name), "wb").write(data)

put("lk_ok.bin", lk_image(LK_BASE))
put("lk_size.bin", lk_image(LK_BASE, size_skew=0x1000))
put("lk_skew.bin", lk_image(LK_BASE, ptr_skew=4))
put("lk_nostub.bin", lk_image(LK_BASE, stub=False))
put("lk_gfh.bin", lk_image(LK_BASE, gfh_load=LK_BASE + 0x2000 + 0x1c00))
_noext = bytearray(lk_image(LK_BASE)); struct.pack_into("<I", _noext, 0x30, 0)
put("lk_noext.bin", bytes(_noext))
put("pl_ok.bin", pl_image(PL_LOAD))
put("pl_v1.bin", pl_image(PL_LOAD, ptr_shift=PL_GFH))
rnd = random.Random(3)
put("noentry.bin", struct.pack("<I", 0x58881688) + bytes(rnd.randrange(256) for _ in range(0x4000)))

def stub64():
    return (struct.pack("<I", 0x14000001) + struct.pack("<I", 0x10000000) +
            struct.pack("<I", 0xD5384241) + struct.pack("<I", 0xD51EC000))
def plain(n, seed):
    r = random.Random(seed); b = bytearray()
    toks = [b"Pass: Loading EPBL\x00", b"DMC\x00", b"Samsung S-Boot 4.0\x00"]
    while len(b) < n:
        b += r.choice(toks) if r.random() < 0.25 else struct.pack("<I", 0xA9BF7BFD)
    return bytes(b[:n])
def cipher(n, seed):
    r = random.Random(seed); return bytes(r.randrange(256) for _ in range(n))
put("a64_fake.bin", stub64() + plain(0x5000 - 16, 1) + cipher(0xe800 - 0x5000, 2)
    + stub64() + plain(0x30000 - 0xe800 - 16, 3))
body = bytearray(stub64() + plain(0x4000 - 16, 5))
for k in range(16):
    struct.pack_into("<Q", body, 0x1000 + 8 * k, 0x80000000 + 0x100 * k)
struct.pack_into("<Q", body, 0x1000 + 8 * 16, 0x80000000 + 0x4000)
put("a64_anchor.bin", bytes(body) + bytes(0x4000))

put("lk_vtonly.bin", lk_image(LK_BASE, stub=False, nfun=0))
mixed = bytearray(lk_image(LK_BASE, stub=False))
mixed[LK_HDR + 0x3000:LK_HDR + 0x3000 + 16] = stub64()
put("lk_with_a64stub.bin", bytes(mixed))
a64body = bytearray(lk_image(LK_BASE, stub=False, nfun=0))
for o in range(LK_HDR + 0x400, LK_HDR + 0x4000, 4):
    struct.pack_into("<I", a64body, o, 0xA9BF7BFD)
put("lk_a64body.bin", bytes(a64body))
badentry = bytearray(pl_image(PL_LOAD))
badentry[0x880:0x8c0] = bytes(0x40)
put("pl_badentry.bin", bytes(badentry))
put("a64_stubonly.bin", stub64() + bytes(0x1000))
put("a64_nostub.bin", struct.pack("<I", 0xA9BF7BFD) * 0x1000 + struct.pack("<I", 0xD65F03C0) * 0x100)
rnd = random.Random(5)
put("rand64k.bin", bytes(rnd.randrange(256) for _ in range(0x10000)))
put("empty.bin", b"")
put("tiny.bin", b"\x01\x02\x03\x04" * 4)
PYGEN

chk "synthetic images were generated" "$([ -s "$SMA/lk_ok.bin" ] && [ -s "$SMA/pl_ok.bin" ] && echo yes)" "yes"

sm32_run() {   # <image> <output json> [extra args...] -> exit code
  local img="$1" js="$2"; shift 2
  python3 "$S/analysis/boot_stages.py" "$img" --out "$js" --quiet "$@" >/dev/null 2>&1
  echo $?
}

hdr "boot stages: LK-shaped image, converging anchors give cross_checked"
chk "exit code 0 (the map was written)" "$(sm32_run "$SMA/lk_ok.bin" "$SMA/lk_ok.json" --arch arm32)" "0"
SM_L="$SMA/lk_ok.json"
chk "schema v2" "$(jeval "$SM_L" 'd["schema_version"]')" "2"
chk "the top-level arch keeps the v1 vocabulary" "$(jeval "$SM_L" 'd["arch"]')" "arm32"
chk "stage arch" "$(jeval "$SM_L" 'd["stages"][0]["arch"]')" "aarch32"
chk "state exec" "$(jeval "$SM_L" 'd["stages"][0]["state"]')" "exec"
chk "confidence cross_checked" "$(jeval "$SM_L" 'd["stages"][0]["confidence"]')" "cross_checked"
chk "the load base is derived, not read from the header (0x80c00000)" "$(jeval "$SM_L" 'd["stages"][0]["base"]["load_base_hex"]')" "0x80c00000"
chk "file_range starts at the payload" "$(jeval "$SM_L" 'd["stages"][0]["file_range"][0]')" "768"
chk "the entry file offset is the vector table at the payload start" "$(jeval "$SM_L" 'd["stages"][0]["entry_pc_file_offset"]')" "768"
chk "entry_pc is an absolute lowercase hex address" "$(jeval "$SM_L" 'd["stages"][0]["entry_pc"]')" "0x80c00000"
chk "entry kind" "$(jeval "$SM_L" 'd["stages"][0]["entry_kind"]')" "vector_table"
chk "entered_by (first stage of the container)" "$(jeval "$SM_L" 'd["stages"][0]["entered_by"]')" "reset"
chk "three anchors are recorded" \
    "$(jeval "$SM_L" '",".join(d["stages"][0]["anchors"])')" \
    "self_relocation_literal,copy_end_minus_header_size,literal_pool_landing"
chk "container format" "$(jeval "$SM_L" 'd["stages"][0]["container"]["format"]')" "mtk_image"
chk "container payload offset (header-size field of the extended header)" "$(jeval "$SM_L" 'd["stages"][0]["container"]["payload_offset"]')" "768"
chk "entry_pc = base + (entry offset - file_range start), the formula verify.py item 4 expects" \
    "$(jeval "$SM_L" 'hex(d["stages"][0]["base"]["load_base"] + (d["stages"][0]["entry_pc_file_offset"] - d["stages"][0]["file_range"][0])) == d["stages"][0]["entry_pc"]')" "True"

chk "--origin storage --partition: exit code" \
    "$(sm32_run "$SMA/lk_ok.bin" "$SMA/lk_med.json" --arch arm32 --origin storage --partition lk)" "0"
chk "  origin" "$(jeval "$SMA/lk_med.json" 'd["stages"][0]["origin"]')" "storage"
chk "  partition" "$(jeval "$SMA/lk_med.json" 'd["stages"][0]["partition"]')" "lk"
chk "  entered_by (a previous stage branches)" "$(jeval "$SMA/lk_med.json" 'd["stages"][0]["entered_by"]')" "branch"

hdr "boot stages: preloader-shaped image, GFH inside the payload, entry declared by the GFH"
chk "exit code 0" "$(sm32_run "$SMA/pl_ok.bin" "$SMA/pl_ok.json" --arch arm32)" "0"
SM_P="$SMA/pl_ok.json"
chk "container format" "$(jeval "$SM_P" 'd["stages"][0]["container"]["format"]')" "emmc_boot"
chk "container payload offset (confirmed by BRLYT)" "$(jeval "$SM_P" 'd["stages"][0]["container"]["payload_offset"]')" "1024"
chk "confidence cross_checked" "$(jeval "$SM_P" 'd["stages"][0]["confidence"]')" "cross_checked"
chk "load base = GFH load address - GFH position in the payload (0x101c10 - 0x400)" \
    "$(jeval "$SM_P" 'd["stages"][0]["base"]["load_base_hex"]')" "0x101810"
chk "the container record holds the GFH position (payload + 0x400)" "$(jeval "$SM_P" 'd["stages"][0]["container"]["gfh"]["payload_offset"]')" "1024"
chk "anchors: GFH and literal pool" "$(jeval "$SM_P" '",".join(d["stages"][0]["anchors"])')" "gfh_load_addr,literal_pool_landing"
chk "entry kind" "$(jeval "$SM_P" 'd["stages"][0]["entry_kind"]')" "gfh_jump"
chk "entry PC = GFH load address + jump offset, first instruction after one skipped zero word" \
    "$(jeval "$SM_P" 'd["stages"][0]["entry_pc"]')" "0x101c94"
chk "the PC declared by the GFH is kept separately" "$(jeval "$SM_P" 'd["entry_stubs"][0]["declared_pc"]')" "0x101c90"
chk "entry ISA" "$(jeval "$SM_P" 'd["stages"][0]["entry_isa"]')" "arm"
chk "entry_pc = base + (entry offset - file_range start)" \
    "$(jeval "$SM_P" 'hex(d["stages"][0]["base"]["load_base"] + (d["stages"][0]["entry_pc_file_offset"] - d["stages"][0]["file_range"][0])) == d["stages"][0]["entry_pc"]')" "True"

hdr "boot stages: anchors that do not converge give unconfirmed, with candidates only and no runnable stage"
sm32_unconfirmed() {   # <description> <image> <json>
  local desc="$1" img="$2" js="$3"
  chk "$desc: exit code 0 (the map was written)" "$(sm32_run "$img" "$js" --arch arm32)" "0"
  chk "  state is not exec" "$(jeval "$js" 'd["stages"][0]["state"]')" "unconfirmed"
  chk "  confidence unconfirmed" "$(jeval "$js" 'd["stages"][0]["confidence"]')" "unconfirmed"
  chk "  load_base is not asserted" "$(jeval "$js" 'd["stages"][0]["base"]["load_base"]')" "None"
  chk "  entry_pc is empty too" "$(jeval "$js" 'd["stages"][0]["entry_pc"]')" "None"
  chk "  no runnable stage (consumers filter state==exec)" \
      "$(jeval "$js" 'sum(1 for s in d["stages"] if s["state"]=="exec")')" "0"
}
sm32_unconfirmed "header payload size and copy end disagree (anchor (a) void, pool only)" "$SMA/lk_size.bin" "$SMA/lk_size.json"
sm32_unconfirmed "the stub is right but the pool pointer does not land (one anchor only)" "$SMA/lk_skew.bin" "$SMA/lk_skew.json"
sm32_unconfirmed "no declared anchor (no stub, no GFH; the pool alone yields no candidate)" "$SMA/lk_nostub.bin" "$SMA/lk_nostub.json"
sm32_unconfirmed "anchors point at different values (stub + pool vs GFH in the payload)" "$SMA/lk_gfh.bin" "$SMA/lk_gfh.json"
chk "  two or more candidates are listed" "$(jeval "$SMA/lk_gfh.json" 'len(d["stages"][0]["base"]["candidates"]) >= 2')" "True"
chk "  marked as a mismatch" "$(jeval "$SMA/lk_gfh.json" '"mismatch" in d["stages"][0]["base"]["why"]')" "True"
sm32_unconfirmed "the jump literal was built from the GFH address read as the payload start (+0x600)" "$SMA/pl_v1.bin" "$SMA/pl_v1.json"

hdr "boot stages: exit code 3 only when no entry signature is found"
chk "no entry signature: exit code 3" "$(sm32_run "$SMA/noentry.bin" "$SMA/ne.json" --arch arm32)" "3"
chk "  no stage is invented" "$(jeval "$SMA/ne.json" 'len(d["stages"])')" "0"
chk "  arch_supported=false" "$(jeval "$SMA/ne.json" 'd["arch_supported"]')" "False"
chk "  BLOCKED_ARCH is announced" "$(jeval "$SMA/ne.json" '"BLOCKED_ARCH" in " ".join(d["notes"])')" "True"
chk "an MTK header without a confirmed payload start gives 3 (the offset is not filled with a common value)" \
    "$(sm32_run "$SMA/lk_noext.bin" "$SMA/noext.json" --arch arm32)" "3"
chk "  the container is recognised but unconfirmed, payload_offset is empty" \
    "$(jeval "$SMA/noext.json" 'd["container"]["format"] + " " + d["container"]["confidence"] + " " + str(d["container"]["payload_offset"])')" \
    "mtk_image unconfirmed None"
chk "reading an arm64 image as arm32 gives 3" "$(sm32_run "$SMA/a64_fake.bin" "$SMA/x.json" --arch arm32)" "3"
chk "a vector table without a recognised container header still derives (format unconfirmed)" \
    "$(REPO="$REPO" python3 - "$SMA" <<'PYX'
import subprocess, sys, json, os
d = open(os.path.join(sys.argv[1], "lk_ok.bin"), "rb").read()[0x300:]       # raw payload without the header
open(os.path.join(sys.argv[1], "raw.bin"), "wb").write(d)
r = subprocess.run(["python3", os.path.join(os.environ["REPO"], "scripts", "analysis", "boot_stages.py"),
                    os.path.join(sys.argv[1], "raw.bin"), "--arch", "arm32", "--quiet",
                    "--out", os.path.join(sys.argv[1], "raw.json")])
j = json.load(open(os.path.join(sys.argv[1], "raw.json")))["stages"][0]
print(r.returncode, j["container"]["format"], j["container"]["confidence"], j["state"])
PYX
)" "0 unknown unconfirmed unconfirmed"

hdr "boot stages: arm64 backward compatibility (v1 fields unchanged, v2 fields added)"
chk "exit code 0" "$(sm32_run "$SMA/a64_fake.bin" "$SMA/a64.json")" "0"
SM_A="$SMA/a64.json"
chk "the plaintext head stays exec" "$(jeval "$SM_A" 'd["stages"][0]["state"]')" "exec"
chk "  its range ends where the encryption starts" "$(jeval "$SM_A" 'hex(d["stages"][0]["file_range"][1])')" "0x5000"
chk "the encrypted stretch is separate" "$(jeval "$SM_A" 'd["stages"][1]["state"]')" "encrypted"
chk "the entry stub belongs to that stage" "$(jeval "$SM_A" 'd["stages"][0]["entry_pc_file_offset"]')" "0"
chk "exactly one stage is skipped" "$(jeval "$SM_A" 'sum(1 for s in d["stages"] if s["state"]!="exec")')" "1"
chk "v1 top-level fields are kept" \
    "$(jeval "$SM_A" 'all(k in d for k in ("image_size","arch","grid","entropy_runs","encrypted_total","entry_stubs","stages","notes"))')" "True"
chk "v1 stage fields are kept" \
    "$(jeval "$SM_A" 'all(k in d["stages"][0] for k in ("index","name","identified","file_range","size","state","entry_pc_file_offset","vbar_writes","encrypted_bytes","evidence","base"))')" "True"
chk "the top-level arch is arm64" "$(jeval "$SM_A" 'd["arch"]')" "arm64"
chk "stage arch" "$(jeval "$SM_A" 'd["stages"][0]["arch"]')" "aarch64"
chk "entered_by of the first stage" "$(jeval "$SM_A" 'd["stages"][0]["entered_by"]')" "reset"
chk "entered_by of the next stage" "$(jeval "$SM_A" 'd["stages"][2]["entered_by"]')" "branch"
chk "a base without anchors is unconfirmed but the state stays exec as in v1" \
    "$(jeval "$SM_A" 'd["stages"][0]["confidence"] + " " + d["stages"][0]["state"]')" "unconfirmed exec"
chk "without a base entry_pc is empty" "$(jeval "$SM_A" 'd["stages"][0]["entry_pc"]')" "None"
chk "arm64 anchor image: exit code 0" "$(sm32_run "$SMA/a64_anchor.bin" "$SMA/a64a.json")" "0"
SM_B="$SMA/a64a.json"
chk "  base (derived as in v1)" "$(jeval "$SM_B" 'd["stages"][0]["base"]["load_base"]')" "2147483648"
chk "  entry_pc = base + (entry offset - range start)" "$(jeval "$SM_B" 'd["stages"][0]["entry_pc"]')" "0x80000000"
chk "  confidence" "$(jeval "$SM_B" 'd["stages"][0]["confidence"]')" "derived"

hdr "boot_stages --detect-arch: the ISA the image itself states (no default)"
sm32_det() {   # <image> <python expression over the verdict JSON d>
  python3 "$S/analysis/boot_stages.py" --detect-arch "$1" 2>/dev/null | jeval - "$2"
}
sm32_dt() { sm32_det "$1" 'd["arch"]+" "+d["entry_signature"]+" "+d["confidence"]'; }

# Contract: one JSON object on stdout with four keys, exit code 0
chk "stdout is one single-line JSON object" \
    "$(python3 "$S/analysis/boot_stages.py" --detect-arch "$SMA/lk_ok.bin" 2>/dev/null | wc -l | tr -d ' ')" "1"
chk "  the keys are exactly arch, basis, confidence, entry_signature" \
    "$(sm32_det "$SMA/lk_ok.bin" '",".join(sorted(d))')" "arch,basis,confidence,entry_signature"
chk "  exit code 0" "$(python3 "$S/analysis/boot_stages.py" --detect-arch "$SMA/lk_ok.bin" >/dev/null 2>&1; echo $?)" "0"
chk "  unknown still exits 0 (it is an answer)" \
    "$(python3 "$S/analysis/boot_stages.py" --detect-arch "$SMA/rand64k.bin" >/dev/null 2>&1; echo $?)" "0"
python3 "$S/analysis/boot_stages.py" --detect-arch "$SMA/lk_ok.bin" >/dev/null 2>&1
chk "a missing file exits 2 with empty stdout" \
    "$(python3 "$S/analysis/boot_stages.py" --detect-arch "$SMA/missing.bin" 2>/dev/null | wc -c | tr -d ' ') $(python3 "$S/analysis/boot_stages.py" --detect-arch "$SMA/missing.bin" >/dev/null 2>&1; echo $?)" "0 2"
chk "a directory cannot be read: exit 2" "$(python3 "$S/analysis/boot_stages.py" --detect-arch "$SMA" >/dev/null 2>&1; echo $?)" "2"
chk "combining it with an image is a usage error (64; 2 is for read failures)" \
    "$(python3 "$S/analysis/boot_stages.py" "$SMA/lk_ok.bin" --detect-arch "$SMA/lk_ok.bin" >/dev/null 2>&1; echo $?)" "64"

# Every synthetic image is answered within the vocabulary, with a basis.
SM_ALL="lk_ok lk_vtonly lk_nostub lk_size lk_skew lk_gfh lk_noext pl_ok pl_v1 pl_badentry noentry rand64k empty tiny a64_fake a64_anchor a64_stubonly a64_nostub lk_with_a64stub lk_a64body"
SM_BAD=""
for f in $SM_ALL; do
  r="$(sm32_det "$SMA/$f.bin" 'int(d["arch"] in ("arm32","arm64","unknown") and d["confidence"] in ("derived","cross_checked","unconfirmed") and __import__("re").match(r"^(gfh|vector_table|crt0|stub:[a-z0-9_]+|none)$", d["entry_signature"]) is not None and len(d["basis"]) >= 1 and all(isinstance(b,str) and b for b in d["basis"]) and ((d["arch"]=="unknown") == (d["entry_signature"]=="none") == (d["confidence"]=="unconfirmed")))')"
  [ "$r" = "1" ] || SM_BAD="$SM_BAD $f"
done
chk "every image gets an answer inside the vocabulary with a basis; only unknown is none/unconfirmed" "${SM_BAD:-none}" "none"

# AArch32: structural evidence and how many kinds agree
chk "LK shape (vector table, self-relocation stub, pattern): three agreeing kinds give cross_checked" "$(sm32_dt "$SMA/lk_ok.bin")" "arm32 vector_table cross_checked"
chk "a vector table alone is one kind of evidence: derived" "$(sm32_dt "$SMA/lk_vtonly.bin")" "arm32 vector_table derived"
chk "vector table and function patterns (no stub): two agreeing kinds give cross_checked" "$(sm32_dt "$SMA/lk_nostub.bin")" "arm32 vector_table cross_checked"
chk "preloader shape (the GFH-declared entry is ARM and leads into crt0)" "$(sm32_dt "$SMA/pl_ok.bin")" "arm32 gfh cross_checked"
chk "a GFH whose declared entry does not decode as ARM is not enough for arm32" "$(sm32_dt "$SMA/pl_badentry.bin")" "unknown none unconfirmed"
chk "a raw payload without a container header is judged by its leading vector table" "$(sm32_dt "$SMA/raw.bin")" "arm32 vector_table cross_checked"
chk "an MTK header with an unknown payload start: arm32 by stub and pattern, flagged as unconfirmed" "$(sm32_dt "$SMA/lk_noext.bin")" "arm32 stub:self_relocation cross_checked"
# AArch64
chk "synthetic arm64 image (CurrentEL + VBAR stub + frame pattern)" "$(sm32_dt "$SMA/a64_fake.bin")" "arm64 stub:currentel_vbar_el3 cross_checked"
chk "arm64 anchor image" "$(sm32_dt "$SMA/a64_anchor.bin")" "arm64 stub:currentel_vbar_el3 cross_checked"
chk "an arm64 stub alone is derived" "$(sm32_dt "$SMA/a64_stubonly.bin")" "arm64 stub:currentel_vbar_el3 derived"
# Cases where unknown is the right answer
chk "random bytes are unknown" "$(sm32_dt "$SMA/rand64k.bin")" "unknown none unconfirmed"
chk "MTK magic with a random body is unknown" "$(sm32_dt "$SMA/noentry.bin")" "unknown none unconfirmed"
chk "an empty file is unknown (readable, so exit 0)" \
    "$(sm32_dt "$SMA/empty.bin") $(python3 "$S/analysis/boot_stages.py" --detect-arch "$SMA/empty.bin" >/dev/null 2>&1; echo $?)" "unknown none unconfirmed 0"
chk "a 16-byte file is unknown" "$(sm32_dt "$SMA/tiny.bin")" "unknown none unconfirmed"
chk "AArch64 frame records without an entry stub do not make arm64 by statistics alone" "$(sm32_dt "$SMA/a64_nostub.bin")" "unknown none unconfirmed"
chk "AArch32 and AArch64 entry signatures together are unknown (no default either way)" "$(sm32_dt "$SMA/lk_with_a64stub.bin")" "unknown none unconfirmed"
chk "a vector table with statistics favouring the opposite ISA is unknown" "$(sm32_dt "$SMA/lk_a64body.bin")" "unknown none unconfirmed"
# Consistency with the map deriver: images that yield an arm32 map are arm32, images with exit code 3 are unknown.
SM_DISAGREE=""
for f in lk_ok lk_size lk_skew lk_nostub lk_gfh pl_ok pl_v1; do
  rc="$(sm32_run "$SMA/$f.bin" "$SMA/agree_$f.json" --arch arm32)"
  [ "$rc" = "0" ] && [ "$(sm32_det "$SMA/$f.bin" 'd["arch"]')" = "arm32" ] || SM_DISAGREE="$SM_DISAGREE $f"
done
chk "images that yield an arm32 map are detected as arm32" "${SM_DISAGREE:-none}" "none"
chk "a random image that exits 3 as arm32 is detected as unknown" \
    "$(sm32_run "$SMA/noentry.bin" "$SMA/agree_ne.json" --arch arm32) $(sm32_det "$SMA/noentry.bin" 'd["arch"]')" "3 unknown"
chk "an AArch32 image that yields a map when read as arm64 is not detected as arm64" \
    "$(sm32_run "$SMA/lk_ok.bin" "$SMA/agree_default.json") $(sm32_det "$SMA/lk_ok.bin" 'd["arch"]')" "0 arm32"



hdr "extract_boot_assets.sh: fallback header parser (page size at 0x24, header_version at 0x28)"
python3 - "$SMA" <<'PYGEN'
import gzip, os, random, struct, sys
out = sys.argv[1]
rnd = random.Random(11)
def blob(n): return bytes(rnd.randrange(256) for _ in range(n))
def rup(n, ps): return (n + ps - 1) // ps * ps
def pad(b, ps): return b + bytes(rup(len(b), ps) - len(b))

def boot(name, hv, ps, kernel, ramdisk, dtb=b"", legacy28=None):
    h = bytearray(max(ps, 0x1000))
    h[0:8] = b"ANDROID!"
    if hv >= 3:                                    # v3/v4: fixed page size 4096
        assert ps == 4096
        struct.pack_into("<II", h, 8, len(kernel), len(ramdisk))
        struct.pack_into("<I", h, 0x28, hv)
        body = pad(kernel, ps) + pad(ramdisk, ps)
    else:                                          # v0-v2
        struct.pack_into("<I", h, 0x08, len(kernel))
        struct.pack_into("<I", h, 0x10, len(ramdisk))
        struct.pack_into("<I", h, 0x24, ps)
        struct.pack_into("<I", h, 0x28, hv if legacy28 is None else legacy28)
        body = pad(kernel, ps) + pad(ramdisk, ps)
        if hv == 2:
            struct.pack_into("<I", h, 0x670, len(dtb))
            body += pad(dtb, ps)
    open(os.path.join(out, name), "wb").write(bytes(h[:ps]) + body)

kern = blob(5000); ram = blob(3000); dtb = blob(900)
open(os.path.join(out, "kern.bin"), "wb").write(kern)
open(os.path.join(out, "ram.bin"), "wb").write(ram)
open(os.path.join(out, "dtb.bin"), "wb").write(dtb)
boot("boot_v0.img", 0, 2048, kern, ram)
boot("boot_v0_legacy.img", 0, 4096, kern, ram, legacy28=0x1a000)      # legacy dt_size at 0x28
boot("boot_v1.img", 1, 4096, kern, ram)
boot("boot_v2.img", 2, 2048, kern, ram, dtb)
boot("boot_v3.img", 3, 4096, kern, ram)
boot("boot_v2_gz.img", 2, 2048, gzip.compress(kern), ram, dtb)
PYGEN
SM_EB="$S/analysis/extract_boot_assets.sh"
sm32_extract() {   # <name> <img> [expect dtb]
  local name="$1" img="$2" wd="$SMA/ex_$1"
  rm -rf "$wd"; mkdir -p "$wd"
  UNPACK_BOOTIMG=/nonexistent bash "$SM_EB" "$wd" "$SMA/$img" >"$wd/log.txt" 2>&1
  chk "$name: exit code 0" "$?" "0"
  chk "  handled by the fallback" "$(grep -c 'fallback' "$wd/log.txt")" "1"
  chk "  the kernel equals the original" "$(cmp -s "$wd/storage/Image" "$SMA/kern.bin" && echo same)" "same"
  chk "  the ramdisk equals the original" "$(cmp -s "$wd/storage/initramfs.cpio.gz" "$SMA/ram.bin" && echo same)" "same"
}
sm32_extract "header v0 (page 2048)" boot_v0.img
sm32_extract "header v0, legacy dt_size at 0x28" boot_v0_legacy.img
sm32_extract "header v1 (page 4096)" boot_v1.img
sm32_extract "header v2 (page 2048)" boot_v2.img
chk "  the dtb of v2 is extracted too" "$(cmp -s "$SMA/ex_header v2 (page 2048)/storage/dtb" "$SMA/dtb.bin" && echo same)" "same"
sm32_extract "header v3 (fixed page 4096, ramdisk size at 0xc)" boot_v3.img
sm32_extract "gzip kernel (header v2)" boot_v2_gz.img
# Reading 0x28 as the page size would give page size 2 on v2 and cut the kernel at the wrong place.
chk "the page size is not read from 0x28" \
    "$(! grep -qE "unpack\('<I',b,0x28\)\[0\] or 4096|struct.unpack_from\('<I',b,0x28\)\[0\] or 4096" "$SM_EB" && echo ok)" "ok"


hdr "extract_boot_assets.sh: non-interactive and idempotent"
sm32_eb() {   # <workdir> <args...> -> exit code; output in <workdir>.log; stdin is closed so a prompt would hang here
  local wd="$1"; shift
  UNPACK_BOOTIMG="${SM_UNPACK:-/nonexistent}" PATH="${SM_PATH:-$PATH}" "$BASH" "$SM_EB" "$wd" "$@" >"$wd.log" 2>&1 </dev/null
  echo $?
}
sm32_ck() { cksum "$1"/storage/Image "$1"/storage/initramfs.cpio.gz "$1"/storage/dtb 2>/dev/null | tr '\n' ' '; }
python3 - "$SMA" <<'PYGEN'
import os, random, sys
out = sys.argv[1]
rnd = random.Random(21)
def blob(n): return bytes(rnd.randrange(256) for _ in range(n))
open(os.path.join(out, "notandroid.img"), "wb").write(blob(9000))
open(os.path.join(out, "super_raw.bin"), "wb").write(b"RAWSUPER" + blob(3000))
open(os.path.join(out, "super_raw2.bin"), "wb").write(b"SECONDSUPER" + blob(3000))
open(os.path.join(out, "super_sparse.bin"), "wb").write(bytes([0x3a, 0xff, 0x26, 0xed]) + blob(3000))
PYGEN
head -c 5000 "$SMA/boot_v2.img" > "$SMA/boot_trunc.img"        # intact header but a truncated kernel

chk "no arguments: exit code 1" "$(bash "$SM_EB" >/dev/null 2>&1 </dev/null; echo $?)" "1"
chk "no boot.img argument: exit code 1" "$(bash "$SM_EB" "$SMA/ex_noarg" >/dev/null 2>&1 </dev/null; echo $?)" "1"
SM_W="$SMA/ex_missing"; rm -rf "$SM_W"; mkdir -p "$SM_W"
chk "a missing boot.img: exit code 2" "$(sm32_eb "$SM_W" "$SMA/missing.img")" "2"
chk "a missing super file: exit code 2" "$(sm32_eb "$SM_W" "$SMA/boot_v2.img" "$SMA/missing.lz4")" "2"
chk "not an Android boot image: exit code 3" "$(sm32_eb "$SM_W" "$SMA/notandroid.img")" "3"

SM_W="$SMA/ex_idem"; rm -rf "$SM_W"; mkdir -p "$SM_W"
chk "first run (empty super and dtb arguments, as the workflow calls it)" "$(sm32_eb "$SM_W" "$SMA/boot_v2.img" "" "")" "0"
SM_H1="$(sm32_ck "$SM_W")"
chk "  the last line is a fixed-format summary" "$(tail -1 "$SM_W.log")" "assets: image=1 dtb=1 initrd=1 super=none"
chk "running again: exit code 0" "$(sm32_eb "$SM_W" "$SMA/boot_v2.img" "" "")" "0"
chk "  storage/ is unchanged" "$(sm32_ck "$SM_W")" "$SM_H1"
chk "  no temporary folder is left and storage/ holds only files this script made" "$(LC_ALL=C find "$SM_W/storage" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')" "Image dtb initramfs.cpio.gz "
chk "running with a truncated boot.img: exit code 3" "$(sm32_eb "$SM_W" "$SMA/boot_trunc.img")" "3"
chk "  an already staged storage/ is not overwritten with a short Image" "$(sm32_ck "$SM_W")" "$SM_H1"
chk "running with a non-Android file: exit code 3, storage/ unchanged" "$(sm32_eb "$SM_W" "$SMA/notandroid.img") $([ "$(sm32_ck "$SM_W")" = "$SM_H1" ] && echo same)" "3 same"
chk "a given DTB is copied as board.dtb" "$(sm32_eb "$SM_W" "$SMA/boot_v0.img" "" "$SMA/dtb.bin") $(cmp -s "$SM_W/storage/board.dtb" "$SMA/dtb.bin" && echo same)" "0 same"
SM_W="$SMA/ex_nodtb"; rm -rf "$SM_W"; mkdir -p "$SM_W"
chk "a boot.img without a DTB: exit 0, summary dtb=0, a note that none was obtained" \
    "$(sm32_eb "$SM_W" "$SMA/boot_v0.img") $(tail -1 "$SM_W.log") $(grep -c 'no DTB obtained' "$SM_W.log")" \
    "0 assets: image=1 dtb=0 initrd=1 super=none 1"

# super: passing an already staged one again does not fail, and a changed source is staged again
SM_W="$SMA/ex_super"; rm -rf "$SM_W"; mkdir -p "$SM_W"
chk "a raw super is staged" "$(sm32_eb "$SM_W" "$SMA/boot_v0.img" "$SMA/super_raw.bin") $(cmp -s "$SM_W/storage/super.img" "$SMA/super_raw.bin" && echo same) $(tail -1 "$SM_W.log")" \
    "0 same assets: image=1 dtb=0 initrd=1 super=raw"
touch -t 203012312359 "$SMA/super_raw2.bin"
chk "a newer source is staged again" "$(sm32_eb "$SM_W" "$SMA/boot_v0.img" "$SMA/super_raw2.bin") $(cmp -s "$SM_W/storage/super.img" "$SMA/super_raw2.bin" && echo same)" "0 same"

hdr "disassemble.py --family: the family picks the yardstick (undecidable is null, not false)"
export PYTHONDONTWRITEBYTECODE=1
if python3 -c "import capstone" 2>/dev/null; then
  python3 - "$SMA" <<'PYCF'
import struct, sys
d = sys.argv[1]
def mtk(total, payload):          # magic, payload size, extended header (payload starts at 0x200)
    b = bytearray(total)
    struct.pack_into("<I", b, 0, 0x58881688)
    struct.pack_into("<I", b, 4, payload)
    struct.pack_into("<I", b, 0x30, 0x58891689)
    struct.pack_into("<I", b, 0x34, 0x200)
    return bytes(b)
def stamped(total, words):
    b = bytearray(total)
    for i, w in enumerate(words):
        b[0x100 + 0x40 * i:0x100 + 0x40 * i + len(w)] = w
    return bytes(b)
open(d + "/cf_a64.bin", "wb").write(stamped(4 * 1024 * 1024, [b"S-BOOT", b"autoboot", b"Following commands"]))
open(d + "/cf_a32.bin", "wb").write(stamped(600 * 1024, [b"Little Kernel", b"lk build"]))
open(d + "/cf_plain.bin", "wb").write(b"plain bytes with no header at all\n")
open(d + "/cf_hdr_full.img", "wb").write(mtk(0x20000, 0x10000))
open(d + "/cf_hdr_cut.img", "wb").write(mtk(0x8000, 0x10000))
PYCF
  sm32_cc() {   # <image> <disassemble args...> -> "is_full|basis"
    local img="$1"; shift
    local out; out="$(python3 "$S/analysis/disassemble.py" "$@" carve_check "$img" 2>/dev/null)"
    printf '%s|%s' "$(printf '%s\n' "$out" | sed -n 's/^is_full: //p')" "$(printf '%s\n' "$out" | sed -n 's/^is_full_basis: //p')"
  }
  chk "[no family] arm64 uses the string yardstick" "$(sm32_cc "$SMA/cf_a64.bin" --arch arm64)" "True|string yardstick"
  chk "[no family] an LK image read as arm64 is a false carve alarm, which is why the family must pick the yardstick" "$(sm32_cc "$SMA/cf_a32.bin" --arch arm64)" "False|"
  chk "exynos: the string yardstick even for arm32" "$(sm32_cc "$SMA/cf_a64.bin" --family exynos --arch arm32)" "True|string yardstick"
  chk "mediatek: the LK yardstick even for arm64" "$(sm32_cc "$SMA/cf_a32.bin" --family mediatek --arch arm64)" "True|string yardstick"
  chk "generic: no yardstick and no header gives null" "$(sm32_cc "$SMA/cf_a64.bin" --family generic --arch arm64)" "null|"
  chk "a family without a yardstick is null too" "$(sm32_cc "$SMA/cf_a32.bin" --family unmeasured --arch arm32)" "null|"
  chk "generic: as many bytes as the container header declares is True (basis: container header)" "$(sm32_cc "$SMA/cf_hdr_full.img" --family generic --arch arm32)" "True|container header"
  chk "generic: shorter than the header declares is False because the header says so (not null)" "$(sm32_cc "$SMA/cf_hdr_cut.img" --family generic --arch arm32)" "False|"
else
  ok "capstone not installed - carve_check --family test skipped"
fi

parts_finish
