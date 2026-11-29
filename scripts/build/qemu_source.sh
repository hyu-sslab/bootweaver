#!/usr/bin/env bash
# qemu_source.sh - reset the QEMU tree to pristine using the .bootweaver_touched ledger (reset|status|record).
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"

set -u
command -v python3 >/dev/null 2>&1 || { echo '{"error":"python3 not found"}'; exit 2; }
exec python3 - "$@" <<'PY'
import json, os, re, shutil, subprocess, sys, tempfile

MANIFEST_NAME = ".bootweaver_touched"

def out(obj, code=0):
    print(json.dumps(obj, ensure_ascii=False))
    sys.exit(code)

def die(code, message, **extra):
    print(message, file=sys.stderr)
    out(dict({"error": message}, **extra), code)

def parse_args(argv):
    usage = "usage: qemu_source.sh reset|status|record [--qemu-src DIR] [--kind A|M] <relpath>..."
    if argv and argv[0] in ("-h", "--help"):
        print(usage)
        sys.exit(0)
    if not argv or argv[0] not in ("reset", "status", "record"):
        print(usage, file=sys.stderr)
        sys.exit(1)
    cmd, rest = argv[0], argv[1:]
    src = os.environ.get("QEMU_SRC") or os.path.join(os.path.expanduser("~"), "qemu-build", "qemu-10.2.2")
    kind, paths, i = None, [], 0
    while i < len(rest):
        a = rest[i]
        if a == "--qemu-src" and i + 1 < len(rest):
            src, i = rest[i + 1], i + 2
        elif a == "--kind" and i + 1 < len(rest):
            kind, i = rest[i + 1], i + 2
        else:
            paths.append(a)
            i += 1
    if kind not in (None, "A", "M"):
        print("--kind must be A or M", file=sys.stderr)
        sys.exit(1)
    return cmd, os.path.normpath(src), kind, paths

def safe_rel(rel):
    """A manifest path must stay inside the tree - it drives cp and rm."""
    if not rel or "\0" in rel or os.path.isabs(rel):
        return None
    norm = os.path.normpath(rel)
    if norm == "." or norm == ".." or norm.startswith(".." + os.sep):
        return None
    return norm

def read_manifest(path):
    """-> (entries [(kind, rel)], errors). Once per path; first line wins."""
    entries, errors, seen = [], [], set()
    try:
        with open(path) as fh:
            lines = fh.read().splitlines()
    except FileNotFoundError:
        return entries, errors
    except OSError as exc:
        return entries, ["cannot read the ledger: %s" % exc]
    for n, line in enumerate(lines, 1):
        if not line.strip():
            continue
        m = re.fullmatch(r"([MA]) (\S.*)", line)
        if not m:
            errors.append("ledger line %d is malformed (expected \"M <path>\" or \"A <path>\"): %r" % (n, line))
            continue
        rel = safe_rel(m.group(2))
        if rel is None:
            errors.append("ledger line %d points outside the tree: %r" % (n, m.group(2)))
            continue
        if rel in seen:
            continue
        seen.add(rel)
        entries.append((m.group(1), rel))
    return entries, errors

def tar_members(tarball):
    p = subprocess.run(["tar", "-tf", tarball], capture_output=True, text=True)
    if p.returncode != 0:
        return None, (p.stderr or "").strip()
    return set(line.rstrip("/") for line in p.stdout.splitlines()), ""

