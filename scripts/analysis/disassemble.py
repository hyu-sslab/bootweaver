#!/usr/bin/env python3
"""capstone wrapper for the Firmware Analyzer.

Usage:
  disassemble.py [--arch arm64|arm32] [--family NAME] disasm <image> <file_off> <size> <base_va>
  disassemble.py [--arch arm64|arm32] [--family NAME] xref <image> <ascii_string>
  disassemble.py [--arch arm64|arm32] [--family NAME] find_xref_to <image> <target_va> <base_va>
  disassemble.py [--arch arm64|arm32] [--family NAME] carve_check <image>
  disassemble.py [--arch arm64|arm32] [--family NAME] score_entry <image> <off>

--arch     arm64 (default) or arm32 (AArch32/Thumb bootloaders such as MediaTek LK)
--family   selects the carve_check string and size yardsticks; a family without yardsticks and an
           image without a container header give `is_full: null` (undetermined, not false)
"""
import struct
import sys

try:
    import capstone
except ImportError:
    print("[bootweaver] analysis: capstone is not installed. Run /bootweaver:init.", file=sys.stderr)
    sys.exit(2)


ARCH = "arm64"
FAMILY = None


def _md():
    """Disassembler for the target's architecture."""
    if ARCH == "arm32":
        md = capstone.Cs(capstone.CS_ARCH_ARM, capstone.CS_MODE_THUMB)
        md.skipdata = True
        return md
    return capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)


def _md_arm():
    """AArch32 in ARM (non-Thumb) mode - reset vectors are usually ARM."""
    return capstone.Cs(capstone.CS_ARCH_ARM, capstone.CS_MODE_ARM)


def disasm(path, off, size, base):
    data = open(path, "rb").read()[off:off + size]
    md = _md()
    for ins in md.disasm(data, base):
        print(f"0x{ins.address:08x}: {ins.mnemonic:10s} {ins.op_str}  ; {ins.bytes.hex()}")


def xref(path, needle):
    data = open(path, "rb").read()
    if isinstance(needle, str):
        needle = needle.encode("latin-1")
    pos = data.find(needle)
    if pos < 0:
        print("NOT FOUND")
        return
    print(f"file_offset: 0x{pos:x}")


def find_xref_to(path, target_va, base_va):
    width = 4 if ARCH == "arm32" else 8
    fmt = "<I" if width == 4 else "<Q"
    data = open(path, "rb").read()
    needle = struct.pack(fmt, target_va & (0xFFFFFFFF if width == 4 else 0xFFFFFFFFFFFFFFFF))
    pos = 0
    hits = []
    while True:
        pos = data.find(needle, pos)
        if pos < 0:
            break
        if pos % width == 0:
            hits.append(pos)
        pos += 1
    for h in hits:
        va = base_va + h
        print(f"file_offset: 0x{h:x}  va: 0x{va:x}  (ptr {width}B)")
    if not hits:
        print("NOT FOUND")


CARVE_PROFILES = {
    "arm64": {
        "min_size": 4 * 1024 * 1024,
        "strings": [b"S-BOOT", b"autoboot", b"Following commands",
                    b"help", b"reset", b"dramtest"],
        "need": 3,
    },
    "arm32": {
        "min_size": 512 * 1024,
        "strings": [b"Little Kernel", b"lk build", b"fastboot", b"preloader",
                    b"boot mode", b"help", b"printenv"],
        "need": 2,
    },
}

CARVE_YARDSTICKS = {
    "exynos": CARVE_PROFILES["arm64"],
    "mediatek": CARVE_PROFILES["arm32"],
}


def container_extent(data):
    """(format, extent, how) from the image's OWN header, or None."""
    try:
        import boot_stages
    except ImportError:
        return None
    try:
        c = boot_stages.parse_container(data)
    except Exception:
        return None
    if not c or c.get("payload_offset") is None or c.get("confidence") != "derived":
        return None
    po = c["payload_offset"]
    field = c.get("payload_size_field")
    if isinstance(field, int) and not isinstance(field, bool) and field > 0:
        return c["format"], po + field, "payload size field"
    try:
        g = boot_stages.find_gfh(data, po)
    except Exception:
        g = None
    if not g:
        return None
    flen, goff = g.get("file_len"), g.get("file_offset")
    if isinstance(flen, int) and flen > 0 and isinstance(goff, int):
        return c["format"], goff + flen, "length declared by GFH"
    return None


def truncated_extent(data):
    """(format, extent, how) of a recognised header that declares MORE than the file holds."""
    try:
        import boot_stages
        c = boot_stages.parse_container(data)
    except Exception:
        return None
    if not c or c.get("format") != "mtk_image" or c.get("payload_offset") is not None:
        return None
    hsz, field = c.get("header_size_field"), c.get("payload_size_field")
    if not all(isinstance(v, int) and not isinstance(v, bool) for v in (hsz, field)):
        return None
    if 0x38 <= hsz <= 0x10000 and hsz % 4 == 0 and field > 0 and hsz + field > len(data):
        return c["format"], hsz + field, "payload size field"
    return None


def carve_verdict(data, arch, family):
    """Judge one image: a dict with is_full (True | False | None) and what decided it."""
    size = len(data)
    if family is None:
        prof, yardstick = CARVE_PROFILES[arch], "isa:" + arch
    else:
        prof = CARVE_YARDSTICKS.get(family)
        yardstick = ("family:" + family) if prof else None
    found = []
    by_strings = False
    if prof:
        for s in prof["strings"]:
            off = data.find(s)
            if off >= 0:
                found.append((s.decode(errors="replace"), hex(off)))
        by_strings = size >= prof["min_size"] and len(found) >= prof["need"]
    ext = container_extent(data)
    if ext is None and family is not None:
        ext = truncated_extent(data)      # a header that says "I am cut" is evidence too
    by_header = bool(ext and size >= ext[1])
    note = None
    if by_strings or by_header:
        is_full = True
    elif prof or ext:
        is_full = False
    else:
        is_full = None
        note = (f"family '{family}' has no string/size yardstick and the image carries no "
                "recognised container header - undetermined, not a carve")
    return {"is_full": is_full, "size": size, "prof": prof, "yardstick": yardstick,
            "found": found, "ext": ext, "by_strings": by_strings, "by_header": by_header,
            "note": note}


