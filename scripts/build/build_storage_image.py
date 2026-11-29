#!/usr/bin/env python3
"""build_storage_image.py - synthesise the boot storage the bootloader reads from."""
import argparse
import binascii
import hashlib
import json
import os
import re
import struct
import sys

ENTRY_SIZE = 128
ENTRY_COUNT = 128
TYPE_GUID = b"\xa2\xa0\xd0\xeb\xe5\xb9\x33\x44\x87\xc0\x68\xb6\xb7\x26\x99\xc7"

KINDS = ("firmware", "zero", "synthesized", "forged", "modified")
TRUST_ORDER = ("firmware", "modified", "zero", "synthesized", "forged")

STORAGE_KINDS = ("emmc", "ufs")
STORAGE_BLOCK_SIZE = {"emmc": 512, "ufs": 4096}

DEFAULT_LAYOUT = [
    ("boot", ["storage/boot.img", "unpacked/boot.img"]),
    ("recovery", ["storage/recovery.img"]),
    ("dtbo", ["storage/dtbo.img"]),
    ("vbmeta", ["storage/vbmeta.img", "unpacked/vbmeta.img"]),
    ("keystorage", ["unpacked/keystorage.bin"]),
    ("param", ["unpacked/param.bin"]),
    ("up_param", ["unpacked/up_param.bin"]),
    ("system", ["storage/system.img"]),
    ("vendor", ["storage/vendor.img"]),
    ("super", ["storage/super.img"]),
]
VENDOR_DEFAULT_NAMES = ("keystorage", "param", "up_param")
VENDOR_DEFAULT_FAMILY = "exynos"


def vendor_defaults_apply(family):
    """True when the Exynos default names / legacy "param" fallback may be used."""
    return family is None or family == VENDOR_DEFAULT_FAMILY


class LayoutError(Exception):
    """The manifest asks for a layout that cannot be written faithfully."""


def guid_for(name):
    """Deterministic GUID, so two builds of the same storage are byte-identical."""
    return hashlib.sha256(("bootweaver:" + name).encode()).digest()[:16]


def crc32(data):
    return binascii.crc32(data) & 0xFFFFFFFF


def align_up(value, block):
    return (value + block - 1) // block * block


def build_entries(parts, block):
    """Lay partitions out in order and return (entry_array, placed, first_usable, next_lba)."""
    if len(parts) > ENTRY_COUNT:
        raise LayoutError(f"{len(parts)} partitions exceed the GPT entry count ({ENTRY_COUNT})")
    entries = bytearray(ENTRY_SIZE * ENTRY_COUNT)
    array_lbas = align_up(ENTRY_SIZE * ENTRY_COUNT, block) // block
    first_usable = 2 + array_lbas
    lba = first_usable
    placed = []
    for i, p in enumerate(parts):
        data = os.path.getsize(p["path"]) if p.get("path") else 0
        declared = p.get("declared_size")
        if p["kind"] != "zero" and declared is not None and declared < data:
            raise LayoutError(
                f'{p["name"]}: size ({declared:,}) is smaller than the source ({data:,} B); '
                "firmware bytes are never truncated")
        if p.get("lba") is not None:
            if p["lba"] < lba:
                raise LayoutError(
                    f'{p["name"]}: fixed lba {p["lba"]} overlaps the previous partition '
                    f"(next free lba {lba}, first usable {first_usable})")
            lba = p["lba"]
        extent = max(data, declared or 0)
        n = max(1, align_up(extent, block) // block)
        start, end = lba, lba + n - 1
        off = i * ENTRY_SIZE
        entries[off:off + 16] = TYPE_GUID
        entries[off + 16:off + 32] = guid_for(p["name"])
        struct.pack_into("<QQQ", entries, off + 32, start, end, 0)
        nm = p["name"].encode("utf-16-le")[:70]
        entries[off + 56:off + 56 + len(nm)] = nm
        placed.append({**p, "start_lba": start, "end_lba": end,
                       "size": data, "lbas": n})
        lba = end + 1
    return bytes(entries), placed, first_usable, lba


def header(block, current, backup, first_usable, last_usable, entry_lba, entries_crc):
    h = bytearray(92)
    h[0:8] = b"EFI PART"
    struct.pack_into("<III", h, 8, 0x00010000, 92, 0)  # revision, header size, crc placeholder
    struct.pack_into("<I", h, 20, 0)
    struct.pack_into("<QQQQ", h, 24, current, backup, first_usable, last_usable)
    h[56:72] = guid_for("disk")
    struct.pack_into("<QIII", h, 72, entry_lba, ENTRY_COUNT, ENTRY_SIZE, entries_crc)
    struct.pack_into("<I", h, 16, crc32(bytes(h)))  # header CRC over the finished header
    return bytes(h)


def protective_mbr(block, total_lbas):
    mbr = bytearray(512)
    mbr[446] = 0x00
    mbr[450] = 0xEE  # GPT protective partition type
    struct.pack_into("<I", mbr, 454, 1)
    struct.pack_into("<I", mbr, 458, min(total_lbas - 1, 0xFFFFFFFF))
    mbr[510:512] = b"\x55\xaa"
    return bytes(mbr)


def load_manifest(workdir, explicit):
    path = explicit or os.path.join(workdir, "storage_layout.json")
    if not os.path.exists(path):
        return None, path
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh), path
    except (OSError, json.JSONDecodeError) as exc:
        print(f"[bootweaver] build: cannot read storage manifest {path} ({exc})", file=sys.stderr)
        return None, path


