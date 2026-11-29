#!/usr/bin/env python3
"""boot_stages.py - derive the executable stage map of a bootloader container."""
import argparse
import json
import math
import os
import re
import struct
import sys
from collections import Counter
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib",)]
from common import profile_block, profile_path  # noqa: E402

A64 = {
    "mrs_currentel": (0xFFFFFFE0, 0xD5384240),
    "msr_vbar_el1":  (0xFFFFFFE0, 0xD518C000),
    "msr_vbar_el2":  (0xFFFFFFE0, 0xD51CC000),
    "msr_vbar_el3":  (0xFFFFFFE0, 0xD51EC000),
}
A64_ADR = (0x9F000000, 0x10000000)

ENC_MIN = 7.5      # entropy at or above this reads as encrypted/compressed
PLAIN_MAX = 5.0    # below this is text, tables or sparse data


def entropy(block):
    if not block:
        return 0.0
    counts = Counter(block)
    n = len(block)
    return -sum((c / n) * math.log2(c / n) for c in counts.values())


def classify(block):
    if not block or block == bytes(len(block)):
        return "zero"
    e = entropy(block)
    if e >= ENC_MIN:
        return "enc"
    if e < PLAIN_MAX:
        return "plain"
    return "mid"          # dense code reads here; so does light compression


def entropy_runs(data, grid):
    """Collapse the grid into labelled runs [start, end, label, max_entropy]."""
    runs, prev = [], None
    for off in range(0, len(data), grid):
        block = data[off:off + grid]
        label = classify(block)
        e = entropy(block)
        if label != prev:
            runs.append([off, off + len(block), label, e])
            prev = label
        else:
            runs[-1][1] = off + len(block)
            runs[-1][3] = max(runs[-1][3], e)
    return [{"start": a, "end": b, "label": label, "max_entropy": round(e, 2)}
            for a, b, label, e in runs]


def words(data):
    """Little-endian 32-bit words with their file offsets, 4-byte aligned."""
    for i in range(0, len(data) - 3, 4):
        yield i, int.from_bytes(data[i:i + 4], "little")


def find_entry_stubs_arm64(data, window=80):
    """A stage's reset stub, not every function that reads CurrentEL."""
    cur, vbar, adrs = [], {}, set()
    for off, w in words(data):
        m, v = A64["mrs_currentel"]
        if w & m == v:
            cur.append(off)
            continue
        for name in ("msr_vbar_el1", "msr_vbar_el2", "msr_vbar_el3"):
            m, v = A64[name]
            if w & m == v:
                vbar[off] = name
        m, v = A64_ADR
        if w & m == v:
            adrs.add(off)

    stubs = []
    for off in cur:
        near = {o: n for o, n in vbar.items() if -16 <= o - off <= window}
        if not near:
            continue                      # a getter, not a stub
        levels = sorted({n.split("_")[-1] for n in near.values()})
        has_adr = any(off - 24 <= a < off for a in adrs)
        stubs.append({
            "at": off,
            "vbar_writes": levels,
            "adr_before": has_adr,
            "stage_start": stub_start(data, off),
        })
    return stubs


def stub_start(data, mrs_off, back=32):
    """Walk back to the `b .+4` / `adr` preamble that opens the stub."""
    start = mrs_off
    for off in range(max(0, mrs_off - back), mrs_off, 4):
        w = int.from_bytes(data[off:off + 4], "little")
        if w & 0xFC000000 == 0x14000000:      # unconditional B
            start = off
            break
        m, v = A64_ADR
        if w & m == v:
            start = min(start, off)
    return start


def strings_in(data, lo, hi, minlen=8, limit=4000):
    out = []
    for m in re.finditer(rb"[ -~]{%d,}" % minlen, data[lo:hi]):
        out.append((lo + m.start(), m.group().decode("ascii", "replace")))
        if len(out) >= limit:
            break
    return out


