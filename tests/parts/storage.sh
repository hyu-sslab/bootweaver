#!/usr/bin/env bash
# Storage: detection from bootloader logs and DTBs (detect_storage.py) and the stop conditions and warnings of
# build_storage_image.py. All inputs are synthetic.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

MD="$ROOT/storage_part"; rm -rf "$MD"; mkdir -p "$MD"
DET="$S/analysis/detect_storage.py"

hdr "storage type detection (detect_storage.py)"

dm() { python3 "$DET" "$@" 2>/dev/null; }
LOGS="$MD/logs"; mkdir -p "$LOGS"

# Bootloader log: a host diagnostic naming UFS, a line listing several kinds, or a failure line is not counted.
cat > "$LOGS/emmc.txt" <<'EOF'
1791179918.100000 qemu-system-aarch64: info: bootweaver: UFS init done
[SD0] Initialized, eMMC45
[PROFILE] ::: lvl(2) NAND/EMMC/UFS init takes 127 ms
[UFS][ufs_aio_otp_lock_req] OTP partition otp is not found
mmc_rpmb_read_data, rpmb_req.result=0
init: Starting service 'vendor.ufs-hal'
log_to_emmc function flag 0x0!
EOF
J=$(dm --bootloader-log "$LOGS/emmc.txt")
chk "an eMMC initialization line in the bootloader log"     "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"], d["confidence"])')" "('emmc', 'bootloader_log', 'high')"
chk "  the evidence line is quoted"            "$(echo "$J" | jeval - 'any("[SD0] Initialized, eMMC45" in e and "-> emmc" in e for e in d["evidence"])')" "True"
chk "  host diagnostic lines are not evidence"          "$(echo "$J" | jeval - 'any("bootweaver: UFS init done" in e for e in d["evidence"])')" "False"
chk "  the exclusion of host lines is noted"       "$(echo "$J" | jeval - 'any("host diagnostic" in n for n in d["notes"])')" "True"
chk "  a line listing several kinds is not counted"     "$(echo "$J" | jeval - 'any("NAND/EMMC/UFS" in e and "-> none" in e for e in d["evidence"])')" "True"
chk "  an init: process line is not evidence"     "$(echo "$J" | jeval - 'any("vendor.ufs-hal" in e for e in d["evidence"])')" "False"
chk "  no UFS indication at all"              "$(echo "$J" | jeval - 'any("-> ufs" in e for e in d["evidence"])')" "False"

printf '[UFS] Initialized, link up\nmmc_rpmb_read_data, rpmb_req.result=0\n' > "$LOGS/ufs.txt"
J=$(dm --bootloader-log "$LOGS/ufs.txt")
chk "a UFS initialization line in the bootloader log"      "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"], d["confidence"])')" "('ufs', 'bootloader_log', 'high')"

printf '[PROFILE] ::: NAND/EMMC/UFS init takes 3 ms\n[UFS] ufs init failed\nmmc timeout\n' > "$LOGS/none.txt"
J=$(dm --bootloader-log "$LOGS/none.txt")
chk "only list and failure lines give unknown"      "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"])')" "('unknown', 'none')"

printf '[UFS] ufs init failed\n[SD0] Initialized, eMMC45\n' > "$LOGS/fallback.txt"
J=$(dm --bootloader-log "$LOGS/fallback.txt")
chk "UFS failure followed by eMMC success gives emmc"       "$(echo "$J" | jeval - 'd["hci_kind"]')" "emmc"

printf '[UFS] Initialized\n[SD0] Initialized, eMMC45\n' > "$LOGS/both.txt"
J=$(dm --bootloader-log "$LOGS/both.txt")
chk "both initialized is a conflict: unknown" "$(echo "$J" | jeval - '(d["hci_kind"], "conflict" in d["reason"])')" "('unknown', True)"

printf 'androidboot.boot_devices=bootdevice,soc/aaaa.mmc\n' > "$LOGS/bootdev.txt"
J=$(dm --bootloader-log "$LOGS/bootdev.txt")
chk "a boot-device line alone gives medium confidence"   "$(echo "$J" | jeval - '(d["hci_kind"], d["confidence"])')" "('emmc', 'medium')"