SPARSE_MAGIC = b"\x3a\xff\x26\xed"


def is_sparse(path):
    try:
        with open(path, "rb") as fh:
            return fh.read(4) == SPARSE_MAGIC
    except OSError:
        return False


def load_cmdline_plan(workdir):
    """(plan, path, problem): cmdline_plan.json as derived by firmware-analyzer."""
    path = os.path.join(workdir, "cmdline_plan.json")
    if not os.path.isfile(path):
        return None, None, None
    try:
        with open(path, encoding="utf-8") as fh:
            plan = json.load(fh)
    except (OSError, ValueError) as exc:
        return None, path, f"cannot read cmdline_plan.json ({exc})"
    if not isinstance(plan, dict):
        return None, path, "cmdline_plan.json must be a JSON object"
    return plan, path, None


def _nonempty_str(v):
    return isinstance(v, str) and v.strip() != ""


def partition_named_by(text, names):
    """The partition a free-text "source" names, or None."""
    words = [w for w in re.split(r"[\s:=,;()\"'`]+", text.lower())
             if w and w != "partition"]
    wanted = " ".join(words)
    if not wanted:
        return None
    for n in names:
        if n.lower() == wanted:
            return n
    return None


def pick_cmdline_target(plan, manifest, placed, family=None):
    """Where the command line goes: (entry, basis, offset, problem)."""
    names = [p["name"] for p in placed]
    by_lower = {}
    for p in placed:
        by_lower.setdefault(p["name"].lower(), p)

    offset = plan.get("offset", 0)
    if isinstance(offset, bool) or not isinstance(offset, int) or offset < 0:
        return None, None, 0, f'cmdline_plan.json offset must be an integer >= 0 (got {offset!r})'

    wanted, basis = None, None
    if plan.get("partition") is not None:
        if not _nonempty_str(plan["partition"]):
            return None, None, offset, 'cmdline_plan.json partition must be a non-empty string'
        wanted, basis = plan["partition"].strip(), "plan.partition"
    elif _nonempty_str(plan.get("source")):
        named = partition_named_by(plan["source"], names)
        if named is None:
            return None, None, offset, (
                f'cmdline_plan.json source ("{plan["source"].strip()}") names no partition of the storage '
                f"(partitions: {names}); command line not written. If the bootloader reads it from a "
                "partition, set partition in the plan; otherwise this storage cannot provide that source")
        wanted, basis = named, "plan.source"
    elif _nonempty_str((manifest or {}).get("cmdline_partition")):
        wanted, basis = manifest["cmdline_partition"].strip(), "manifest.cmdline_partition"
    elif vendor_defaults_apply(family):
        wanted, basis = "param", "legacy_default"
    else:
        return None, None, offset, (
            f'cmdline_plan.json names no partition and the manifest has no cmdline_partition '
            f'(partitions: {names}); family "{family}" has no default partition name, so the command '
            "line was not written. Set partition in the plan to the partition the bootloader reads")

    entry = by_lower.get(wanted.lower())
    if entry is None:
        where = {"plan.partition": "named by plan.partition",
                 "plan.source": "named by plan.source",
                 "manifest.cmdline_partition": "named by manifest cmdline_partition",
                 "legacy_default": "looked up by default because the plan names none"}[basis]
        return None, basis, offset, (
            f'partition "{wanted}" ({where}) is not on the storage (partitions: {names}); '
            "command line not written")
    return entry, basis, offset, None


