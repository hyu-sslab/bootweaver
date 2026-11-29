"""Which C sources make up the built emulator for a workdir."""
import glob
import os
import re

from .source_analysis import read_source

_INCLUDE_LOCAL = re.compile(r'^\s*#\s*include\s*"([^"]+)"', re.M)


def read_targets(workdir):
    """Basenames sync_emulator.sh recorded in qemu_targets.txt (what was built)."""
    path = os.path.join(workdir, "emulator", "qemu_targets.txt")
    if not os.path.isfile(path):
        return None
    names = set()
    with open(path, encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            raw = raw.split("#", 1)[0].strip()
            if raw:
                names.add(os.path.basename(raw.split("\t")[0].split()[0]))
    return names


def resolve_sources(workdir):
    src = os.path.join(workdir, "emulator")
    all_c = sorted(glob.glob(os.path.join(src, "*.c")))
    all_h = sorted(glob.glob(os.path.join(src, "*.h")) + glob.glob(os.path.join(src, "*.inc")))
    targets = read_targets(workdir)
    if targets is None:
        return [p for p in all_c + all_h if os.path.isfile(p)], []
    built_c = [p for p in all_c if os.path.basename(p) in targets]
    by_name = {os.path.basename(p): p for p in all_h}
    built_h, queue = set(), [p for p in built_c] + \
        [by_name[n] for n in targets if n in by_name]
    seen = set()
    while queue:
        p = queue.pop()
        if p in seen:
            continue
        seen.add(p)
        if p in by_name.values():
            built_h.add(p)
        try:
            text = read_source(p)
        except OSError:
            continue
        for inc in _INCLUDE_LOCAL.findall(text):
            q = by_name.get(os.path.basename(inc))
            if q and q not in seen:
                queue.append(q)
    built = built_c + sorted(built_h)
    skipped = [os.path.basename(p) for p in all_c + all_h if p not in built]
    return built, skipped


