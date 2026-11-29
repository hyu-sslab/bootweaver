"""Bypass-record parser and checks (fields, meta line, tags, hash-engine precondition)."""
import collections
import os
import re

from .analysis_facts import HASH_ROW_HINT, HASH_ROW_SHAPE, hash_engine_reason
from .source_analysis import read_source

_FIELD_PATTERNS = (
    ("Target", re.compile(r"^[\s>\-*+]*\**\s*Target\s*\**\s*[:：]\s*(.*)$")),
    ("Reason", re.compile(r"^[\s>\-*+]*\**\s*Reason\s*\**\s*[:：]\s*(.*)$")),
    ("Method", re.compile(r"^[\s>\-*+]*\**\s*Method\s*\**\s*[:：]\s*(.*)$")),
    ("Side effects", re.compile(r"^[\s>\-*+]*\**\s*(?:Known\s+)?[Ss]ide\s+effects?\s*\**\s*[:：]\s*(.*)$")),
)
_META_RE = re.compile(r"^[\s>\-*+]*\**\s*Meta\s*\**\s*[:：]\s*(.*)$")
_HEAD_RE = re.compile(r"^\s{0,3}#{1,6}\s+(.*)$")
_RULE_RE = re.compile(r"^\s*(?:-{3,}|\*{3,}|_{3,})\s*$")
_ID_RE = re.compile(r"(?:^|[\s(\[])#([A-Za-z0-9][\w.\-]*)")
_BUNDLE_RE = re.compile(r"#\d+\s*(?:[~～→,]|->|–|—)\s*#?\d+|#\d+\s*-\s*#\d+")
_EMPTY_SIDE = re.compile(r"(?i)^[\(\[（【<]*\s*(?:none\s+recorded)?\s*[\)\]）】>]*$")
_TAG_RE = re.compile(r"(?:/\*|//)\s*bypass\s*:\s*#?([A-Za-z0-9][\w.\-]*)")

META_VOCAB = {
    "kind": ("M", "V", "S", "P", "I", "H"),
    "mark": ("F", "K", "L", "R", "X"),
    "scope": ("A", "B", "C", "D"),
    "derivation": ("auto", "semi", "manual", "none", "n/a"),
}
LEDGER_NAMES = ("bypass_records.md",)

VERIFY_WORDS = re.compile(
    r"(?i)avb|digest|memcmp|unlock|verified\s*boot|verifiedboot|sbc"
    r"|hash|signature|\brsa\b|sha-?\d|secure\s*boot|rollback")


HASH_WORDS = re.compile(
    r"(?i)hash|digest|signature|\brsa\b|sha-?\d")


def _entry_text(entry):
    parts = [entry.get("heading") or ""]
    for name in ("Target", "Reason", "Method"):
        parts.extend(entry["fields"].get(name, []))
    return " ".join(parts)


def verify_touch(entry):
    """The first verification word in what an entry says it changes, or None."""
    m = VERIFY_WORDS.search(_entry_text(entry))
    return m.group(0) if m else None


def hash_touch(entry):
    """The first hash/digest/signature word in what an entry says it changes, or None."""
    m = HASH_WORDS.search(_entry_text(entry))
    return m.group(0) if m else None


def hash_engine_needed(entry):
    """The hash word when this entry needs the hardware-hash precondition, else None."""
    meta = entry.get("meta") or {}
    if "F" not in (meta.get("mark") or []) or meta.get("kind") == "M":
        return None
    return hash_touch(entry)


def find_ledger(workdir):
    src = os.path.join(workdir, "emulator")
    for name in LEDGER_NAMES:
        path = os.path.join(src, name)
        if os.path.isfile(path):
            return path
    return None


def parse_meta(raw):
    """`kind=P; mark=F,L; scope=A; derivation=semi` -> (parsed, errors)."""
    parsed, errors = {}, []
    for part in re.split(r"[;；]", raw or ""):
        part = part.strip()
        if not part:
            continue
        if "=" not in part:
            errors.append("Meta item '%s' has no '='" % part)
            continue
        key, val = [x.strip() for x in part.split("=", 1)]
        if key == "basis":
            parsed[key] = val
            continue
        if key not in META_VOCAB:
            errors.append("unknown Meta item '%s' (kind, mark, scope, derivation, basis)" % key)
            continue
        vals = [x.strip() for x in val.split(",")] if key == "mark" else [val]
        vals = [x for x in vals if x not in ("", "-")]
        bad = [x for x in vals if x not in META_VOCAB[key]]
        if bad:
            errors.append("Meta %s=%s is not in the vocabulary (allowed: %s)"
                          % (key, ",".join(bad), "|".join(META_VOCAB[key])))
        parsed[key] = vals if key == "mark" else (vals[0] if vals else "")
    return parsed, errors


def parse_ledger(text):
    """The ledger as a list of entries."""
    entries = []
    cur, last, fence = None, None, False

    def new(heading, lineno):
        ident = None
        if heading:
            m = _ID_RE.search(heading)
            ident = m.group(1) if m else None
        return {"heading": heading, "id": ident, "line": lineno, "fields": {},
                "meta_raw": None, "meta_line": None}

    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.rstrip()
        if line.lstrip().startswith("```"):
            fence = not fence
            last = None
            continue
        if fence:
            continue
        mh = _HEAD_RE.match(line)
        if mh:
            if cur is not None and cur["fields"]:
                entries.append(cur)
            cur = new(mh.group(1).strip(), lineno)
            last = None
            continue
        field = None
        for name, rx in _FIELD_PATTERNS:
            m = rx.match(line)
            if m:
                field = (name, m.group(1))
                break
        if field:
            name, val = field
            if cur is None or (name == "Target" and "Target" in cur["fields"]):
                if cur is not None and cur["fields"]:
                    entries.append(cur)
                cur = new(None, lineno)
            cur["fields"][name] = [val.strip().strip("*_` ").strip()]
            last = name
            continue
        mm = _META_RE.match(line)
        if mm and cur is not None:
            cur["meta_raw"] = mm.group(1).strip()
            cur["meta_line"] = lineno
            last = None
            continue
        if _RULE_RE.match(line):
            last = None
            continue
        if cur is not None and last and line.strip():
            cur["fields"][last].append(line.strip().lstrip("-*+> ").strip())
    if cur is not None and cur["fields"]:
        entries.append(cur)
    for e in entries:
        e["meta"], e["meta_errors"] = parse_meta(e["meta_raw"]) if e["meta_raw"] is not None \
            else ({}, [])
    return entries


