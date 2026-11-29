#!/usr/bin/env python3
"""rotate_analysis.py - keep the derivation record usable as it grows."""
import argparse
import json
import os
import sys
from pathlib import Path

sys.path[:0] = [str(Path(__file__).resolve().parents[1] / name) for name in ("analysis", "verify")]
import check_provenance as checks  # noqa: E402
from count_new_findings import FENCE, HEADING, OWNER, ROW, SECTION  # noqa: E402

ARCHIVE_NAME = "static_archive.md"


def sections(lines):
    """(start, end) of the derived-boot-hang section, or None."""
    start = None
    fenced = False
    for i, line in enumerate(lines):
        if FENCE.match(line):
            fenced = not fenced
            continue
        if fenced:
            continue
        head = HEADING.match(line)
        if not head:
            continue
        level = len(head.group(1))
        if start is None:
            if level <= 2 and SECTION in line:
                start = i
        elif level <= 2:
            return start, i
    return (start, len(lines)) if start is not None else None


def subsection_bounds(lines, start, end):
    """Index ranges of each `###`+ subsection inside the section."""
    bounds, fenced, opened = [], False, None
    for i in range(start + 1, end):
        if FENCE.match(lines[i]):
            fenced = not fenced
            continue
        if fenced:
            continue
        head = HEADING.match(lines[i])
        if head and len(head.group(1)) >= 3:
            if opened is not None:
                bounds.append((opened, i))
            opened = i
    if opened is not None:
        bounds.append((opened, end))
    return bounds


def is_row(line):
    stripped = line.strip()
    if not stripped.startswith("|"):
        return None
    match = ROW.match(stripped)
    if not match:
        return None
    if match.group(1).lower() in ("signature", "name"):
        return None
    cells = [c.strip() for c in stripped.strip("|").split("|")]
    if not any(OWNER.match(c.strip("` ")) for c in cells[1:]):
        return None
    return match.group(1)


HEADER_NAMES = ("signature", "name")
WINDOWS_LABEL = "Address windows table - moved from an older subsection"


def is_table_line(line):
    return line.strip().startswith("|")


def table_run_end(lines, first, stop):
    """Index of the last line of the run of table lines that starts at `first`."""
    last = first
    while last + 1 < stop and is_table_line(lines[last + 1]):
        last += 1
    return last


def stop_table_end(lines, start, stop):
    """Last line of the boot-hang table in lines[start+1:stop], or None."""
    fenced = False
    i = start + 1
    while i < stop:
        if FENCE.match(lines[i]):
            fenced = not fenced
            i += 1
            continue
        if fenced or not is_table_line(lines[i]):
            i += 1
            continue
        last = table_run_end(lines, i, stop)
        for k in range(i, last + 1):
            head = ROW.match(lines[k].strip())
            if is_row(lines[k]) or (head and head.group(1).lower() in HEADER_NAMES):
                return last
        i = last + 1
    return None


