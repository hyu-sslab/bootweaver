#!/usr/bin/env python3
"""make_negative_image.py - a copy of the boot storage with ONE byte flipped."""
import argparse
import json
import os
import shutil
import sys
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("lib", "verify")]
import check_provenance as checks  # noqa: E402

SCAN_CAP = 64 * 1024 * 1024         # how much of a partition is read to find its data
FLIP = 0x01


def fail(reason, **extra):
    print(json.dumps(dict({"ok": False, "reason": reason}, **extra), ensure_ascii=False, indent=2))
    return 1


def pick_partition(names, wanted):
    """The partition to damage: the one asked for, else the vbmeta family's head."""
    if wanted:
        for n in names:
            if n.lower() == wanted.lower():
                return n
        return None
    fam = sorted((n for n in names if n.lower().startswith("vbmeta")), key=lambda n: (len(n), n))
    return fam[0] if fam else None


def manifest_partitions(workdir, manifest_path):
    """name -> {start, size, block_size} from manifest entries that carry an lba."""
    path = manifest_path or os.path.join(workdir, "storage_layout.json")
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return {}
    block = int(data.get("block_size") or 4096)
    out = {}
    for p in data.get("partitions") or []:
        if not isinstance(p, dict) or p.get("lba") is None or not p.get("name"):
            continue
        size = None
        src = os.path.join(workdir, p.get("source") or "")
        if p.get("source") and os.path.isfile(src):
            size = os.path.getsize(src)
        if size:
            out[p["name"]] = {"start": int(p["lba"]) * block, "size": size, "block_size": block}
    return out


def data_extent(fh, part):
    n = min(part["size"], SCAN_CAP)
    fh.seek(part["start"])
    buf = fh.read(n)
    stripped = buf.lstrip(b"\0")
    if not stripped:
        return None
    first = len(buf) - len(stripped)
    last = len(buf.rstrip(b"\0")) - 1
    return first, last, buf


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("workdir")
    ap.add_argument("--image", default=None, help="the storage image (default: storage/storage.img)")
    ap.add_argument("--partition", default=None,
                    help="partition to damage (default: the vbmeta partition)")
    ap.add_argument("--out", default=None, help="the damaged copy (default: <image>_negative)")
    ap.add_argument("--offset", type=lambda v: int(v, 0), default=None,
                    help="byte offset inside the partition (default: middle of its data)")
    ap.add_argument("--manifest", default=None)
    args = ap.parse_args(argv)

    image = args.image or os.path.join(args.workdir, "storage", "storage.img")
    if not os.path.isfile(image):
        return fail("storage image not found: %s" % image)
    stem, ext = os.path.splitext(image)
    out = args.out or (stem + "_negative" + ext)
    if os.path.exists(out) and os.path.samefile(out, image):
        return fail("the output is the same file as the original; the original is never modified")
    if os.path.realpath(out) == os.path.realpath(image):
        return fail("the output path equals the original; the original is never modified")

    parts = checks.gpt_partitions(image)
    source = "GPT"
    if not parts:
        parts = manifest_partitions(args.workdir, args.manifest)
        source = "storage_layout.json (lba)"
    if not parts:
        return fail("partition location unknown: the image has no GPT and the manifest has no lba",
                    image=image)
    name = pick_partition(list(parts), args.partition)
    if name is None:
        return fail("target partition not found (%s)" % (args.partition or "vbmeta*"),
                    partitions=sorted(parts))
    part = parts[name]

    before = os.stat(image)
    with open(image, "rb") as fh:                     # read-only: the original stays as it is
        if args.offset is not None:
            if not 0 <= args.offset < part["size"]:
                return fail("--offset is outside the partition (partition size %d)" % part["size"])
            rel = args.offset
            fh.seek(part["start"] + rel)
            orig = fh.read(1)
        else:
            ext_ = data_extent(fh, part)
            if ext_ is None:
                return fail("partition '%s' is all zeros; corrupting it leaves verification nothing to read" % name)
            first, last, buf = ext_
            mid = (first + last) // 2
            rel = next((i for i in range(mid, last + 1) if buf[i]), first)
            orig = buf[rel:rel + 1]
    if not orig:
        return fail("the image is shorter than the end of the partition")
    new = bytes([orig[0] ^ FLIP])

    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    shutil.copyfile(image, out)
    with open(out, "r+b") as fh:
        fh.seek(part["start"] + rel)
        fh.write(new)
        fh.flush()
        os.fsync(fh.fileno())
    after = os.stat(image)

    kinds = checks.load_storage_kinds(args.workdir)
    print(json.dumps({
        "ok": True,
        "original": os.path.abspath(image),
        "image": os.path.abspath(out),
        "partition": name,
        "partition_kind": (kinds.get(name) or {}).get("kind"),
        "located_by": source,
        "block_size": part.get("block_size"),
        "partition_start": part["start"],
        "partition_size": part["size"],
        "offset_in_partition": rel,
        "offset_abs": part["start"] + rel,
        "original_byte": "0x%02x" % orig[0],
        "new_byte": "0x%02x" % new[0],
        "original_unchanged": (before.st_size, before.st_mtime_ns) == (after.st_size, after.st_mtime_ns),
        "note": "run one more iteration on this image and pass its console to verify.py --negative-console. "
                "No new failure line despite the corruption means that verification is bypassed.",
    }, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
