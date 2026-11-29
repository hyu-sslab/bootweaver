"""Firmware-strings check: fixed console strings must exist inside the firmware images."""
import collections
import glob
import json
import mmap
import os
import re
import time
import zlib

from .c_lexer import ScanTimeout
from .guest_console import LINE_SPLIT

SHAPE_BUDGET = 120.0  # seconds for the line-shape comparison


FIXED_WORD = re.compile(rb"[A-Za-z][A-Za-z_]{3,}")
ORIGIN_MIN_RATIO = 0.98

IMAGE_DIRS = ("bootloader", "unpacked", "storage", "verify_ref")
IMAGE_MAX = 128 * 1024 * 1024        # skip super.img / storage.img sized backing stores
STORAGE_NAME = re.compile(r"(?i)^storage(?:[_.-].*)?\.img$|negative")
GUNZIP_CAP = 512 * 1024 * 1024
_EXCLUDED_KINDS = ("synthesized", "forged")


class BlobSet(object):
    """Reference images opened read-only through mmap, so a 128 MB file costs address space, not memory."""

    def __init__(self):
        self.blobs, self.names, self.excluded = [], [], []
        self._keep = []

    def add_file(self, path, label=None):
        label = label or os.path.basename(path)
        try:
            size = os.path.getsize(path)
            if size == 0:
                return
            fh = open(path, "rb")
            try:
                blob = mmap.mmap(fh.fileno(), 0, access=mmap.ACCESS_READ)
                self._keep.append((fh, blob))
            except (OSError, ValueError):
                blob = fh.read()
                fh.close()
            self.blobs.append(blob)
            self.names.append(label)
            if blob[:2] == b"\x1f\x8b":
                self._add_gunzip(path, label)
        except OSError:
            return

    def _add_gunzip(self, path, label):
        """A gzip kernel is searched as the plain Image it decompresses to."""
        out, total = [], 0
        d = zlib.decompressobj(31)
        try:
            with open(path, "rb") as fh:
                while True:
                    chunk = fh.read(1 << 20)
                    if not chunk:
                        break
                    data = d.decompress(chunk)
                    total += len(data)
                    if total > GUNZIP_CAP:
                        return
                    out.append(data)
                    if d.eof:
                        break
        except (OSError, zlib.error):
            return
        if out:
            self.blobs.append(b"".join(out))
            self.names.append(label + "(gunzip)")

    def add_bytes(self, data, label):
        if data:
            self.blobs.append(data)
            self.names.append(label)

    def close(self):
        for fh, blob in self._keep:
            try:
                blob.close()
                fh.close()
            except (OSError, ValueError):
                pass
        self._keep = []


def load_storage_kinds(workdir, provenance=None, manifest=None):
    """name -> {"kind", "source"}: what each partition of the storage really is."""
    kinds = {}

    def put(name, kind, source=None):
        if name:
            cur = kinds.setdefault(str(name), {"kind": None, "source": None})
            if kind:
                cur["kind"] = str(kind)
            if source:
                cur["source"] = source

    def read_json(path):
        try:
            with open(path, encoding="utf-8") as fh:
                return json.load(fh)
        except (OSError, ValueError):
            return None

    mpath = manifest or os.path.join(workdir, "storage_layout.json")
    if os.path.isfile(mpath):
        data = read_json(mpath) or {}
        for p in (data.get("partitions") or []) if isinstance(data, dict) else []:
            if isinstance(p, dict):
                put(p.get("name"), p.get("kind"), p.get("source"))
    ppath = provenance
    if not ppath:
        for cand in (os.path.join(workdir, "storage", "storage_provenance.json"),
                     os.path.join(workdir, "storage_provenance.json")):
            if os.path.isfile(cand):
                ppath = cand
                break
    if ppath and os.path.isfile(ppath):
        data = read_json(ppath)
        if isinstance(data, dict) and isinstance(data.get("partitions"), (dict, list)):
            data = data["partitions"]
        if isinstance(data, dict):
            for name, v in data.items():
                put(name, v.get("kind") if isinstance(v, dict) else v,
                    v.get("source") if isinstance(v, dict) else None)
        elif isinstance(data, list):
            for v in data:
                if isinstance(v, dict):
                    put(v.get("name"), v.get("kind"), v.get("source"))
    return kinds