def carried_facts(lines, lo, hi):
    """What check_provenance.py reads from lines[lo:hi] and that is not a boot-hang row."""
    chunk = lines[lo:hi]
    text = "".join(chunk)
    if len(text.splitlines()) != len(chunk):
        return None
    found, spans = [], []
    for table in checks.address_window_tables(text):
        first = table["line"] - 1
        last = first + 1                      # the header, then its separator, then the rows
        while last + 1 < len(chunk) and is_table_line(chunk[last + 1]):
            last += 1
        spans.append((first, last))
        found.append((first, "address_windows", [WINDOWS_LABEL + "\n"] + chunk[first:last + 1]))
    for row in checks.parse_hash_engine_rows(text):
        at = row["line"] - 1
        if not any(first <= at <= last for first, last in spans):
            found.append((at, "hash_engine", [chunk[at]]))
    found.sort(key=lambda item: item[0])
    blocks, counts = [], {"hash_engine": 0, "address_windows": 0}
    for _, kind, block in found:
        counts[kind] += 1
        block = [ln if ln.endswith("\n") else ln + "\n" for ln in block]
        blocks.append(block)
    return blocks, counts


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workdir")
    parser.add_argument("--max-bytes", type=int, default=120000,
                        help="rotate only once the record is larger than this")
    parser.add_argument("--keep", type=int, default=3,
                        help="how many recent escalation subsections stay inline")
    args = parser.parse_args()

    path = os.path.join(
        args.workdir, "ANALYSIS.md")
    result = {"source": path, "rotated": False, "promoted": 0, "archived": 0}

    if not os.path.exists(path):
        result["reason"] = "no record file yet"
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0

    size = os.path.getsize(path)
    result["bytes_before"] = size
    if size <= args.max_bytes:
        result["reason"] = f"{size}B - still under the rotation threshold ({args.max_bytes}B)"
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0

    with open(path, encoding="utf-8", errors="replace") as fh:
        lines = fh.read().splitlines(keepends=True)

    found = sections(lines)
    if not found:
        result["reason"] = "no Boot Hangs section found"
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0

    start, end = found
    subs = subsection_bounds(lines, start, end)
    older = subs[:-args.keep] if args.keep > 0 else subs
    if not older:
        result["reason"] = f"no subsection to archive (only the latest {args.keep} exist)"
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0

    promoted = {}
    for lo, hi in older:
        for i in range(lo, hi):
            signature = is_row(lines[i])
            if signature:
                promoted[signature] = lines[i] if lines[i].endswith("\n") else lines[i] + "\n"

    older_lo, older_hi = older[0][0], older[-1][1]
    carried = carried_facts(lines, older_lo, older_hi)
    if carried is None:
        result["reason"] = ("subsection lines did not line up with the parser's lines, "
                            "so nothing was rotated (safe stop)")
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    carried_blocks, carried_counts = carried

    preamble_end = older[0][0]
    table_last = stop_table_end(lines, start, preamble_end)
    if table_last is None:
        for i in range(start + 1, preamble_end):
            if is_table_line(lines[i]):
                table_last = i
    if table_last is None:
        result["reason"] = "main table not found, so nothing was rotated (safe stop)"
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0

    existing = {}
    for i in range(start + 1, preamble_end):
        signature = is_row(lines[i])
        if signature:
            existing[signature] = i
    for signature, row in list(promoted.items()):
        if signature in existing:
            lines[existing[signature]] = row
            del promoted[signature]

    archive_path = os.path.join(args.workdir, "notes", ARCHIVE_NAME)
    os.makedirs(os.path.dirname(archive_path), exist_ok=True)
    archived_text = "".join("".join(lines[lo:hi]) for lo, hi in older)
    with open(archive_path, "a", encoding="utf-8") as fh:
        fh.write(f"\n<!-- moved from {os.path.basename(path)} -->\n")
        fh.write(archived_text)

    pointer = (f"\n> {len(older)} older re-analysis subsections were moved to "
               f"`notes/{ARCHIVE_NAME}`. "
               f"Every table row stays in the main table above.")
    if carried_blocks:
        pointer += (" The hash_engine rows and Address windows tables that verification reads are "
                    "not boot-hang rows, so they were carried below as they are.")
    pointer += "\n\n"

    out = []
    out.extend(lines[:table_last + 1])
    out.extend(promoted.values())
    out.extend(lines[table_last + 1:older[0][0]])
    out.append(pointer)
    for block in carried_blocks:            # file order; one blank line keeps tables apart
        out.extend(block)
        out.append("\n")
    out.extend(lines[older[-1][1]:])

    with open(path, "w", encoding="utf-8") as fh:
        fh.write("".join(out))

    result.update({
        "rotated": True,
        "promoted": len(promoted),
        "carried": carried_counts,
        "archived": len(older),
        "archive": archive_path,
        "bytes_after": os.path.getsize(path),
    })
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