# UART logs contain bare CRs: line numbers count \n, like grep -n.
printf 'a\rb\r[SD0] Initialized, eMMC45\nc\n' > "$LOGS/cr.txt"
J=$(dm --bootloader-log "$LOGS/cr.txt")
chk "lines joined by CR are read and numbered by \\n" "$(echo "$J" | jeval - '(d["hci_kind"], d["evidence"][0].split(":")[2].strip())')" "('emmc', 'line 1')"

J=$(dm)
chk "no input gives unknown with a note"       "$(echo "$J" | jeval - '(d["hci_kind"], len(d["notes"]) > 0)')" "('unknown', True)"
J=$(dm --bootloader-log "$LOGS/none_such.txt" --dtb "$LOGS/none_such.dtb")
chk "missing files give unknown with a note (not an error)" "$(echo "$J" | jeval - '(d["hci_kind"], len(d["notes"]))')" "('unknown', 2)"

# text DTB (.dts)
dts() {   # <file> <msdc0 properties> <msdc1 properties> <ufshci properties>
  cat > "$1" <<EOF
/dts-v1/;
/ {
	compatible = "x,soc";
	soc {
		ufshci: ufshci@100 {
			compatible = "x,ufshci";
			$4
		};
		msdc0: msdc@200 {
			compatible = "x,msdc";
			$2
		};
		msdc1: msdc@300 {
			compatible = "x,msdc";
			$3
		};
		msdc0_top@400 {
			compatible = "x,top";
		};
	};
};
EOF
}
dts "$LOGS/a.dts" 'bus-width = <0x08>; non-removable; status = "okay";' 'bus-width = <0x04>; cd-gpios = <0x2 0x4 0x0>; status = "okay";' ''
J=$(dm --dtb "$LOGS/a.dts")
chk "DTB: an 8-bit non-removable msdc gives emmc" "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"], d["confidence"])')" "('emmc', 'dtb', 'medium')"
chk "  the mere presence of ufshci is no indication"    "$(echo "$J" | jeval - 'any("ufshci" in e and "-> none" in e for e in d["evidence"])')" "True"
chk "  the SD slot msdc1 is no indication"       "$(echo "$J" | jeval - 'any("msdc@300" in e and "-> none" in e and "SD slot" in e for e in d["evidence"])')" "True"

dts "$LOGS/b.dts" 'bus-width = <0x08>; non-removable; status = "okay";' 'bus-width = <0x04>;' 'status = "okay";'
J=$(dm --dtb "$LOGS/b.dts")
chk "when ufshci is okay too, the eMMC indication wins, with a note" "$(echo "$J" | jeval - '(d["hci_kind"], any("shared across the SoC" in n for n in d["notes"]))')" "('emmc', True)"

dts "$LOGS/c.dts" 'bus-width = <0x08>; status = "disabled";' 'bus-width = <0x04>; cd-gpios = <0x2 0x4 0x0>;' ''
J=$(dm --dtb "$LOGS/c.dts")
chk "ufshci without a status gives unknown"  "$(echo "$J" | jeval - 'd["hci_kind"]')" "unknown"

dts "$LOGS/d.dts" 'bus-width = <0x08>; status = "disabled";' 'bus-width = <0x04>; cd-gpios = <0x2 0x4 0x0>;' 'status = "okay";'
J=$(dm --dtb "$LOGS/d.dts")
chk "eMMC node disabled and ufshci okay gives ufs (low)" "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"], d["confidence"])')" "('ufs', 'dtb', 'low')"

dts "$LOGS/e.dts" 'bus-width = <0x08>; non-removable;' 'bus-width = <0x04>;' 'status = "disabled";'
J=$(dm --dtb "$LOGS/e.dts")
chk "an msdc without status (enabled) and ufshci disabled gives emmc" "$(echo "$J" | jeval - 'd["hci_kind"]')" "emmc"