def entry_errors(p):
    """Why one manifest entry cannot be used, as a list of messages."""
    name = p.get("name")
    label = name if isinstance(name, str) and name else "(no name)"
    errs = []
    if not isinstance(name, str) or not name:
        errs.append("name is empty or not a string")
    kind = p.get("kind", "firmware")
    if kind not in KINDS:
        errs.append(f'kind "{kind}" must be one of {"|".join(KINDS)}')
    for key, floor in (("lba", 0), ("size", 1)):
        v = p.get(key)
        if v is not None and (isinstance(v, bool) or not isinstance(v, int) or v < floor):
            errs.append(f"{key} must be an integer >= {floor} (got {v!r})")
    if p.get("vendor") is not None and not isinstance(p.get("vendor"), str):
        errs.append("vendor must be a string")
    if kind == "zero" and p.get("source"):
        errs.append("kind=zero cannot have a source; an entry with a source is firmware")
    return [f"{label}: {e}" for e in errs]


def resolve(workdir, manifest, storage="ufs", family=None):
    """Return (partitions, derived, missing, sparse, errors)."""
    parts, missing, sparse, errors = [], [], [], []
    if manifest:
        for p in manifest.get("partitions") or []:
            bad = entry_errors(p)
            if bad:
                errors.extend(bad)
                continue
            kind = p.get("kind", "firmware")
            entry = {"name": p["name"], "path": None, "source": p.get("source"),
                     "kind": kind, "lba": p.get("lba"), "vendor": p.get("vendor"),
                     "declared_size": p.get("size")}
            if kind == "zero":
                parts.append(entry)
                continue
            src = os.path.join(workdir, p.get("source", ""))
            if os.path.isfile(src):
                if is_sparse(src):
                    sparse.append(f'{p.get("name")} <- {p.get("source")}')
                    continue
                entry["path"] = src
                parts.append(entry)
            else:
                missing.append(f'{p.get("name")} <- {p.get("source")}')
        return parts, True, missing, sparse, errors

    for name, candidates in DEFAULT_LAYOUT:
        if name in VENDOR_DEFAULT_NAMES and (
                storage == "emmc" or not vendor_defaults_apply(family)):
            continue
        for rel in candidates:
            src = os.path.join(workdir, rel)
            if os.path.isfile(src):
                if is_sparse(src):
                    sparse.append(f"{name} <- {rel}")
                    break
                parts.append({"name": name, "path": src, "source": rel,
                              "kind": "firmware", "lba": None, "vendor": None,
                              "declared_size": None})
                break
    return parts, False, missing, sparse, errors


STORAGE_DECIDER = ("The first bootloader log decides the type: run scripts/analysis/detect_storage.py "
                  "--bootloader-log <console log>, write the result to the manifest storage or --storage, "
                  "and rebuild")


def pick_storage(cli, manifest):
    """(storage, where it came from, problem). CLI beats the manifest beats the default."""
    if cli:
        return cli, "cli", None
    declared = (manifest or {}).get("storage")
    if declared in STORAGE_KINDS:
        return declared, "manifest", None
    if declared in (None, "unknown"):
        what = 'manifest storage is "unknown"' if declared else "manifest has no storage"
        note = (f"{what}; built with the family-independent default ufs (4096 B), "
                f"which was not derived from this firmware. {STORAGE_DECIDER}")
        return "ufs", "default", note
    return None, "manifest", f'manifest storage "{declared}" must be one of {"|".join(STORAGE_KINDS)}'


def write_provenance(out, block, storage, total_bytes, placed, injected):
    """storage_provenance.json beside the image: partition name -> kind, and where each sits."""
    kinds = {}
    for p in placed:
        prev = kinds.get(p["name"])
        if prev is None or TRUST_ORDER.index(p["kind"]) > TRUST_ORDER.index(prev):
            kinds[p["name"]] = p["kind"]
    details = []
    for p in placed:
        d = {"name": p["name"], "kind": p["kind"]}
        if p.get("vendor"):
            d["vendor"] = p["vendor"]
        if p.get("source"):
            d["source"] = p["source"]
        d.update({"start_lba": p["start_lba"], "end_lba": p["end_lba"],
                  "offset": p["start_lba"] * block, "lbas": p["lbas"],
                  "bytes": p["size"], "fixed_lba": p.get("lba") is not None})
        details.append(d)
    doc = {
        "version": 1,
        "image": os.path.basename(out),
        "storage": storage,
        "block_size": block,
        "total_bytes": total_bytes,
        "partitions": kinds,
        "counts": {k: sum(1 for p in placed if p["kind"] == k) for k in KINDS},
        "details": details,
        "injected": injected,
    }
    path = os.path.join(os.path.dirname(os.path.abspath(out)), "storage_provenance.json")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
    return path


