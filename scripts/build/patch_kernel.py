#!/usr/bin/env python3
"""Patch kernel words at derived sites, verifying each pre-image (usage: patch_kernel.py IMAGE OUT SITES_JSON)."""
import argparse
import json
import shutil
import struct
import sys


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog='SITES_JSON: [{"off": "0x...", "expected": "0x........", "new": "0x........", "why": "..."}, ...]; '
               "each value is a hex string, new is a 4-byte little-endian word")
    parser.add_argument("image")
    parser.add_argument("out")
    parser.add_argument("sites")
    args = parser.parse_args()
    with open(args.sites) as handle:
        sites = json.load(handle)
    shutil.copyfile(args.image, args.out)
    with open(args.out, "rb") as handle:
        buffer = bytearray(handle.read())
    for site in sites:
        offset, expected, new = (int(site[key], 0) for key in ("off", "expected", "new"))
        current = struct.unpack_from("<I", buffer, offset)[0]
        if current == new:
            print("  [skip] 0x%x already 0x%08x" % (offset, new))
            continue
        if current != expected:
            print("  [FAIL] 0x%x expected 0x%08x got 0x%08x -- ABORT (re-derive the offset)"
                  % (offset, expected, current))
            return 1
        struct.pack_into("<I", buffer, offset, new)
        print("  [ok]   0x%x: 0x%08x -> 0x%08x  (%s)" % (offset, expected, new, site.get("why", "")))
    with open(args.out, "wb") as handle:
        handle.write(buffer)
    print("wrote", args.out, len(buffer), "bytes,", len(sites), "sites")
    return 0


if __name__ == "__main__":
    sys.exit(main())
