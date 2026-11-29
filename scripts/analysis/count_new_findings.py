#!/usr/bin/env python3
"""count_new_findings.py - measure what the analyst actually added, instead of asking it."""
import argparse
import json
import os
import re
import sys

SECTION = "Boot Hangs"
ROW = re.compile(r"^\|\s*`?([A-Za-z0-9_]+)`?\s*\|(.*)$")
HEADING = re.compile(r"^(#{1,6})(?:\s|$)")
FENCE = re.compile(r"^(```|~~~)")
OWNER = re.compile(r"^(machine-file-fixer|boot-flow-fixer|early-kernel-fixer|build|rebuild)$")


def parse_table(path):
    """Rows of the derived-boot-hang table, in file order."""
    if not os.path.exists(path):
        return []
    rows, inside, fenced = [], False, False
    with open(path, encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if FENCE.match(line):
                fenced = not fenced
                continue
            if fenced:
                continue
            heading = HEADING.match(line)
            if heading:
                if len(heading.group(1)) <= 2:
                    inside = SECTION in line
                continue
            stripped = line.strip()
            if not inside or not stripped.startswith("|"):
                continue
            match = ROW.match(stripped)
            if not match:
                continue
            signature = match.group(1)
            if signature.lower() in ("signature", "name"):
                continue
            cells = [c.strip() for c in stripped.strip("|").split("|")]
            owner_at = next((i for i, c in enumerate(cells)
                             if i > 0 and OWNER.match(c.strip("` "))), -1)
            if owner_at < 0:
                continue
            rows.append({
                "signature": signature,
                "observation": cells[1] if len(cells) > 1 else "",
                "mechanism": "|".join(cells[2:owner_at]),
                "fixer": cells[owner_at].strip("` "),
                "treatment": "|".join(cells[owner_at + 1:]),
            })

    merged = {}
    for row in rows:
        merged[row["signature"]] = row
    return list(merged.values())


def read_seen(path):
    if not os.path.exists(path):
        return []
    seen = []
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                seen.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    return seen


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workdir")
    parser.add_argument("--peek", action="store_true",
                        help="report without recording")
    args = parser.parse_args()

    static = os.path.join(
        args.workdir, "ANALYSIS.md")
    ledger = os.path.join(args.workdir, "count_new_findings.jsonl")

    rows = parse_table(static)
    seen = {r.get("signature") for r in read_seen(ledger)}
    fresh = [r for r in rows if r["signature"] not in seen]

    if fresh and not args.peek:
        with open(ledger, "a", encoding="utf-8") as fh:
            for row in fresh:
                fh.write(json.dumps(row, ensure_ascii=False) + "\n")

    json.dump({
        "source": static,
        "source_exists": os.path.exists(static),
        "total": len(rows),
        "new": len(fresh),
        "new_signatures": [r["signature"] for r in fresh],
        "hangs": rows,
    }, sys.stdout, ensure_ascii=False, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