def fail(reason, **extra):
    print(json.dumps({"ok": False, "reason": reason, **extra}, ensure_ascii=False, indent=2))
    return 1


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workdir")
    parser.add_argument("--out", default=None)
    parser.add_argument("--block-size", type=int, default=None, choices=(512, 4096))
    parser.add_argument("--manifest", default=None)
    parser.add_argument("--storage", default=None, choices=STORAGE_KINDS,
                        help="emmc = 512 B logical blocks; ufs (default) = 4096 B; "
                             "taking the default is reported as warning_storage")
    parser.add_argument("--family", default=None,
                        help="exynos | mediatek | generic (any other name is treated like generic): "
                             "the vendor default names and the \"param\" command-line fallback "
                             "apply only to exynos; omitted = Exynos defaults, reported as warning_family")
    return parser.parse_args()


def plan_cmdline(workdir, manifest, placed, family, block):
    """(cmdline, source path, target entry, basis, offset, problem) for the command-line injection."""
    plan, source, problem = load_cmdline_plan(workdir)
    if plan is None:
        return None, source, None, None, 0, problem
    cmdline = plan.get("uart")
    if not _nonempty_str(cmdline):
        return None, source, None, None, 0, (
            "cmdline_plan.json has no uart line, so nothing was written "
            "(see ANALYSIS.md for whether the bootloader default already goes to the UART)")
    target, basis, offset, problem = pick_cmdline_target(plan, manifest, placed, family)
    needed = len(cmdline.encode()) + 1
    if target is not None and offset + needed > target["lbas"] * block:
        problem = (f'partition "{target["name"]}" is too small for a {needed} B command line '
                   f"at offset {offset} ({target['lbas'] * block} B)")
        target = None
    if target is None:
        return None, source, None, basis, offset, problem
    return cmdline, source, target, basis, offset, None


def copy_into(image, path, position):
    image.seek(position)
    with open(path, "rb") as source:
        while chunk := source.read(1 << 20):
            image.write(chunk)


def write_image(out, block, entries, placed, first_usable, next_lba, cmdline, target, offset):
    """Write MBR, both GPT copies and partition bytes; return total LBAs."""
    array_lbas = align_up(ENTRY_SIZE * ENTRY_COUNT, block) // block
    last_usable = next_lba - 1
    total_lbas = next_lba + array_lbas + 1
    backup_array_lba = total_lbas - 1 - array_lbas
    entries_crc = crc32(entries)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, "wb") as image:
        image.truncate(total_lbas * block)
        mbr = protective_mbr(block, total_lbas)
        image.seek(0)
        image.write(mbr + bytes(block - len(mbr)) if block > 512 else mbr)
        image.seek(block)
        image.write(header(block, 1, total_lbas - 1, first_usable, last_usable, 2, entries_crc))
        image.seek(2 * block)
        image.write(entries)
        for part in placed:
            if part["path"]:
                copy_into(image, part["path"], part["start_lba"] * block)
        if cmdline and target is not None:
            image.seek(target["start_lba"] * block + offset)
            image.write(cmdline.encode() + b"\x00")
        image.seek(backup_array_lba * block)
        image.write(entries)
        image.seek((total_lbas - 1) * block)
        image.write(header(block, total_lbas - 1, 1, first_usable, last_usable, backup_array_lba, entries_crc))
    return total_lbas


def layout_warnings(result, placed, derived, storage, family, missing):
    if not derived:
        result["warning"] = (
            "Partition names were not derived; the **documented defaults** were used. A partition the "
            "firmware looks up under another name does not exist for it. Have the Firmware Analyzer "
            "derive the names from bootloader strings and write storage_layout.json.")
        if storage == "emmc":
            result["warning"] += f" (eMMC: the Exynos default names {list(VENDOR_DEFAULT_NAMES)} are guesses, left out)"
        elif not vendor_defaults_apply(family):
            result["warning"] += (f' (family "{family}": the Exynos default names {list(VENDOR_DEFAULT_NAMES)} '
                                  "are guesses for other families, left out)")
    duplicates = sorted({p["name"] for p in placed if sum(q["name"] == p["name"] for q in placed) > 1})
    if duplicates:
        result["warning_duplicate_names"] = (
            f"names appear more than once: {duplicates}; the bootloader looks partitions up by name, so "
            "which one it picks is uncertain. The provenance record keeps the least trusted kind")
    unsized = [p["name"] for p in placed if p["kind"] == "zero" and p.get("declared_size") is None]
    if unsized:
        result["warning_zero_size"] = (f"zero entries without size were made one block: {unsized}; "
                                       "write the size to the manifest if it was derived")
    if missing:
        result["warning_missing"] = f"skipped {len(missing)} manifest sources that do not exist: {missing}"