def carve_check(path):
    data = open(path, "rb").read()
    v = carve_verdict(data, ARCH, FAMILY)
    prof, size, ext = v["prof"], v["size"], v["ext"]
    print(f"arch: {ARCH}")
    if FAMILY is not None:
        print(f"family: {FAMILY}")
        print(f"yardstick: {v['yardstick'] or 'none'}")
    print(f"size: {size} ({size // 1024} KB" + (f", threshold {prof['min_size'] // 1024} KB or more)" if prof else ")"))
    if prof:
        print(f"found_strings: {v['found']}  (threshold {prof['need']} or more)")
    if ext:
        print(f"container: {ext[0]}, range the header requires {ext[1]} B ({ext[2]}), file {size} B → "
              + ("present" if v["by_header"] else "short (partial extraction suspected)"))
    is_full = v["is_full"]
    print("is_full: " + ("null" if is_full is None else str(is_full)))
    if is_full:
        print("is_full_basis: "
              "" + ("container header" if v["by_header"] and not v["by_strings"] else "string yardstick"))
    if v["note"]:
        print(f"is_full_note: {v['note']}")


def score_entry(path, off):
    data = open(path, "rb").read()
    chunk = data[off:off + 0x100]
    md = _md()
    isa = "thumb" if ARCH == "arm32" else None
    if ARCH == "arm32" and len(chunk) >= 4:
        w = struct.unpack_from("<I", chunk)[0]
        if (w & 0xFF000000) == 0xEA000000 or (w & 0xFFFFF000) == 0xE59FF000:
            md = _md_arm()
            md.skipdata = True
            isa = "arm"
    insns = list(md.disasm(chunk, off))
    text = "\n".join(f"{i.mnemonic} {i.op_str}" for i in insns)
    score = 0
    reasons = []
    if ARCH == "arm32":
        if "mrc" in text or "mcr" in text:
            score += 3
            reasons.append("CP15 mrc/mcr (+3)")
        if text.strip().startswith("b ") or "\nb " in text:
            score += 3
            reasons.append("vector b reset (+3)")
        if "cpsid" in text or "cpsr" in text:
            score += 2
            reasons.append("cpsid/CPSR (+2)")
        if any(i.mnemonic in ("b", "bl", "blx") for i in insns[-5:]):
            score += 1
            reasons.append("ends in b/bl (+1)")
        print(f"score: {score}/10  (arch=arm32, isa={isa})")
        for r in reasons:
            print(f"  {r}")
        print("--- first 0x40 disassembled ---")
        for ins in insns[:16]:
            print(f"  0x{ins.address:08x}: {ins.mnemonic:10s} {ins.op_str}")
        return
    if "msr vbar_el" in text:
        score += 3
        reasons.append("msr vbar_el (+3)")
    if "currentel" in text and ("b.eq" in text or "b.ne" in text):
        score += 3
        reasons.append("EL branch (+3)")
    if "msr scr_el3" in text or "msr sctlr_el" in text:
        score += 2
        reasons.append("msr scr/sctlr (+2)")
    if "daifset" in text:
        score += 1
        reasons.append("daifset (+1)")
    if any(i.mnemonic in ("b", "bl") for i in insns[-5:]):
        score += 1
        reasons.append("ends in b/bl (+1)")
    print(f"score: {score}/10")
    for r in reasons:
        print(f"  {r}")
    print("--- first 0x40 disassembled ---")
    for ins in insns[:16]:
        print(f"  0x{ins.address:08x}: {ins.mnemonic:10s} {ins.op_str}")


def main() -> int:
    global ARCH, FAMILY
    argv = sys.argv[1:]
    if any(a in ("-h", "--help") for a in argv):
        print(__doc__)
        return 0
    if "--arch" in argv:
        i = argv.index("--arch")
        ARCH = argv[i + 1] if i + 1 < len(argv) else "arm64"
        del argv[i:i + 2]
    if ARCH not in ("arm64", "arm32"):
        print(f"[bootweaver] disassemble: unknown --arch '{ARCH}' (arm64|arm32)", file=sys.stderr)
        return 1
    if "--family" in argv:
        i = argv.index("--family")
        fam = argv[i + 1].strip().lower() if i + 1 < len(argv) else ""
        if not fam or fam.startswith("--"):
            print("[bootweaver] disassemble: --family needs a family name (exynos|mediatek|generic ...)",
                  file=sys.stderr)
            return 1
        FAMILY = fam
        del argv[i:i + 2]
    commands = {
        "disasm": (4, lambda a: disasm(a[0], int(a[1], 0), int(a[2], 0), int(a[3], 0))),
        "xref": (2, lambda a: xref(a[0], a[1])),
        "find_xref_to": (3, lambda a: find_xref_to(a[0], int(a[1], 0), int(a[2], 0))),
        "carve_check": (1, lambda a: carve_check(a[0])),
        "score_entry": (2, lambda a: score_entry(a[0], int(a[1], 0))),
    }
    if not argv or argv[0] not in commands or len(argv) - 1 < commands[argv[0]][0]:
        print(__doc__, file=sys.stderr)
        return 1
    commands[argv[0]][1](argv[1:])
    return 0


if __name__ == "__main__":
    sys.exit(main())