def side_effect_empty(entry):
    if "Side effects" not in entry["fields"]:
        return False
    value = " ".join(entry["fields"]["Side effects"]).strip().strip("*_` ").strip()
    return bool(_EMPTY_SIDE.match(value))


def scan_tags(paths):
    """`/* bypass:<id> */` tags on patch-table rows in the emulator sources."""
    tags = []
    for p in paths:
        try:
            text = read_source(p)
        except OSError:
            continue
        for m in _TAG_RE.finditer(text):
            tags.append((m.group(1), os.path.basename(p), text.count("\n", 0, m.start()) + 1))
    return tags


def entry_signature(e):
    return (e.get("id"), e.get("heading"),
            tuple(sorted((k, tuple(v)) for k, v in e["fields"].items())), e.get("meta_raw"))


def ledger_issues(entries, tags=(), baseline=None, hash_engine=None):
    """What is wrong with the ledger as a record (not whether the bypass is wise)."""
    issues = []
    old = {entry_signature(e) for e in (baseline or [])}

    def label(e):
        return "#%s" % e["id"] if e.get("id") else (e.get("heading") or "line %d" % e["line"])

    ids = collections.Counter(e["id"] for e in entries if e.get("id"))
    for e in entries:
        if baseline is not None and entry_signature(e) in old:
            continue
        if side_effect_empty(e):
            issues.append({"kind": "side_effect_empty", "id": e.get("id"), "line": e["line"],
                           "message": "%s: Side effects is empty or '(none recorded)' - it is the "
                                      "first field read when a later run stalls" % label(e)})
        for err in e.get("meta_errors", []):
            issues.append({"kind": "meta_vocab", "id": e.get("id"), "line": e["line"],
                           "message": "%s: %s" % (label(e), err)})
        word = verify_touch(e)
        if word and "F" not in (e["meta"].get("mark") or []) and e["meta"].get("kind") != "M":
            issues.append({"kind": "verify_unlabelled", "id": e.get("id"), "line": e["line"],
                           "message": "%s: Target/Reason/Method touch the verification path ('%s') but there is "
                                      "no mark F - if the change alters or neutralises a verification result, add "
                                      "'- Meta: kind=P; mark=F; ...'; if the engine is modelled and the value is "
                                      "really computed, write kind=M (an unlabelled verification bypass is not "
                                      "allowed)%s"
                                      % (label(e), word, HASH_ROW_HINT if hash_touch(e) else "")})
        hword = hash_engine_needed(e)
        if hword and hash_engine is not None and hash_engine.get("status") != "hardware":
            issues.append({"kind": "hash_engine_row_missing", "id": e.get("id"),
                           "line": e["line"], "static_status": hash_engine.get("status"),
                           "message": "%s: a verification bypass (mark F) whose Target/Reason/Method change a "
                                      "hash or signature comparison ('%s'), but %s. The hardware-hash exception "
                                      "opens only when ANALYSIS.md holds the "
                                      "firmware-analyzer's row '%s' (a fixer cannot write it). Without the row the "
                                      "hash is treated as software and must pass unpatched - if the engine is "
                                      "modelled and the digest is really computed, write kind=M"
                                      % (label(e), hword, hash_engine_reason(hash_engine),
                                         HASH_ROW_SHAPE)})
        if e.get("heading") and _BUNDLE_RE.search(e["heading"]):
            issues.append({"kind": "bundled_ids", "id": e.get("id"), "line": e["line"],
                           "message": "%s: one heading bundles several numbers - one table row = one bypass"
                                      % label(e)})
    for ident, c in ids.items():
        if c > 1:
            issues.append({"kind": "dup_id", "id": ident, "line": None,
                           "message": "#%s is used by %d entries" % (ident, c)})
    if tags:
        tag_count = collections.Counter(t[0] for t in tags)
        for ident, c in tag_count.items():
            where = ["%s:%d" % (t[1], t[2]) for t in tags if t[0] == ident][:3]
            if ident not in ids:
                issues.append({"kind": "tag_no_entry", "id": ident, "line": None,
                               "message": "table-row tag bypass:%s (%s) has no matching entry (#%s)"
                                          % (ident, ", ".join(where), ident)})
            if c > 1:
                issues.append({"kind": "dup_tag", "id": ident, "line": None,
                               "message": "tag bypass:%s is on %d table rows (%s) - "
                                          "one table row = one bypass" % (ident, c, ", ".join(where))})
        for e in entries:
            if e.get("id") and e["meta"].get("kind") == "P" and e["id"] not in tag_count:
                issues.append({"kind": "entry_no_tag", "id": e["id"], "line": e["line"],
                               "message": "#%s is kind=P (patch) but has no matching table row (/* bypass:%s */)"
                                          % (e["id"], e["id"])})
    return issues