def main() -> int:
    args = parse_args()
    family = args.family.strip().lower() if args.family is not None else None
    if args.family is not None and not family:
        return fail("--family needs a family name (exynos|mediatek|generic ...)")
    workdir = args.workdir
    manifest, manifest_path = load_manifest(workdir, args.manifest)
    storage, storage_source, storage_note = pick_storage(args.storage, manifest)
    if storage is None:
        return fail(storage_note, manifest=manifest_path)
    block = args.block_size or (manifest or {}).get("block_size") or STORAGE_BLOCK_SIZE[storage]
    if storage == "emmc" and block != STORAGE_BLOCK_SIZE["emmc"]:
        return fail(f"the eMMC logical block is {STORAGE_BLOCK_SIZE['emmc']} B (got {block})",
                    hint="drop --block-size / the manifest block_size, or correct storage.")
    out = args.out or os.path.join(workdir, "storage", "storage.img")

    parts, derived, missing, sparse, errors = resolve(workdir, manifest, storage, family)
    if errors:
        return fail("manifest entries are invalid", errors=errors, manifest=manifest_path)
    if sparse:
        return fail("sparse images were not expanded to raw", sparse=sparse,
                    hint=("expand them first with simg2img <in> <out>. A sparse image written as is "
                          "cannot be parsed by the bootloader, and the defect surfaces much later as an "
                          "AVB failure."))
    if not parts:
        return fail("there is no partition to fill", manifest=manifest_path,
                    hint=("place the firmware assets first, or write storage_layout.json with the partition "
                          "names the Firmware Analyzer derived. Invented names are not found by the firmware."))
    try:
        entries, placed, first_usable, next_lba = build_entries(parts, block)
    except LayoutError as exc:
        return fail("cannot lay out the partitions", detail=str(exc), block_size=block)

    cmdline, cmdline_source, target, target_basis, target_offset, cmdline_problem = plan_cmdline(
        workdir, manifest, placed, family, block)
    total_lbas = write_image(out, block, entries, placed, first_usable, next_lba,
                             cmdline, target, target_offset)
    injected = []
    if cmdline:
        injected.append({"partition": target["name"], "what": "cmdline",
                         "offset": target["start_lba"] * block + target_offset,
                         "bytes": len(cmdline.encode()) + 1,
                         "source": os.path.basename(cmdline_source), "basis": target_basis})
    try:
        provenance_path = write_provenance(out, block, storage, total_lbas * block, placed, injected)
    except OSError as exc:
        return fail("cannot write storage_provenance.json", detail=str(exc))

    result = {
        "ok": True,
        "image": os.path.abspath(out),
        "block_size": block,
        "total_bytes": total_lbas * block,
        "names_derived": derived,
        "manifest": manifest_path if derived else None,
        "partitions": [{"name": p["name"], "source": p["source"], "start_lba": p["start_lba"],
                        "lbas": p["lbas"], "bytes": p["size"], "kind": p["kind"],
                        **({"vendor": p["vendor"]} if p.get("vendor") else {}),
                        **({"fixed_lba": True} if p.get("lba") is not None else {})}
                       for p in placed],
        "storage": storage,
        "storage_source": storage_source,
        "provenance": provenance_path,
        "missing_sources": missing,
        "cmdline_written": bool(cmdline),
        "cmdline": cmdline,
        "cmdline_source": cmdline_source if cmdline else None,
        "cmdline_target": ({"partition": target["name"], "offset": target_offset, "basis": target_basis}
                           if cmdline else None),
    }
    pinned = (manifest or {}).get("total_bytes")
    actual = os.path.getsize(out)
    if pinned and actual != pinned:
        result["warning_size"] = (
            f"storage total size differs from the pinned value: {actual:,} != {pinned:,}; the bootloader may "
            "rewrite the GPT, treat it as new provisioning and power off (keep the total when changing partitions)")
    if cmdline is None and cmdline_source:
        result["warning_cmdline"] = (
            f"{cmdline_problem or 'command line not written'}; if the bootloader picks console=ram, "
            "a booted kernel prints nothing on serial")
    if cmdline and target_basis == "legacy_default":
        result["warning_cmdline_target"] = (
            'cmdline_plan.json names no partition, so the command line went to the partition named "param"; '
            "that name was not derived from this bootloader. Set partition in the plan to where the "
            "bootloader reads the command line to clear this warning")
    layout_warnings(result, placed, derived, storage, family, missing)
    if storage_note:
        result["warning_storage"] = storage_note
    if family is None:
        result["warning_family"] = "family not given; Exynos defaults applied"
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