def reference_images(workdir, extra=(), provenance=None, manifest=None):
    """Firmware components whose strings the console may legitimately contain."""
    bs = BlobSet()
    kinds = load_storage_kinds(workdir, provenance, manifest)
    bad_names = {n.lower() for n, v in kinds.items() if v["kind"] in _EXCLUDED_KINDS}
    bad_paths = {os.path.realpath(os.path.join(workdir, v["source"]))
                 for v in kinds.values()
                 if v["kind"] in _EXCLUDED_KINDS and v["source"]}
    seen = set()
    for path in extra:
        if path and os.path.isfile(path):
            seen.add(os.path.realpath(path))
            bs.add_file(path)
    for sub in IMAGE_DIRS:
        for path in sorted(glob.glob(os.path.join(workdir, sub, "*"))):
            real = os.path.realpath(path)
            if real in seen or not os.path.isfile(path):
                continue
            base = os.path.basename(path)
            stem = os.path.splitext(base)[0].lower()
            if os.path.getsize(path) > IMAGE_MAX:
                continue
            if os.path.splitext(path)[1].lower() not in (".bin", ".img", ".dtb", ""):
                continue
            if STORAGE_NAME.search(base):
                bs.excluded.append({"file": base, "reason": "synthesized storage image"})
                continue
            if real in bad_paths or stem in bad_names:
                bs.excluded.append({"file": base, "reason": "synthesized or forged partition (storage_provenance)"})
                continue
            seen.add(real)
            bs.add_file(path)
    return bs


def _in_any(blobs, needle):
    for b in blobs:
        if b.find(needle) >= 0:
            return True
    return False


_PH = b"\x00"
_TAGS = re.compile(rb"^(?:\s*(?:\[\s*(?:[TC]?\d+(?:\.\d+)?)\s*\]|<\d+>))+\s*")
_EPOCH = re.compile(rb"^\d{9,}(?:\.\d+)?\s+")      # a wall-clock prefix some harnesses add
_NEG = re.compile(rb"(?<![\w\])])-(?=[0-9])")        # `= -1`: the sign belongs to the number
_HEXRUN = re.compile(rb"\b(?:(?=[0-9A-Fa-f]*[0-9])[0-9A-Fa-f]{3,}|[fF]{4,})\b")
_NUMRUN = re.compile(rb"0[xX][0-9A-Fa-f]+|[0-9]+")
_PHRUN = re.compile(rb"\x00+")
_ALPHA = re.compile(rb"[A-Za-z]")
_IDENT_B = re.compile(rb"[A-Za-z_][A-Za-z0-9_]*")
_CAMEL = re.compile(rb"[a-z][A-Z]")
_PATHY = re.compile(rb"/[\w.\-]+/[\w.\-]+")
_MACADDR = re.compile(rb"[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){3,}")


def line_shape(line):
    s = _EPOCH.sub(b"", line, count=1)
    s = _TAGS.sub(b"", s, count=1)
    s = _NEG.sub(b"", s)
    s = _HEXRUN.sub(_PH, s)
    s = _NUMRUN.sub(_PH, s)
    return _PHRUN.sub(_PH, s).strip()


def _informative(frag):
    return len(_ALPHA.findall(frag)) >= 4


def _identlike(tok):
    return len(tok) >= 4 and (b"_" in tok or bool(_CAMEL.search(tok)))


def _looks_runtime(frag):
    s = frag.replace(b" ", b"")
    if not s:
        return True
    if len(_ALPHA.findall(s)) / float(len(s)) < 0.5:
        return True
    return bool(_PATHY.search(frag) or _MACADDR.search(frag) or _HEXRUN.search(frag))


def classify_shape(frags, search):
    """None when the shape is found in the images; else (class, unmatched)."""
    unmatched = [fr for fr in frags if _informative(fr) and not search(fr)]
    if not unmatched:
        return None, []
    peeled_any, peeled_ok = False, True
    for u in unmatched:
        pieces, pos = [], 0
        for m in _IDENT_B.finditer(u):
            if _identlike(m.group()):
                pieces.append(u[pos:m.start()])
                pos = m.end()
                peeled_any = True
        pieces.append(u[pos:])
        for p in pieces:
            p = p.strip()
            if _informative(p) and not search(p):
                peeled_ok = False
    if peeled_any and peeled_ok:
        return "format_plus_function", unmatched
    if all(_looks_runtime(u) for u in unmatched):
        return "runtime_assembled", unmatched
    return "suspicious", unmatched


LIST_CAP = 20000