# priority: the bootloader log beats the DTB
J=$(dm --bootloader-log "$LOGS/emmc.txt" --dtb "$LOGS/d.dts")
chk "eMMC log versus a DTB with only UFS enabled: the log wins"  "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"], any("by priority" in n for n in d["notes"]))')" "('emmc', 'bootloader_log', True)"
J=$(dm --bootloader-log "$LOGS/ufs.txt" --dtb "$LOGS/a.dts")
chk "UFS log versus an eMMC DTB: the log wins"          "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"])')" "('ufs', 'bootloader_log')"
J=$(dm --bootloader-log "$LOGS/none.txt" --dtb "$LOGS/a.dts")
chk "when the log cannot decide, the DTB decides"        "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"])')" "('emmc', 'dtb')"

# binary DTB: built-in parser, dtc/fdtdump, a DTB embedded in a container
cat > "$MD/fdt_enc.py" <<'PY'
# fdt_enc.py <out> <kind>: a small FDT encoder so the test runs without dtc
import struct, sys
def pad4(b): return b + bytes((-len(b)) % 4)
def build(tree):
    strings, offs = bytearray(), {}
    def sid(n):
        if n not in offs:
            offs[n] = len(strings); strings.extend(n.encode() + b"\0")
        return offs[n]
    def val(v):
        if v is True: return b""
        if isinstance(v, str): return v.encode() + b"\0"
        return b"".join(struct.pack(">I", x) for x in v)
    def node(t):
        name, props, kids = t
        out = struct.pack(">I", 1) + pad4(name.encode() + b"\0")
        for k, v in props.items():
            d = val(v)
            out += struct.pack(">III", 3, len(d), sid(k)) + pad4(d)
        for c in kids: out += node(c)
        return out + struct.pack(">I", 2)
    st = node(tree) + struct.pack(">I", 9)
    off_rsv = 40; off_struct = off_rsv + 16; off_str = off_struct + len(st)
    total = off_str + len(strings)
    hdr = struct.pack(">10I", 0xD00DFEED, total, off_struct, off_str, off_rsv, 17, 16, 0, len(strings), len(st))
    return hdr + bytes(16) + st + bytes(strings)
def tree(emmc, ufs_status):
    msdc0 = ("msdc@200", {"compatible": "x,msdc", **({"bus-width": [8], "non-removable": True} if emmc else {"bus-width": [4]})}, [])
    ufs = ("ufshci@100", {"compatible": "x,ufshci", **({"status": "okay"} if ufs_status else {})}, [])
    return ("", {"compatible": "x,soc"}, [("soc", {}, [ufs, msdc0])])
out, kind = sys.argv[1], sys.argv[2]
emmc_blob = build(tree(True, False)); ufs_blob = build(tree(False, True))
if kind == "emmc":   data = emmc_blob
elif kind == "ufs":  data = ufs_blob
elif kind == "embedded":   # container: noise around a DTB
    data = bytes((i * 31 + 7) & 0xFF for i in range(5003)) + emmc_blob + bytes(77)
elif kind == "two":        # DTBs of two different boards
    data = bytes(64) + emmc_blob + bytes(33) + ufs_blob
elif kind == "junk":
    data = bytes((i * 5 + 1) & 0xFF for i in range(9000))
open(out, "wb").write(data)
PY
python3 "$MD/fdt_enc.py" "$LOGS/emmc.dtb" emmc
python3 "$MD/fdt_enc.py" "$LOGS/ufs.dtb" ufs
python3 "$MD/fdt_enc.py" "$LOGS/emb.img" embedded
python3 "$MD/fdt_enc.py" "$LOGS/two.img" two
python3 "$MD/fdt_enc.py" "$LOGS/junk.bin" junk