def main():
    cmd, src, kind, paths = parse_args(sys.argv[1:])
    top = os.path.basename(src)
    manifest = os.path.join(src, MANIFEST_NAME)
    tarball = os.environ.get("QEMU_TARBALL") or os.path.join(os.path.dirname(src), top + ".tar.xz")

    if cmd == "status":
        entries, errors = read_manifest(manifest)
        out({
            "qemu_src": src,
            "tree_present": os.path.isdir(src),
            "manifest": manifest,
            "manifest_exists": os.path.exists(manifest),
            "tarball": tarball,
            "tarball_present": os.path.isfile(tarball),
            "modified": [r for k, r in entries if k == "M"],
            "added": [r for k, r in entries if k == "A"],
            "dirty": bool(entries),
            "errors": errors,
        })

    if cmd == "record":
        if not paths:
            print("record needs at least one path", file=sys.stderr)
            sys.exit(1)
        if not os.path.isdir(src):
            die(3, "QEMU tree not found: %s" % src)
        entries, errors = read_manifest(manifest)
        if errors:
            die(3, "the ledger is corrupt, nothing recorded: %s" % "; ".join(errors))
        known = set(r for _k, r in entries)
        members, why = None, ""
        recorded, skipped, unclassified = [], [], []
        new_lines = []
        for raw in paths:
            rel = safe_rel(raw)
            if rel is None:
                die(3, "path points outside the tree: %r" % raw)
            if rel in known:
                skipped.append(rel)
                continue
            k = kind
            if k is None:
                if members is None:
                    if not os.path.isfile(tarball):
                        unclassified.append(rel)
                        continue
                    members, why = tar_members(tarball)
                    if members is None:
                        unclassified.append(rel)
                        continue
                k = "M" if (top + "/" + rel) in members else "A"
            known.add(rel)
            new_lines.append("%s %s\n" % (k, rel))
            recorded.append({"kind": k, "path": rel})
        if new_lines:
            with open(manifest, "a") as fh:
                fh.write("".join(new_lines))
        if unclassified:
            die(3, "cannot tell M from A without the tarball, not recorded (%s): %s"
                % (tarball if not os.path.isfile(tarball) else why or "cannot list it", ", ".join(unclassified)),
                recorded=recorded, already=skipped, unclassified=unclassified)
        out({"recorded": recorded, "already": skipped})

    entries, errors = read_manifest(manifest)
    if errors:
        die(2, "the ledger cannot be trusted, nothing changed: %s" % "; ".join(errors))
    if not entries:
        out({"action": "reset", "restored": [], "removed": [], "absent": [], "noop": True})
    if not os.path.isdir(src):
        die(2, "QEMU tree not found: %s" % src)
    if not os.path.isfile(tarball):
        die(2, "BLOCKED_ENV: no pristine tarball to restore from: %s; nothing changed. "
               "%d ledger entries remain, so the tree is not clean. "
               "Run /bootweaver:init to rebuild it." % (tarball, len(entries)),
            tarball=tarball)

    modified = [r for k, r in entries if k == "M"]
    added = [r for k, r in entries if k == "A"]
    stage = tempfile.mkdtemp(prefix="qemu_source.")
    try:
        if modified:
            members = [top + "/" + r for r in modified]
            p = subprocess.run(["tar", "-xf", tarball, "-C", stage] + members,
                               capture_output=True, text=True)
            missing = [r for r in modified
                       if not os.path.isfile(os.path.join(stage, top, r))]
            if missing:
                die(2, "M entries of the ledger are not in the pristine tarball, nothing changed "
                       "(a file QEMU never had may have been recorded as M): %s%s"
                    % (", ".join(missing),
                       "" if p.returncode == 0 else " [tar: %s]" % (p.stderr or "").strip()[:200]),
                    missing=missing)
        restored, removed, absent, failed = [], [], [], []
        for rel in modified:
            dest = os.path.join(src, rel)
            try:
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                staged = os.path.join(stage, top, rel)
                shutil.copyfile(staged, dest)
                shutil.copymode(staged, dest)
                restored.append(rel)
            except OSError as exc:
                failed.append("%s: %s" % (rel, exc))
        for rel in added:
            dest = os.path.join(src, rel)
            try:
                if os.path.lexists(dest):
                    if os.path.isdir(dest) and not os.path.islink(dest):
                        failed.append("%s: a directory, not removed (A entries must be files)" % rel)
                        continue
                    os.remove(dest)
                    removed.append(rel)
                else:
                    absent.append(rel)
            except OSError as exc:
                failed.append("%s: %s" % (rel, exc))
        if failed:
            die(2, "some entries could not be reverted (the ledger is kept): %s" % "; ".join(failed),
                restored=restored, removed=removed, absent=absent)
        open(manifest, "w").close()
    finally:
        shutil.rmtree(stage, ignore_errors=True)
    out({"action": "reset", "restored": restored, "removed": removed, "absent": absent, "noop": False})

main()
PY