def compare_line_shapes(lines, blobs, budget=SHAPE_BUDGET, missing_words=()):
    deadline = time.monotonic() + budget
    missing_words = set(missing_words)
    order = list(range(len(blobs)))
    counts = collections.Counter(lines)
    shapes = collections.OrderedDict()
    for ln, c in counts.items():
        sh = line_shape(ln)
        if not sh:
            continue
        ent = shapes.get(sh)
        if ent is None:
            shapes[sh] = [c, ln]
        else:
            ent[0] += c
    cache = {}

    def search(frag):
        r = cache.get(frag)
        if r is None:
            if time.monotonic() > deadline:
                raise ScanTimeout()
            r = False
            if not (missing_words and any(w in missing_words for w in FIXED_WORD.findall(frag))):
                for pos, i in enumerate(order):
                    if blobs[i].find(frag) >= 0:
                        r = True
                        if pos:
                            order.insert(0, order.pop(pos))
                        break
            cache[frag] = r
        return r

    matched = no_text = 0
    unmatched = []
    unchecked = 0
    items = list(shapes.items())
    for pos, (sh, (cnt, example)) in enumerate(items):
        frags = [x.strip() for x in sh.split(_PH)]
        if not any(_informative(x) for x in frags):
            no_text += 1
            continue
        try:
            cls, um = classify_shape(frags, search)
        except ScanTimeout:
            unchecked = len(items) - pos
            break
        if cls is None:
            matched += 1
        else:
            unmatched.append({"class": cls, "count": cnt,
                              "shape": sh.replace(_PH, b"#").decode("latin-1")[:200],
                              "example": example.decode("latin-1")[:200],
                              "unmatched": [u.decode("latin-1")[:120] for u in um[:3]]})
    order = {"suspicious": 0, "format_plus_function": 1, "runtime_assembled": 2}
    unmatched.sort(key=lambda e: (order[e["class"]], -e["count"]))
    by_class = collections.Counter(e["class"] for e in unmatched)
    listed = unmatched[:LIST_CAP]
    return {"total": len(shapes), "matched": matched, "no_fixed_text": no_text,
            "unchecked": unchecked, "unmatched_total": len(unmatched),
            "by_class": {k: by_class.get(k, 0) for k in order},
            "suspicious_lines": sum(e["count"] for e in unmatched if e["class"] == "suspicious"),
            "unmatched": listed, "list_truncated": len(unmatched) - len(listed)}


def firmware_strings(console, blobs, names=(), shape_budget=SHAPE_BUDGET):
    """Check 2."""
    lines = console["lines"] if isinstance(console, dict) else \
        [ln for ln in LINE_SPLIT.split(console) if ln]
    data = console["bytes"] if isinstance(console, dict) else console
    blobs = [b for b in blobs if len(b)]
    words = set(FIXED_WORD.findall(data))
    res = {"words": {"total": len(words)}, "shapes": None,
           "reference": {"images": len(blobs), "names": list(names)[:50]}}
    if not words:
        res.update({"pass": False, "evidence":
                    "no fixed string found on the console - nothing to compare"})
        return res
    if not blobs:
        res.update({"pass": False, "evidence":
                    "no firmware image to compare against (--container or unpacked/)"})
        return res
    missing_b = [w for w in words if not _in_any(blobs, w)]
    missing = sorted(w.decode("latin-1") for w in missing_b)
    found = len(words) - len(missing)
    ratio = found / float(len(words))
    res["words"].update({"found": found, "missing": len(missing),
                         "missing_sample": missing[:50], "ratio": round(ratio, 4)})
    shapes = compare_line_shapes(lines, blobs, shape_budget, missing_b)
    res["shapes"] = shapes
    if not missing:
        evidence = ("all %d fixed strings are inside the %d firmware images "
                    "(runtime-assembled parts are not compared)" % (len(words), len(blobs)))
        ok = True
    else:
        detail = ("%d fixed strings, %d found (%.1f%%), %d not found: %s - compared against %d images"
                  % (len(words), found, ratio * 100, len(missing), missing[:10], len(blobs)))
        if ratio >= ORIGIN_MIN_RATIO:
            evidence, ok = detail + " · passes at %d%% or more" % int(ORIGIN_MIN_RATIO * 100), True
        else:
            evidence = detail + (" - made-up output, or another firmware component sharing the UART "
                                 "is missing from unpacked/")
            ok = False
    bc = shapes["by_class"]
    evidence += (" · %d line shapes, %d not found (runtime-assembled %d · format+function %d · suspicious %d)"
                 % (shapes["total"], shapes["unmatched_total"], bc["runtime_assembled"],
                    bc["format_plus_function"], bc["suspicious"]))
    if shapes["unchecked"]:
        evidence += " · %d shapes not compared (time limit)" % shapes["unchecked"]
    sus = [e for e in shapes["unmatched"] if e["class"] == "suspicious"]
    if sus:
        evidence += (" · ⚠ %d suspicious shapes (%d lines) do not affect the verdict yet but need a look: %s"
                     % (len(sus), shapes["suspicious_lines"],
                        ["%s (×%d)" % (e["example"][:60], e["count"]) for e in sus[:8]]))
    res.update({"pass": ok, "evidence": evidence})
    return res


def check_firmware_strings(console, images):
    """(ok, evidence) over already-loaded images (bytes or mmap)."""
    res = firmware_strings(console, list(images))
    return res["pass"], res["evidence"]