J=$(dm --dtb "$LOGS/emmc.dtb" --builtin-dtb)
chk "built-in parser: eMMC DTB"               "$(echo "$J" | jeval - '(d["hci_kind"], d["basis"], any("builtin" in n for n in d["notes"]))')" "('emmc', 'dtb', True)"
J=$(dm --dtb "$LOGS/ufs.dtb" --builtin-dtb)
chk "built-in parser: a DTB with only an okay ufshci" "$(echo "$J" | jeval - '(d["hci_kind"], d["confidence"])')" "('ufs', 'low')"
J=$(dm --dtb "$LOGS/emb.img" --builtin-dtb)
chk "a DTB embedded in a container is found by its magic" "$(echo "$J" | jeval - '(d["hci_kind"], any("@0x138b" in n for n in d["notes"]))')" "('emmc', True)"
J=$(dm --dtb "$LOGS/two.img" --builtin-dtb)
chk "DTBs that disagree give unknown"       "$(echo "$J" | jeval - '(d["hci_kind"], "differs per DTB" in d["reason"])')" "('unknown', True)"
J=$(dm --dtb "$LOGS/junk.bin")
chk "a file that is not a DTB gives unknown with a note"    "$(echo "$J" | jeval - '(d["hci_kind"], any("not a DTB" in n for n in d["notes"]))')" "('unknown', True)"
if command -v dtc >/dev/null 2>&1 || command -v fdtdump >/dev/null 2>&1; then
  J=$(dm --dtb "$LOGS/emmc.dtb")
  chk "dtc/fdtdump is used when present"  "$(echo "$J" | jeval - '(d["hci_kind"], any("builtin" in n for n in d["notes"]))')" "('emmc', False)"
  J=$(dm --dtb "$LOGS/emb.img")
  chk "  a DTB inside a container gets the same verdict"       "$(echo "$J" | jeval - 'd["hci_kind"]')" "emmc"
else
  ok "dtc/fdtdump not installed - the built-in parser is used (skipped)"
fi
# Without dtc/fdtdump on PATH the built-in parser gives the same answer (no --builtin-dtb).
mkdir -p "$MD/emptybin"
J=$(PATH="$MD/emptybin" "$(command -v python3)" "$DET" --dtb "$LOGS/emmc.dtb" 2>/dev/null)
chk "without the tools the built-in parser is used"    "$(echo "$J" | jeval - '(d["hci_kind"], any("builtin" in n for n in d["notes"]))')" "('emmc', True)"

hdr "storage image builder (build_storage_image.py)"

BUILD="$S/build/build_storage_image.py"
BW=$(new_ws storage_sparse)
printf '\x3a\xff\x26\xed' > "$BW/storage/system.img"; head -c 4096 /dev/zero >> "$BW/storage/system.img"
BJ=$(python3 "$BUILD" "$BW" --out "$BW/storage/storage.img" 2>/dev/null)
chk "an unconverted sparse image stops the build and says why" "$(echo "$BJ" | jget - ok)/$(echo "$BJ" | grep -q sparse && echo mentions-sparse)" "False/mentions-sparse"

CW=$(new_ws storage_cmdline); mkdir -p "$CW/unpacked"
head -c 8192 /dev/zero > "$CW/unpacked/param.bin"; head -c 4096 /dev/urandom > "$CW/storage/boot.img"
printf '{"default":"console=ram","uart":"console=ttySAC0,115200n8 earlycon=exynos4210,mmio32,0x10840000"}\n' > "$CW/cmdline_plan.json"
CJ=$(python3 "$BUILD" "$CW" --out "$CW/storage/storage.img" 2>/dev/null)
chk "the UART command line is written into the partition the plan names" \
    "$(echo "$CJ" | jget - cmdline_written)/$(strings "$CW/storage/storage.img" 2>/dev/null | grep -c 'earlycon=exynos4210')" "True/1"
CW2=$(new_ws storage_cmdline_noparam)
head -c 4096 /dev/urandom > "$CW2/storage/boot.img"; cp "$CW/cmdline_plan.json" "$CW2/cmdline_plan.json"
NJ=$(python3 "$BUILD" "$CW2" --out "$CW2/storage/storage.img" 2>/dev/null)
chk "without a named partition nothing is written and a warning says so" "$(echo "$NJ" | jget - cmdline_written)/$(echo "$NJ" | grep -c warning_cmdline)" "False/1"

SW=$(new_ws storage_size); head -c 4096 /dev/urandom > "$SW/storage/boot.img"
printf '{"block_size":4096,"total_bytes":1,"partitions":[{"name":"boot","source":"storage/boot.img"}]}\n' > "$SW/storage_layout.json"
chk "a total size that differs from the layout is warned about" "$(python3 "$BUILD" "$SW" --out "$SW/storage/storage.img" 2>/dev/null | grep -c warning_size)" "1"

parts_finish