def basefind(data, lo, hi, granule=0x1000, floor=0x1000):
    """Rank candidate load bases by how many in-image pointers they explain."""
    span = hi - lo
    vals = []
    for i in range(lo, max(lo, hi - 8), 8):
        v = int.from_bytes(data[i:i + 8], "little")
        if floor <= v < (1 << 32):
            vals.append(v)
    if not vals:
        return [], 0
    cands = {(v // granule) * granule for v in vals}
    scored = []
    for base in cands:
        n = sum(1 for v in vals if base <= v < base + span)
        if n:
            scored.append((n, base))
    scored.sort(reverse=True)
    return scored[:32], len(vals)


def anchor_check(data, lo, hi, base, zero_min=0x400):
    """Does a pointer from this region land where the file's padding starts?"""
    span = hi - lo
    hits = []
    for i in range(lo, max(lo, hi - 8), 8):
        v = int.from_bytes(data[i:i + 8], "little")
        if not (base <= v < base + span + (1 << 24)):
            continue
        off = lo + (v - base)
        if not (lo < off <= len(data) - zero_min):
            continue
        if data[off:off + zero_min] == bytes(zero_min):
            if off >= 4 and data[off - 4:off] != bytes(4):
                hits.append({"literal_at": i, "value": v, "file_offset": off})
    return hits


MIN_POINTERS = 8


def low_base_hint(data, lo, hi, sample=4000):
    """Do this stage's own branch targets stay inside the image?"""
    inside = outside = 0
    span = hi - lo
    for off in range(lo, min(hi, lo + sample * 4), 4):
        w = int.from_bytes(data[off:off + 4], "little")
        if w & 0xFC000000 != 0x94000000:        # BL imm26
            continue
        imm = w & 0x03FFFFFF
        if imm & (1 << 25):
            imm -= (1 << 26)
        target = (off - lo) + imm * 4
        if 0 <= target < span:
            inside += 1
        else:
            outside += 1
    if inside and inside >= outside * 3:
        return (f"all {inside} internal BL targets are inside the image - **base=0 may run**. "
                f"Disassemble a few call targets to confirm they are normal function prologues")
    return None


def derive_base(data, lo, hi):
    scored, total = basefind(data, lo, hi)
    if not scored:
        return {"load_base": None, "confidence": "none",
                "why": "no 64-bit value in this range looks like an address",
                "low_base_hint": low_base_hint(data, lo, hi)}
    best = []
    for n, base in scored[:12]:
        hits = anchor_check(data, lo, hi, base)
        best.append((len(hits), n, base, hits))
    best.sort(reverse=True)
    anchors, contained, base, hits = best[0]
    if anchors:
        return {
            "load_base": base,
            "confidence": "derived",
            "pointer_containment": round(contained / max(total, 1), 3),
            "anchors": hits[:4],
            "why": "a literal anchor lands exactly on the start of the file's zero padding (cross-check passed)",
        }
    contained, base = scored[0]
    if contained < MIN_POINTERS:
        return {
            "load_base": None,
            "confidence": "none",
            "why": (f"only {contained} pointers support the top candidate 0x{base:08x} "
                    f"(minimum {MIN_POINTERS}). Instruction encodings may look like addresses, so "
                    f"it is not offered even as a candidate"),
            "low_base_hint": low_base_hint(data, lo, hi),
        }
    return {
        "load_base": base,
        "confidence": "candidate",
        "pointer_containment": round(contained / max(total, 1), 3),
        "anchors": [],
        "why": "highest pointer containment but **anchor cross-check failed** - do not use it as a settled value",
    }


MTK_MAGIC = 0x58881688        # container header, first word
MTK_EXT_MAGIC = 0x58891689    # extension header inside it; carries the header size
GFH_MAGIC = b"MMM\x01"        # 0x014D4D4D little-endian
GFH_FILE_INFO = b"FILE_INFO"
EMMC_BOOT_ID = b"EMMC_BOOT"
BRLYT_ID = b"BRLYT"

GFH_SCAN = 0x2000             # how far past the payload start a GFH is looked for
SELF_RELOC_SCAN = 0x2000      # startup code window searched for the relocation stub
COPY_END_TOLERANCE = 192
MIN_STRONG_HITS = 8
CONTROL_RATIO = 3
CONTROL_SHIFTS = (4, 8, 0x10, 0x20, 0x100, 0x200, 0x400, 0x800, 0x1000)
GROUP_LABEL = {"self_relocation": "self-relocation stub", "gfh": "GFH load address",
               "pool": "literal pool landing"}


def u32(data, off):
    if off < 0 or off + 4 > len(data):
        return None
    return int.from_bytes(data[off:off + 4], "little")


def hx(v):
    return None if v is None else "0x%x" % v


def parse_container(data):
    """Recognise a vendor container header and where its payload starts."""
    magic = u32(data, 0)
    if magic == MTK_MAGIC:
        ev = ["magic 0x58881688 @0x0"]
        size = u32(data, 4)
        name = data[8:40].split(b"\0")[0].decode("ascii", "replace")
        ev.append("payload size field %s @0x4, image name '%s'" % (hx(size), name))
        c = {"format": "mtk_image", "magic": hx(magic), "name": name,
             "payload_offset": None, "header_size_field": None,
             "payload_size_field": size, "confidence": "unconfirmed",
             "evidence": ev}
        if u32(data, 0x30) != MTK_EXT_MAGIC:
            ev.append("no extended header magic 0x58891689 @0x30 - payload start undetermined")
            return c
        hsz = u32(data, 0x34)
        ev.append("extended header 0x58891689 @0x30, header size field %s @0x34" % hx(hsz))
        ok = hsz is not None and 0x38 <= hsz <= min(0x10000, len(data)) and hsz % 4 == 0
        c["header_size_field"] = hsz
        if not ok:
            ev.append("header size field is outside the header range - payload start undetermined")
            return c
        if size is not None and hsz + size > len(data):
            ev.append("header size + payload size exceeds the file (truncated file?) - payload start undetermined")
            return c
        c["payload_offset"] = hsz
        c["confidence"] = "derived"
        ev.append("payload = file @%s, %s bytes" % (hx(hsz), hx(size)))
        return c
    if data[:len(EMMC_BOOT_ID)] == EMMC_BOOT_ID:
        ev = ["identifier EMMC_BOOT @0x0"]
        hsz = u32(data, 0x10)
        c = {"format": "emmc_boot", "magic": "EMMC_BOOT", "name": "",
             "payload_offset": None, "header_size_field": hsz,
             "payload_size_field": None, "confidence": "unconfirmed",
             "evidence": ev}
        ev.append("header size field %s @0x10" % hx(hsz))
        if hsz is None or not (0x20 <= hsz <= min(0x10000, len(data) - 4)) or hsz % 4:
            ev.append("header size field is outside the header range - payload start undetermined")
            return c
        tag = data[hsz:hsz + len(BRLYT_ID)]
        if tag == BRLYT_ID:
            ev.append("BRLYT at that offset - confirmed as payload start")
        elif data[hsz:hsz + 4] == GFH_MAGIC:
            ev.append("GFH at that offset - confirmed as payload start")
        else:
            ev.append("no BRLYT/GFH confirmed at that offset - payload start undetermined")
            return c
        c["payload_offset"] = hsz
        c["confidence"] = "derived"
        return c
    return None


def find_gfh(data, lo):
    """A GFH FILE_INFO block, located relative to the payload start."""
    end = min(len(data) - 0x38, lo + GFH_SCAN)
    pos = lo
    while True:
        i = data.find(GFH_MAGIC, pos, end + 4)
        if i < 0 or i > end:
            return None
        if i % 4 == 0 and data[i + 8:i + 8 + len(GFH_FILE_INFO)] == GFH_FILE_INFO:
            break
        pos = i + 1
    size = int.from_bytes(data[i + 4:i + 6], "little")
    if size < 0x38:
        return None
    g = {"file_offset": i, "payload_relative": i - lo, "size": size,
         "file_type": int.from_bytes(data[i + 0x18:i + 0x1A], "little"),
         "load_addr": u32(data, i + 0x1C), "file_len": u32(data, i + 0x20),
         "max_size": u32(data, i + 0x24), "content_offset": u32(data, i + 0x28),
         "sig_len": u32(data, i + 0x2C), "jump_offset": u32(data, i + 0x30)}
    return g


def _imm_rot(w):
    """ARM data-processing immediate: 8 bits rotated right by 2*rot."""
    imm8, rot = w & 0xFF, ((w >> 8) & 0xF) * 2
    if not rot:
        return imm8
    return ((imm8 >> rot) | (imm8 << (32 - rot))) & 0xFFFFFFFF


def _ldr_pc_target(i, w):
    """Byte offset of the literal an ARM `ldr rX, [pc, #imm]` at word i reads."""
    imm = w & 0xFFF
    return 4 * i + 8 + (imm if w & 0x00800000 else -imm)


def find_self_relocation_arm32(words):
    """The stub a self-relocating image starts with:"""
    out = []
    lim = min(len(words), SELF_RELOC_SCAN // 4)
    for i in range(lim - 5):
        a = words[i]
        if a & 0xFFFF0FFF != 0xE1A0000F:                   # mov rX, pc
            continue
        rx = (a >> 12) & 0xF
        sub = cmp_ = beq = None
        ldrs = []
        for j in range(i + 1, min(i + 9, len(words))):
            b = words[j]
            if (b & 0xFFF00000) == 0xE2400000 and (b >> 16) & 0xF == rx \
                    and (b >> 12) & 0xF == rx and sub is None:
                sub = j
            elif (b & 0xFF7F0000) == 0xE51F0000:
                ldrs.append(j)
            elif (b & 0xFFF0FFF0) == 0xE1500000 and cmp_ is None:
                cmp_ = j
            elif (b & 0xFF000000) == 0x0A000000 and cmp_ is not None:
                beq = j
                break
        if sub is None or cmp_ is None or beq is None:
            continue
        c = words[cmp_]
        regs = {(c >> 16) & 0xF, c & 0xF}
        if rx not in regs:
            continue
        ry = (regs - {rx}).pop() if len(regs) == 2 else None
        ldr = next((j for j in ldrs if j < cmp_ and (words[j] >> 12) & 0xF == ry), None)
        if ldr is None:
            continue
        lit = _ldr_pc_target(ldr, words[ldr])
        if lit % 4 or not 0 <= lit // 4 < len(words):
            continue
        rec = {"at": 4 * i, "literal_at": lit, "base": words[lit // 4],
               "sub_imm": _imm_rot(words[sub]),
               "stub_offset_ok": _imm_rot(words[sub]) == 4 * i + 8,
               "copy_end": None, "copy_end_at": None, "post_entry": None}
        for j in range(beq + 1, min(beq + 13, len(words))):
            b = words[j]
            if (b & 0xFF7F0000) != 0xE51F0000:
                continue
            rz = (b >> 12) & 0xF
            for k in range(j + 1, min(j + 9, len(words))):
                d = words[k]
                if (d & 0xFFF0FFF0) == 0xE1500000 \
                        and (d >> 16) & 0xF == ry and d & 0xF == rz:
                    t = _ldr_pc_target(j, b)
                    if t % 4 == 0 and 0 <= t // 4 < len(words):
                        rec["copy_end_at"], rec["copy_end"] = t, words[t // 4]
                    break
            if rec["copy_end"] is not None:
                break
        for j in range(beq + 1, min(beq + 20, len(words) - 1)):
            b, d = words[j], words[j + 1]
            if (b & 0xFF7F0000) == 0xE51F0000 and (d & 0xFFFFFFF0) == 0xE12FFF10 \
                    and d & 0xF == (b >> 12) & 0xF:
                t = _ldr_pc_target(j, b)
                if t % 4 == 0 and 0 <= t // 4 < len(words):
                    rec["post_entry"] = words[t // 4]
                break
        out.append(rec)
    return out


def payload_words(data, lo):
    """The payload's 32-bit words, without the 0x00/0xFF tail that pads a flash image."""
    p = data[lo:]
    used = (len(p.rstrip(b"\x00\xff")) + 3) // 4 * 4
    return struct.unpack_from("<%dI" % (min(used, len(p) // 4 * 4) // 4), p)


def _is_branch_arm(w):
    return (w & 0xFF000000) == 0xEA000000


def _is_ldr_pc(w):
    return (w & 0xFF7FF000) == 0xE51FF000


def find_vector_tables(words, base_off=0):
    """8-slot ARM exception vector tables: reset ... FIQ, each a `b` or `ldr pc`."""
    n = len(words)
    out = []
    for i in range(0, n - 7, 8):                           # 32-byte aligned (VBAR)
        slots = words[i:i + 8]
        ok = True
        for k, w in enumerate(slots):
            if k == 5:
                continue
            if not (_is_branch_arm(w) or _is_ldr_pc(w)):
                ok = False
                break
            if _is_branch_arm(w):
                imm = w & 0x00FFFFFF
                if imm & 0x800000:
                    imm -= 1 << 24
                tgt = 4 * (i + k) + 8 + imm * 4
                if not 0 <= tgt < 4 * n:
                    ok = False
                    break
        if ok:
            out.append(base_off + 4 * i)
    return out


def _sysinsn(w):
    """CP15 transfer, or MSR/MRS of the CPSR: what a crt0 does before anything else."""
    if (w & 0x0F000F10) == 0x0E000F10 and (w >> 8) & 0xF == 0xF:
        return True
    return (w & 0x0FB0FFF0) == 0x0120F000 or (w & 0x0FB0F000) == 0x0320F000 \
        or (w & 0x0FBF0FFF) == 0x010F0000


def _crt0_at(words, i):
    """Is the code at word i a crt0: startup that sets up CP15/CPSR right away?"""
    if not 0 <= i < len(words):
        return False
    if _is_branch_arm(words[i]):
        imm = words[i] & 0x00FFFFFF
        if imm & 0x800000:
            imm -= 1 << 24
        j = i + 2 + imm
        return 0 <= j < len(words) and sum(1 for w in words[j:j + 64] if _sysinsn(w)) >= 2
    return sum(1 for w in words[i:i + 8] if _sysinsn(w)) >= 2


def find_entry_stubs_arm32(data, lo, words, gfh=None):
    """Where an AArch32 stage can be entered, strongest first."""
    stubs = []
    if gfh and gfh.get("jump_ok"):
        idx = (gfh["entry_file_offset"] - lo) // 4
        w = words[idx] if 0 <= idx < len(words) else None
        arm = w is not None and (_is_branch_arm(w) or _is_ldr_pc(w) or _crt0_at(words, idx))
        stubs.append({"at": gfh["entry_file_offset"], "kind": "gfh_jump",
                      "isa": "arm" if arm else None, "stage_start": lo,
                      "declared_pc": hx(gfh["declared_pc"]),
                      "skipped_zero_words": gfh["skipped_zero_words"]})
    tables = find_vector_tables(words, lo)
    for t in tables[:16]:                      # ascending, so one at the payload start is listed
        stubs.append({"at": t, "kind": "vector_table", "isa": "arm",
                      "stage_start": lo, "at_payload_start": t == lo})
    if words and lo not in tables and _crt0_at(words, 0):
        stubs.append({"at": lo, "kind": "crt0", "isa": "arm", "stage_start": lo})
    return stubs


def pick_entry(stubs, lo):
    for s in stubs:
        if s["kind"] == "gfh_jump":
            return s
    for s in stubs:
        if s["kind"] == "vector_table" and s["at"] == lo:
            return s
    for s in stubs:
        if s["kind"] == "crt0":
            return s
    return None


def pool_index(p):
    """Everything the literal-pool anchor needs, computed once per payload."""
    n = len(p) // 4 * 4
    words = struct.unpack_from("<%dI" % (n // 4), p)
    halves = struct.unpack_from("<%dH" % (n // 2), p)
    lits, jumps = set(), set()
    for i, a in enumerate(words):                          # ARM ldr rX, [pc, #imm]
        if a >> 28 == 0xF or (a & 0x0F7F0000) != 0x051F0000:
            continue
        t = _ldr_pc_target(i, a)
        if t % 4 or not 0 <= t <= n - 4:
            continue
        lits.add(t)
        rd = (a >> 12) & 0xF
        if rd == 15:
            jumps.add(t)
            continue
        for b in words[i + 1:i + 4]:                       # ... then bx/blx/mov pc, rX
            if ((b & 0x0FFFFFD0) == 0x012FFF10 and b & 0xF == rd) \
                    or ((b & 0x0FFFFFF0) == 0x01A0F000 and b & 0xF == rd):
                jumps.add(t)
                break
    for j, h in enumerate(halves):                         # Thumb ldr rd, [pc, #imm8*4]
        if h & 0xF800 != 0x4800:
            continue
        t = ((2 * j + 4) & ~3) + (h & 0xFF) * 4
        if t > n - 4:
            continue
        lits.add(t)
        rd = (h >> 8) & 7
        for h2 in halves[j + 1:j + 4]:
            if (h2 & 0xFF07) in (0x4700, 0x4780) and (h2 >> 3) & 0xF == rd:
                jumps.add(t)
                break
    a_pro = {4 * i for i, w in enumerate(words)
             if (w & 0xFFFF4000) == 0xE92D4000 or w in (0xE52DE004, 0xE1A0C00D)}
    t_pro = {2 * j for j, h in enumerate(halves)
             if ((h & 0xFF00) == 0xB500
                 or (h == 0xE92D and j + 1 < len(halves) and halves[j + 1] & 0x4000))
             and not (j and halves[j - 1] >> 11 in (0x1D, 0x1E, 0x1F))}
    strs = {m.start() for m in re.finditer(
        rb"(?:(?<=\x00)|(?<!.))[\x20-\x7e\t\r\n]{4,}(?=\x00)", p[:n], re.S)
        if len(re.findall(rb"[A-Za-z]", m.group()[:96])) >= 3}
    return {"n": n, "words": words, "lits": sorted((t, words[t // 4]) for t in lits),
            "jumps": jumps, "a_pro": a_pro, "t_pro": t_pro, "strs": strs}


def landing(idx, base):
    inr = strings = prologues = jump_hits = 0
    for t, v in idx["lits"]:
        o = (v & ~1) - base
        if not 0 <= o < idx["n"]:
            continue
        inr += 1
        if (v - base) in idx["strs"]:
            strings += 1
            hit = True
        elif (v & 1 and o in idx["t_pro"]) or (not v & 1 and o in idx["a_pro"]):
            prologues += 1
            hit = True
        else:
            hit = False
        if hit and t in idx["jumps"]:
            jump_hits += 1
    return {"pointers": inr, "strings": strings, "prologues": prologues,
            "jump_literal_hits": jump_hits, "hits": strings + prologues}


def landing_verdict(idx, base, shifts):
    """Does the pool support `base`, measured against bases it should not support?"""
    at = landing(idx, base)
    ctl = [landing(idx, b) for b in {base + s for d in shifts for s in (d, -d)}
           if b > 0 and b != base]
    worst = max((c["hits"] for c in ctl), default=0)
    worst_jump = max((c["jump_literal_hits"] for c in ctl), default=0)
    pool = at["hits"] >= MIN_STRONG_HITS and at["hits"] >= CONTROL_RATIO * worst
    jump = at["jump_literal_hits"] >= 1 and worst_jump == 0
    at.update({"control_max_hits": worst, "control_max_jump_literal_hits": worst_jump,
               "controls": len(ctl), "passed": pool or jump,
               "strength": "pool" if pool else ("jump_literal" if jump else None)})
    return at


def derive_base_arm32(data, lo, container, gfh):
    """Load base of an AArch32 payload, accepted only on two converging anchors."""
    p = data[lo:]
    used = len(p.rstrip(b"\x00\xff"))
    idx = pool_index(p[:used])
    declared = []                                         # candidates, valid or not

    for r in find_self_relocation_arm32(idx["words"]):
        psize = (container or {}).get("payload_size_field")
        diff = None
        if r["copy_end"] is not None and psize is not None:
            diff = abs((r["copy_end"] - r["base"]) - psize)
        why_not = []
        if not r["stub_offset_ok"]:
            why_not.append("the stub's sub #imm (%s) differs from stub offset+8 (%s) - the literal is not the link "
                           "address of the payload start"
                           % (hx(r["sub_imm"]), hx(r["at"] + 8)))
        if r["copy_end"] is None:
            why_not.append("no copy-end literal found")
        elif psize is None:
            why_not.append("no payload size in the container header, so the copy end cannot be compared")
        elif diff > COPY_END_TOLERANCE:
            why_not.append("copy end - link address (%s) differs from the header payload size (%s) by %d B (tolerance "
                           "%d B)"
                           % (hx(r["copy_end"] - r["base"]), hx(psize), diff, COPY_END_TOLERANCE))
        declared.append({
            "group": "self_relocation", "base": r["base"], "valid": not why_not,
            "kinds": ["self_relocation_literal", "copy_end_minus_header_size"],
            "detail": {"kind": "self_relocation_literal", "stub_file_offset": lo + r["at"],
                       "literal_file_offset": lo + r["literal_at"], "value": hx(r["base"]),
                       "copy_end_file_offset": (lo + r["copy_end_at"]
                                                if r["copy_end_at"] is not None else None),
                       "copy_end": hx(r["copy_end"]), "header_payload_size": hx(psize),
                       "copy_end_minus_header_size": diff,
                       "post_relocation_entry": hx(r["post_entry"]),
                       "sub_imm": hx(r["sub_imm"]), "stub_offset_ok": r["stub_offset_ok"],
                       "rejected": why_not or None}})

    shifts = list(CONTROL_SHIFTS) + [lo]
    if gfh:
        why_not = []
        n = len(data) - lo
        bg = gfh["load_addr"] - gfh["payload_relative"] if gfh["load_addr"] else None
        if bg is None or bg < 0:
            why_not.append("no GFH load address, or it is negative relative to the payload start")
        elif not (bg <= gfh["load_addr"] + gfh["jump_offset"] < bg + n):
            why_not.append("GFH entry (load address + jump offset) is outside the payload")
        if gfh["file_len"] is None or gfh["file_offset"] + gfh["file_len"] > len(data):
            why_not.append("GFH file length exceeds the file")
        shifts.append(gfh["payload_relative"])
        declared.append({
            "group": "gfh", "base": bg if bg is not None and bg >= 0 else None,
            "valid": not why_not and bg is not None, "kinds": ["gfh_load_addr"],
            "detail": {"kind": "gfh_load_addr", "gfh_file_offset": gfh["file_offset"],
                       "gfh_payload_offset": gfh["payload_relative"],
                       "load_addr": hx(gfh["load_addr"]),
                       "value": hx(bg) if bg is not None and bg >= 0 else None,
                       "rejected": why_not or None}})

    support = {}
    for c in declared:
        if c["base"] is None:
            continue
        s = support.setdefault(c["base"], {"groups": {}, "landing": None})
        if c["valid"]:
            s["groups"][c["group"]] = c
    for b, s in support.items():
        s["landing"] = landing_verdict(idx, b, shifts)
        if s["landing"]["passed"]:
            detail = {k: v for k, v in s["landing"].items() if k != "passed"}
            s["groups"]["pool"] = {"group": "pool", "kinds": ["literal_pool_landing"],
                                   "detail": dict(kind="literal_pool_landing", value=hx(b), **detail)}

    ranked = sorted(support.items(), key=lambda kv: -len(kv[1]["groups"]))
    cands = [{"base": hx(b), "anchors": [k for g in s["groups"].values() for k in g["kinds"]],
              "groups": len(s["groups"]), "landing": s["landing"]} for b, s in ranked]
    rejected = [c["detail"] for c in declared if not c["valid"]]
    winner = None
    why = None
    anchors = []
    if not declared:
        why = ("no self-relocation stub and no GFH, so there is no declared anchor to offer a candidate - "
               "the literal pool alone does not propose a load base")
    elif ranked and len(ranked[0][1]["groups"]) >= 2:
        top = ranked[0][1]
        tied = [b for b, s in ranked[1:] if len(s["groups"]) >= 2]
        valid_bases = {c["base"] for c in declared if c["valid"]}
        if tied:
            why = "two or more anchors converge on different values - candidates: " + ", ".join(
                hx(b) for b in [ranked[0][0]] + tied)
        elif valid_bases - {ranked[0][0]}:
            why = ("two anchors converge on %s but another valid anchor points at %s - mismatch"
                   % (hx(ranked[0][0]), ", ".join(hx(b) for b in sorted(valid_bases - {ranked[0][0]}))))
        else:
            winner = ranked[0][0]
            anchors = [g["detail"] for g in top["groups"].values()]
    if winner is None and why is None:
        why = ("independent anchors do not converge on one value (at most %d) - not settled"
               % (len(ranked[0][1]["groups"]) if ranked else 0))
    if winner is None:
        return {"load_base": None, "confidence": "unconfirmed", "anchors": [],
                "candidates": cands, "rejected_anchors": rejected, "why": why}
    kinds = [k for g in support[winner]["groups"].values() for k in g["kinds"]]
    return {"load_base": winner, "load_base_hex": hx(winner), "confidence": "cross_checked",
            "anchor_kinds": kinds, "anchors": anchors, "candidates": cands,
            "rejected_anchors": rejected,
            "why": "%d independent anchors converge on %s: %s"
                   % (len(support[winner]["groups"]), hx(winner),
                      ", ".join("%s(%s)" % (GROUP_LABEL[g], "+".join(c["kinds"]))
                                for g, c in support[winner]["groups"].items()))}


def entry_from_gfh(data, lo, gfh):
    """GFH-declared entry: load address + jump offset, then past leading zero words."""
    if not gfh["load_addr"] or gfh["jump_offset"] is None:
        gfh["jump_ok"] = False
        return
    declared = gfh["load_addr"] + gfh["jump_offset"]
    off = gfh["file_offset"] + gfh["jump_offset"]
    skipped = 0
    while skipped < 4 and u32(data, off) == 0:
        off += 4
        skipped += 1
    gfh.update({"jump_ok": u32(data, off) is not None and off < len(data),
                "declared_pc": declared, "entry_file_offset": off,
                "skipped_zero_words": skipped})


def entry_disasm(data, off, pc, count=4):
    try:
        import capstone
    except ImportError:
        return []
    md = capstone.Cs(capstone.CS_ARCH_ARM, capstone.CS_MODE_ARM)
    out = []
    for i in md.disasm(data[off:off + 4 * count], pc):
        out.append("%s %s" % (i.mnemonic, i.op_str))
        if i.mnemonic in ("b", "bl", "bx", "blx") or \
                (i.mnemonic == "ldr" and i.op_str.startswith("pc,")):
            break
    return out


def label_region(strs, hints):
    """Name a region from what it says about itself. Unknown stays unknown."""
    joined = " ".join(s for _, s in strs[:600]).lower()
    scores = {}
    for name, keys in hints.items():
        hit = sum(1 for k in keys if k.lower() in joined)
        if hit:
            scores[name] = hit
    if not scores:
        return None, {}
    top = max(scores.items(), key=lambda kv: kv[1])
    return top[0], scores


DEFAULT_HINTS = {
    "first_stage": ["loading", "rx done", "header fail", "preloader", "bl1"],
    "dram_init":   ["dmc", "dram", "mif", "lpddr", "ddr", "training"],
    "bootloader":  ["autoboot", "following commands", "s-boot", "little kernel",
                    "fastboot", "board_power_off", "boot linux"],
    "secure_os":   ["teegris", "sec_os", "trusty", "tzsw"],
    "el3_monitor": ["unhandled kernel synchronous exception", "esr_el1",
                    "runtime service", "smc_handler"],
    "crypto":      ["cryptomanager", "crypto_operation", "rpmb"],
    "power_fw":    ["enter_wfi", "nvic", "acpm", "dvfs"],
}


def load_profile_hints(profile):
    """Profile stage_hints override the defaults; a missing profile is not an error."""
    if not profile:
        return DEFAULT_HINTS
    try:
        text = profile_path(profile).read_text(encoding="utf-8")
    except OSError:
        return DEFAULT_HINTS
    return {**DEFAULT_HINTS, **profile_block(text, "stage_hints")}


def split_at_encryption(lo, hi, runs, grid):
    enc = [r for r in runs if r["label"] == "enc"
           and r["end"] > lo and r["start"] < hi]
    if not enc:
        return [(lo, hi, "exec")]

    cut = max(min(r["start"] for r in enc), lo)
    if cut - lo < grid:
        return [(lo, hi, "encrypted")]
    if hi - cut < grid:
        return [(lo, hi, "exec")]
    return [(lo, cut, "exec"), (cut, hi, "encrypted")]


def encrypted_bytes_in(runs, lo, hi):
    return sum(min(r["end"], hi) - max(r["start"], lo)
               for r in runs if r["label"] == "enc" and r["end"] > lo and r["start"] < hi)


def v2_fields(stage, lo, arch, origin, partition, container, entered_by):
    """Schema v2 additions. Every v1 field is left exactly as it was."""
    base = stage.get("base") or {}
    lb, off = base.get("load_base"), stage.get("entry_pc_file_offset")
    runnable = stage["state"] == "exec" and lb is not None and off is not None
    derived = base.get("confidence") == "derived"
    stage.update({
        "arch": arch,
        "origin": origin,
        "entered_by": entered_by,
        "entry_pc": hx(lb + (off - lo)) if runnable else None,
        "anchors": ["bss_zero_padding"] if derived else [],
        "confidence": "derived" if derived else "unconfirmed",
        "container": container,
    })
    if partition:
        stage["partition"] = partition


def build_map_arm32(data, runs, hints, grid, origin, partition):
    container = parse_container(data)
    notes = []
    if container is None:
        container = {"format": "unknown", "magic": hx(u32(data, 0)), "name": "",
                     "payload_offset": None, "header_size_field": None,
                     "payload_size_field": None, "confidence": "unconfirmed",
                     "evidence": ["matches no known container header (MTK 0x58881688, EMMC_BOOT)"]}
    lo = container["payload_offset"]
    if lo is None:
        lo = 0
        notes.append("the container payload start is undetermined, so derivation started at the file start - "
                     "container.confidence=unconfirmed")

    words = payload_words(data, lo)
    gfh = find_gfh(data, lo)
    container["gfh"] = None
    if gfh:
        entry_from_gfh(data, lo, gfh)
        container["gfh"] = {"file_offset": gfh["file_offset"],
                            "payload_offset": gfh["payload_relative"],
                            "load_addr": hx(gfh["load_addr"]), "file_len": hx(gfh["file_len"]),
                            "jump_offset": hx(gfh["jump_offset"])}
        container["evidence"].append(
            "GFH FILE_INFO @%s (payload+%s), load address %s, jump offset %s"
            % (hx(gfh["file_offset"]), hx(gfh["payload_relative"]),
               hx(gfh["load_addr"]), hx(gfh["jump_offset"])))
    stubs = find_entry_stubs_arm32(data, lo, words, gfh)
    entry = pick_entry(stubs, lo)

    result = {
        "schema_version": 2,
        "image_size": len(data),
        "arch": "arm32",
        "arch_supported": entry is not None,
        "container": container,
        "grid": grid,
        "entropy_runs": [r for r in runs if r["end"] - r["start"] >= grid],
        "encrypted_total": sum(r["end"] - r["start"] for r in runs if r["label"] == "enc"),
        "entry_stubs": stubs,
        "stages": [],
        "notes": notes,
    }
    if entry is None:
        result["notes"].append(
            "arch=arm32: no entry signature found (GFH entry, vector table at payload start, crt0). "
            "No stage was derived, so stop with BLOCKED_ARCH - this is not 'no stage'.")
        return result

    base = derive_base_arm32(data, lo, container, gfh)
    runnable = base["confidence"] == "cross_checked"
    off = entry["at"]
    strs = strings_in(data, lo, len(data))
    name, scores = label_region(strs, hints)
    if name and scores.get(name, 0) < 2:
        name = None
    if container.get("name"):
        name = re.sub(r"[^A-Za-z0-9_]", "_", container["name"]) or name
    stage = {
        "index": 0,
        "name": name or "stage0",
        "identified": bool(name),
        "file_range": [lo, len(data)],
        "size": len(data) - lo,
        "state": "exec" if runnable else "unconfirmed",
        "entry_pc_file_offset": off,
        "entry_kind": entry["kind"],
        "entry_isa": entry.get("isa"),
        "vbar_writes": [],
        "encrypted_bytes": encrypted_bytes_in(runs, lo, len(data)),
        "base": base,
        "evidence": {
            "label_scores": scores,
            "sample_strings": [s for _, s in strs[:6]],
            "entry_disasm": (entry_disasm(data, off, base["load_base"] + off - lo)
                             if runnable else []),
        },
    }
    v2_fields(stage, lo, "aarch32", origin, partition, container,
              "reset" if origin == "container" else "branch")
    stage["anchors"] = base.get("anchor_kinds", [])
    stage["confidence"] = base["confidence"]
    result["stages"].append(stage)
    if not runnable:
        result["notes"].append(
            "stage0: load base undetermined - %s. Left as state=unconfirmed and not added to the "
            "runnable stages (candidates in base.candidates)." % base["why"])
    if stage["encrypted_bytes"] * 2 > stage["size"]:
        result["notes"].append(
            "stage0: more than half of the payload is high entropy (encrypted or compressed). "
            "The entry was found in the plaintext head, but whether the rest runs is not confirmed.")
    return result


def build_map(data, arch, hints, grid, origin="container", partition=None):
    runs = entropy_runs(data, grid)
    if arch == "arm32":
        return build_map_arm32(data, runs, hints, grid, origin, partition)
    container = parse_container(data)
    stubs = find_entry_stubs_arm64(data)

    stages = []
    bounds = sorted({s["stage_start"] for s in stubs})
    edges = [0] + bounds + [len(data)]
    for span_lo, span_hi in zip(edges, edges[1:], strict=False):
        if span_hi - span_lo < grid:
            continue
        for lo, hi, state in split_at_encryption(span_lo, span_hi, runs, grid):
            if hi - lo < grid:
                continue
            strs = strings_in(data, lo, hi)
            name, scores = label_region(strs, hints)
            enc_bytes = encrypted_bytes_in(runs, lo, hi)
            entry = next((s for s in stubs if s["stage_start"] == lo), None)
            i = len(stages)
            stage = {
                "index": i,
                "name": name or f"stage{i}",
                "identified": bool(name),
                "file_range": [lo, hi],
                "size": hi - lo,
                "state": state,
                "entry_pc_file_offset": entry["stage_start"] if entry else None,
                "vbar_writes": entry["vbar_writes"] if entry else [],
                "encrypted_bytes": enc_bytes,
                "evidence": {
                    "label_scores": scores,
                    "sample_strings": [s for _, s in strs[:6]],
                },
            }
            if state == "exec":
                stage.update({"base": derive_base(data, lo, hi)})
            v2_fields(stage, lo, "aarch64", origin, partition, container,
                      "reset" if i == 0 and origin == "container" else "branch")
            stages.append(stage)

    notes = []
    if container:
        notes.append("container header %s recognised (payload @%s). The arm64 stage range still "
                     "starts at the file start." % (container["magic"], hx(container["payload_offset"])))
    return {
        "schema_version": 2,
        "image_size": len(data),
        "arch": arch,
        "arch_supported": True,
        "container": container,
        "grid": grid,
        "entropy_runs": [r for r in runs if r["end"] - r["start"] >= grid],
        "encrypted_total": sum(r["end"] - r["start"] for r in runs if r["label"] == "enc"),
        "entry_stubs": stubs,
        "stages": stages,
        "notes": notes,
    }


DETECT_SCAN_MAX = 16 << 20       # bytes of the image the scans look at
PATTERN_MIN_HITS = 16            # a pattern class needs at least this many hits ...
PATTERN_MARGIN = 16              # ... and this many times what random bytes would give

A64_PATTERNS = ((0xFFC07FFF, (0xA9807BFD, 0xA9007BFD, 0xA8C07BFD, 0xA9407BFD)),   # stp/ldp x29,x30,[sp..]
                (0xFFFFFC1F, (0xD65F0000, 0xD63F0000)))                           # ret xN / blr xN
A32_PATTERNS = ((0xFFFF4000, (0xE92D4000,)),                                      # push {..,lr}
                (0xFFFF8000, (0xE8BD8000,)),                                      # pop {..,pc}
                (0xFFFFFFFF, (0xE12FFF1E, 0xE49DF004, 0xE1A0F00E)))               # bx lr / pop {pc} / mov pc,lr


def _word_hits(words, patterns):
    hits = 0
    for w in words:
        for mask, vals in patterns:
            if (w & mask) in vals:
                hits += 1
                break
    return hits


def _word_chance(patterns):
    return sum(len(vals) * 2.0 ** -bin(mask).count("1") for mask, vals in patterns)


def pattern_stats(data, lo, words):
    """How often each ISA's own prologue/return encodings occur, against what random bytes would give."""
    def entry(hits, expected):
        return {"hits": hits, "expected": round(expected, 2),
                "present": hits >= max(PATTERN_MIN_HITS, PATTERN_MARGIN * expected)}
    return {"words": len(words),
            "a64": entry(_word_hits(words, A64_PATTERNS), len(words) * _word_chance(A64_PATTERNS)),
            "a32": entry(_word_hits(words, A32_PATTERNS), len(words) * _word_chance(A32_PATTERNS))}


def detect_arch(data):
    """The ISA the image's first stage is entered in: arm32, arm64 or unknown, and why."""
    basis = []

    def result(arch, sig, conf):
        return {"arch": arch, "entry_signature": sig, "basis": basis, "confidence": conf}

    if len(data) < 32:
        basis.append("the file is only %d bytes, so there is no basis to judge the architecture" % len(data))
        return result("unknown", "none", "unconfirmed")

    container = parse_container(data)
    lo = 0
    if container is None:
        basis.append("matches no known container header (MTK 0x58881688, EMMC_BOOT) - the file start is taken as "
                     "payload start")
    else:
        if container["payload_offset"] is not None:
            lo = container["payload_offset"]
        basis.append("container %s (magic %s), payload start %s [%s] - a container header does not state the "
                     "architecture, so it is not counted as evidence and only sets the payload start"
                     % (container["format"], container["magic"],
                        hx(container["payload_offset"]) or "undetermined", container["confidence"]))
        if container["payload_offset"] is None:
            basis.append("payload start undetermined, so the search started at the file start")

    words = payload_words(data[:lo + DETECT_SCAN_MAX], lo)
    if len(data) > lo + DETECT_SCAN_MAX:
        basis.append("the image exceeds %d MiB, only the first %d MiB were "
                     "scanned" % (DETECT_SCAN_MAX >> 20, DETECT_SCAN_MAX >> 20))

    sig32 = []
    gfh = find_gfh(data, lo)
    if gfh:
        entry_from_gfh(data, lo, gfh)
    stubs = find_entry_stubs_arm32(data, lo, words, gfh)
    for s in stubs:
        if s["kind"] == "gfh_jump":
            if s["isa"] == "arm":
                sig32.append(("header", "gfh",
                              "the word at entry %s declared by GFH FILE_INFO @%s (file @%s) decodes as an ARM-state "
                              "branch/ldr pc/crt0"
                              % (s["declared_pc"], hx(gfh["file_offset"]), hx(s["at"]))))
                if _crt0_at(words, (s["at"] - lo) // 4):
                    sig32.append(("entry_code", "gfh",
                                  "the code that entry reaches sets CP15/CPSR at once (crt0)"))
            else:
                basis.append("GFH @%s declares entry %s but that word does not decode as an ARM-state "
                             "instruction - not counted as evidence"
                             % (hx(gfh["file_offset"]), s["declared_pc"]))
        elif s["kind"] == "vector_table" and s.get("at_payload_start"):
            sig32.append(("entry_code", "vector_table",
                          "8-slot ARM vector table at payload start @%s (seven slots are b / ldr pc, "
                          "targets inside the image)" % hx(s["at"])))
        elif s["kind"] == "crt0":
            sig32.append(("entry_code", "crt0",
                          "payload start @%s is a crt0 that sets CP15/CPSR at once" % hx(s["at"])))
    elsewhere = [s["at"] for s in stubs if s["kind"] == "vector_table" and not s.get("at_payload_start")]
    if elsewhere:
        basis.append("a vector-table shape also appears away from the payload start (@%s%s) - "
                     "not counted as entry evidence"
                     % (hx(elsewhere[0]), " and %d more" % (len(elsewhere) - 1) if len(elsewhere) > 1 else ""))
    reloc = find_self_relocation_arm32(words)
    if reloc:
        sig32.append(("code_anchor", "stub:self_relocation",
                      "self-relocation stub @%s (mov rX,pc / sub / ldr / cmp / beq, link-address literal %s)"
                      % (hx(lo + reloc[0]["at"]), hx(reloc[0]["base"]))))

    sig64 = []
    stubs64 = find_entry_stubs_arm64(data[:DETECT_SCAN_MAX])
    if stubs64:
        s = stubs64[0]
        sig64.append(("entry_code", "stub:currentel_vbar_" + "_".join(s["vbar_writes"]),
                      "AArch64 entry stub @%s: msr vbar_%s next to mrs currentel%s%s"
                      % (hx(s["at"]), "/".join(s["vbar_writes"]),
                         ", adr before it" if s["adr_before"] else "",
                         " (%d stubs)" % len(stubs64) if len(stubs64) > 1 else "")))

    st = pattern_stats(data, lo, words)
    a32_present, a64_present = st["a32"]["present"], st["a64"]["present"]
    basis.append("instruction pattern counts (%d payload words, expected value for random bytes in brackets): "
                 "AArch64 frame stp/ldp, ret/blr %d (%s), "
                 "AArch32 ARM-state push/pop/bx lr %d (%s) - Thumb is not counted"
                 % (st["words"], st["a64"]["hits"], st["a64"]["expected"], st["a32"]["hits"], st["a32"]["expected"]))

    def unknown(why):
        basis.append("verdict: unknown - " + why)
        return result("unknown", "none", "unconfirmed")

    if sig32 and sig64:
        basis.append("AArch32 signature: " + "; ".join(text for _, _, text in sig32))
        basis.append("AArch64 signature: " + sig64[0][2])
        return unknown("both AArch32 and AArch64 entry signatures are present "
                       "(a mixed-ISA image, or one is a false hit). Set --arch per image to confirm")
    if not sig32 and not sig64:
        if a32_present != a64_present:
            basis.append("statistics alone do not settle the architecture (%s patterns dominate). "
                         "No entry signature"
                         % ("AArch32" if a32_present else "AArch64"))
        elif a32_present:
            basis.append("both AArch32 and AArch64 patterns dominate - statistics cannot decide")
        sample = data[lo:lo + (1 << 20)]
        ent = entropy(sample) if len(sample) >= 4096 else 0.0
        if ent >= ENC_MIN:
            basis.append("entropy of the first 1 MiB of the payload %.2f (threshold %.1f) - looks encrypted or "
                         "compressed, so instruction patterns mean nothing"
                         % (ent, ENC_MIN))
        return unknown("no entry signature found (GFH entry, vector table, crt0, self-relocation stub, "
                       "AArch64 CurrentEL/VBAR stub)")

    arch, sigs, own, other = (("arm32", sig32, a32_present, a64_present) if sig32
                              else ("arm64", sig64, a64_present, a32_present))
    for _, _, line in sigs:
        basis.append(line)
    if other and not own:
        return unknown("a %s signature is present but instruction statistics favour the opposite ISA "
                       "(a false signature, or most of the image is the other ISA)"
                       % ("AArch32" if arch == "arm32" else "AArch64"))
    classes = {c for c, _, _ in sigs}
    if own and not other:
        classes.add("pattern")
    elif own and other:
        basis.append("patterns of both ISAs dominate - statistics are not counted as evidence "
                     "(possibly a mixed image)")
    order = {"header": 0, "entry_code": 1, "code_anchor": 2}
    sig = sorted(sigs, key=lambda x: order[x[0]])[0][1]
    conf = "cross_checked" if len(classes) >= 2 else "derived"
    basis.append("verdict: %s - %d independent kinds of evidence (%s)"
                 % (arch, len(classes), ", ".join(sorted(classes))))
    return result(arch, sig, conf)


def merge_maps(paths):
    """(merged_map, error): the stages of several per-image maps, in the order given."""
    maps = []
    for path in paths:
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError) as exc:
            return None, "%s: cannot read (%s)" % (path, exc)
        if not isinstance(data, dict) or not isinstance(data.get("stages"), list):
            return None, "%s: not a stage map (no stages list)" % path
        maps.append(data)
    if not maps:
        return None, "no maps to merge"
    first = maps[0]
    stages, images, notes = [], [], []
    for data in maps:
        image = data.get("image")
        images.append({"image": image, "arch": data.get("arch"),
                       "image_size": data.get("image_size"),
                       "stages": len(data["stages"])})
        for st in data["stages"]:
            st = dict(st)
            st["index"] = len(stages)
            if image and not st.get("image"):
                st["image"] = image
            stages.append(st)
        notes += list(data.get("notes") or [])
    merged = {k: v for k, v in first.items() if k not in ("stages", "notes")}
    merged.update({
        "schema_version": 2,
        "arch": first.get("arch"),
        "arch_supported": all(d.get("arch_supported", True) for d in maps),
        "stages": stages,
        "notes": notes,
        "images": images,
        "merged_from": [os.path.abspath(p) for p in paths],
    })
    merged["encrypted_total"] = sum(d.get("encrypted_total", 0) for d in maps)
    return merged, ""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("image", nargs="?", default=None,
                    help="the image to map (not used with --merge)")
    ap.add_argument("--merge", nargs="+", metavar="MAP", default=None,
                    help="combine per-image stage maps, in chain order, instead of mapping an image")
    ap.add_argument("--arch", default="arm64", choices=("arm64", "arm32"))
    ap.add_argument("--detect-arch", metavar="PATH", default=None,
                    help="judge which ISA the image (or container) enters in, print one JSON object and exit. "
                         "arch is arm32 | arm64 | unknown, the evidence is in basis")
    ap.add_argument("--profile", default=None, help="use stage_hints of profiles/<name>.yaml")
    ap.add_argument("--origin", default="container",
                    choices=("container", "storage", "handoff"),
                    help="how this image's stage is loaded: inside the container (default), "
                         "loaded from the storage by the previous stage, or entry decided by the previous stage's code")
    ap.add_argument("--partition", default=None,
                    help="storage partition name when origin=storage (for the record)")
    ap.add_argument("--out", default=None, help="default: <image directory>/boot_stages.json")
    ap.add_argument("--grid", default="0x800", help="entropy grid size (default 0x800)")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    if args.detect_arch:
        if args.image or args.merge:
            print("boot_stages: --detect-arch cannot be combined with an image or --merge", file=sys.stderr)
            return 64
        try:
            with open(args.detect_arch, "rb") as fh:
                raw = fh.read()
        except OSError as exc:
            print("boot_stages: %s: cannot read (%s)" % (args.detect_arch, exc), file=sys.stderr)
            return 2
        out = detect_arch(raw)
        try:
            sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")
        except UnicodeEncodeError:                 # a locale that cannot print the text: escape instead
            sys.stdout.write(json.dumps(out) + "\n")
        return 0
    if args.merge:
        if args.image:
            ap.error("--merge and an image cannot be given together")
        merged, why = merge_maps(args.merge)
        if merged is None:
            print("boot_stages: " + why, file=sys.stderr)
            return 2
        out = args.out or os.path.join(os.path.dirname(os.path.abspath(args.merge[0])),
                                       "boot_stages.json")
        with open(out, "w", encoding="utf-8") as fh:
            json.dump(merged, fh, ensure_ascii=False, indent=2)
        if not args.quiet:
            print(f"boot_stages: {out}  ({len(args.merge)} merged, {len(merged['stages'])} stages)")
            for s_ in merged["stages"]:
                print(f"  [{s_['index']}] {s_.get('name')}  {s_.get('state')}  "
                      f"{s_.get('arch')}/{s_.get('origin')}  entry_pc={s_.get('entry_pc') or '-'}")
        return 0 if merged["arch_supported"] else 3
    if not args.image:
        ap.error("an image (or --merge) is required")

    with open(args.image, "rb") as fh:
        data = fh.read()

    grid = int(args.grid, 0)
    result = build_map(data, args.arch, load_profile_hints(args.profile), grid,
                       origin=args.origin, partition=args.partition)
    result["image"] = os.path.abspath(args.image)

    out = args.out or os.path.join(os.path.dirname(os.path.abspath(args.image)),
                                   "boot_stages.json")
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(result, fh, ensure_ascii=False, indent=2)

    if not args.quiet:
        print(f"boot_stages: {out}")
        print(f"  arch={result['arch']}  image {result['image_size']:,} B  "
              f"encrypted {result['encrypted_total']:,} B")
        for s in result["stages"]:
            base = s.get("base") or {}
            b = base.get("load_base")
            conf = base.get("confidence", "-")
            print(f"  [{s['index']}] {s['name']:<14} {s['state']:<11} "
                  f"0x{s['file_range'][0]:06x}-0x{s['file_range'][1]:06x} "
                  f"base={'0x%08x' % b if b is not None else 'underived':<12} ({conf})"
                  f"  entry_pc={s.get('entry_pc') or '-'}")
            for c in base.get("candidates") or []:
                if base.get("load_base") is None:
                    print(f"        candidate {c['base']}  anchors {c['anchors'] or 'none'}")
        for n in result["notes"]:
            print(f"  ! {n}")

    return 0 if result["arch_supported"] else 3


if __name__ == "__main__":
    sys.exit(main())
