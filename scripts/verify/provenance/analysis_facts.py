"""Facts read from ANALYSIS.md: the hash_engine row and the address-window table."""
import os
import re

from .source_analysis import read_source

STATIC_NAME = "ANALYSIS.md"

HASH_ROW_SHAPE = "| hash_engine | hardware | <evidence: function address or SMC id (0x…)> |"
HASH_ROW_HINT = (" (a hash or signature comparison also needs, besides mark F, the hash_engine row in ANALYSIS.md: %s)"
                 % HASH_ROW_SHAPE)
HASH_ENGINE_VALUES = ("hardware", "software")
_HASH_ENGINE_LINE = re.compile(
    r"^[\s>\-*+]*[`*_]*hash[_ -]engine[`*_]*\s*[:：=]\s*[`*_]*(\w+)[`*_]*(.*)$", re.I)
_FENCE_RE = re.compile(r"^\s*(?:```|~~~)")
_NO_EVIDENCE = re.compile(
    r"^[\W_]*$"
    r"|^[\W_]*(?:undetermined|unconfirmed|unknown|n/?a|tbd|todo)(?![A-Za-z0-9_])", re.I)
_HEDGE = re.compile(
    r"[?？]"
    r"|(?<![A-Za-z0-9_])(?:maybe|perhaps|probably|possibly|likely|unsure|unclear|undetermined|"
    r"undecided|unverified|unconfirmed|guess(?:ed)?|presumably|assumed|tentative(?:ly)?)"
    r"(?![A-Za-z0-9_])", re.I)
_HEX_LITERAL = re.compile(r"0[xX][0-9A-Fa-f]+")


def _unresolved(text):
    """True when a cell or evidence text says nothing was derived (placeholder) or only guesses (hedged)."""
    return bool(_NO_EVIDENCE.search(text) or _HEDGE.search(text))


def _clean_cell(cell):
    return re.sub(r"^[\s`*_]+|[\s`*_]+$", "", cell)


def _table_cells(line):
    """The cells of a markdown table row, or None when the line is not one."""
    line = line.strip()
    if not line.startswith("|"):
        return None
    return [_clean_cell(c) for c in line.strip("|").split("|")]


def _is_separator(cells):
    return bool(cells) and all(re.fullmatch(r":?-{1,}:?", c.replace(" ", "")) for c in cells if c) \
        and any(cells)


def parse_hash_engine_rows(text):
    """Every `hash_engine` row in ANALYSIS.md text (table row or one-line form), in file order."""
    rows, fence = [], False
    for lineno, raw in enumerate(text.splitlines(), 1):
        if _FENCE_RE.match(raw):
            fence = not fence
            continue
        if fence:
            continue
        value = evidence = None
        cells = _table_cells(raw)
        if cells is not None:
            if len(cells) < 2 or re.sub(r"[\s-]+", "_", cells[0].lower()) != "hash_engine":
                continue
            value = cells[1].lower()
            evidence = " | ".join(c for c in cells[2:] if c)
            hedged = bool(_HEDGE.search(cells[1]) or _HEDGE.search(evidence))
            form = "table"
        else:
            m = _HASH_ENGINE_LINE.match(raw.strip())
            if not m:
                continue
            value = m.group(1).lower()
            hedged = bool(_HEDGE.search(m.group(2)))
            evidence = re.sub(r"^[\s(（\[,;:—–\-]*", "", m.group(2).strip())
            evidence = re.sub(r"^(?:evidence|basis)\s*[:：=]?\s*", "", evidence, flags=re.I)
            evidence = evidence.rstrip(") ）]").strip()
            form = "line"
        has_value = value in HASH_ENGINE_VALUES
        has_evidence = bool(evidence) and not _NO_EVIDENCE.search(evidence) \
            and bool(_HEX_LITERAL.search(evidence)) and not hedged
        rows.append({"line": lineno, "form": form, "value": value, "evidence": evidence,
                     "ok": has_value and has_evidence,
                     "has_value": has_value, "has_evidence": has_evidence,
                     "hedged": hedged})
    return rows


def hash_engine_state(workdir):
    """What ANALYSIS.md says about where the firmware's digest is computed."""
    path = os.path.join(workdir, STATIC_NAME)
    st = {"path": path, "exists": False, "status": "no_static", "value": None,
          "evidence": None, "line": None, "rows": 0, "conflict": False, "ignored": []}
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError:
        return st
    st["exists"] = True
    rows = parse_hash_engine_rows(text)
    st["rows"] = len(rows)
    usable = [r for r in rows if r["ok"]]
    if usable:
        last = usable[-1]
        st.update(status=last["value"], value=last["value"], evidence=last["evidence"],
                  line=last["line"], conflict=len({r["value"] for r in usable}) > 1)
    elif rows:
        st["status"] = "unevidenced"
    else:
        st["status"] = "absent"
    st["ignored"] = [{"line": r["line"], "value": r["value"], "has_evidence": r["has_evidence"],
                      "hedged": r["hedged"]}
                     for r in rows if not r["ok"]]
    return st


def hash_engine_reason(state):
    """Why the precondition does not hold, in one clause."""
    status = (state or {}).get("status")
    if status == "no_static":
        return "there is no ANALYSIS.md"
    if status == "software":
        return ("the hash_engine row of ANALYSIS.md (line %s) says software - when software computes "
                "the hash the exception does not open" % state.get("line"))
    if status == "unevidenced":
        bad = state.get("ignored") or [{}]
        if bad[-1].get("hedged"):
            return ("the hash_engine row of ANALYSIS.md (line %s) is a guess (a question mark, "
                    "undetermined, maybe) and does not count as a derived fact (re-derive the function "
                    "address or SMC id (0x…) in the evidence cell and state it plainly)" % bad[-1].get("line"))
        return ("the hash_engine row of ANALYSIS.md (line %s) has no function address or SMC id (0x…) "
                "in its evidence cell, or its value is not hardware or software, so it does not count "
                "as a derived fact" % bad[-1].get("line"))
    return "ANALYSIS.md has no row saying the hash is computed by a hardware engine"


_HEADING_ANY = re.compile(r"^\s{0,3}(#{1,6})\s+(.*)$")
_WINDOW_LABEL = re.compile(r"(?i)address[\s_-]*windows?")
ADDRESS_WINDOW_COLUMNS = ("base", "size", "name", "source", "model", "phase", "kind",
                          "evidence", "bypass", "security_effect")
_MIXED_MARKER = "handoff_tick"


def _col_name(cell):
    return re.sub(r"[\s-]+", "_", _clean_cell(cell).lower())


def is_mixed_arch(paths):
    """True when an emulator source carries the mixed-architecture template's handoff tick."""
    for p in paths or ():
        try:
            if _MIXED_MARKER in read_source(p):
                return True
        except OSError:
            continue
    return False


def address_window_tables(text):
    """(tables, in_section_count): the tables of ANALYSIS.md that are address-window tables."""
    tables, fence, open_section = [], False, False
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        raw = lines[i]
        if _FENCE_RE.match(raw):
            fence = not fence
            i += 1
            continue
        if fence:
            i += 1
            continue
        cells = _table_cells(raw)
        if cells is None:
            if _HEADING_ANY.match(raw):
                open_section = bool(_WINDOW_LABEL.search(raw))
            elif raw.strip() and len(raw.strip()) <= 80 and _WINDOW_LABEL.search(raw):
                open_section = True
            i += 1
            continue
        nxt = _table_cells(lines[i + 1]) if i + 1 < len(lines) else None
        if nxt is None or not _is_separator(nxt):
            i += 1
            continue
        header = [_col_name(c) for c in cells]
        rows = []
        j = i + 2
        while j < len(lines):
            rc = _table_cells(lines[j])
            if rc is None:
                break
            if any(rc):
                rows.append(rc)
            j += 1
        by_columns = "base" in header and "size" in header and \
            any(c in header for c in ("source", "model", "security_effect", "phase", "kind"))
        if open_section or by_columns:
            tables.append({"line": i + 1, "header": header, "rows": rows,
                           "by_heading": bool(open_section)})
        i = j
    return tables


def address_windows_report(workdir, sources=()):
    """The ANALYSIS.md "address windows" table as a REFERENCE indicator (never a blocking check)."""
    if not is_mixed_arch(sources):
        return {"applicable": False, "status": None, "windows": None,
                "note": "not a mixed-architecture emulator, so the Address windows table was not read "
                        "(no %s in the emulator source)" % _MIXED_MARKER}
    out = {"applicable": True, "status": "missing", "tables": 0, "windows": 0,
           "missing_columns": [], "security_effect_empty": 0, "security_effect_undetermined": 0,
           "security_effect_true": 0, "note": None}
    path = os.path.join(workdir, STATIC_NAME)
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError:
        out["note"] = "there is no ANALYSIS.md"
        return out
    tables = address_window_tables(text)
    out["tables"] = len(tables)
    if not tables:
        out["note"] = ("ANALYSIS.md has no Address windows table - the record of the windows the emulator "
                       "opened, the values it overrode and the values it assumed does not reach the classifier and "
                       "the fixers")
        return out
    missing = []
    for t in tables:
        for col in ADDRESS_WINDOW_COLUMNS:
            if col not in t["header"] and col not in missing:
                missing.append(col)
        idx = t["header"].index("security_effect") if "security_effect" in t["header"] else None
        for r in t["rows"]:
            out["windows"] += 1
            cell = r[idx] if idx is not None and idx < len(r) else ""
            if not cell or re.fullmatch(r"[\W_]*", cell):
                out["security_effect_empty"] += 1
            elif _unresolved(cell):
                out["security_effect_empty"] += 1
                out["security_effect_undetermined"] += 1
            elif cell.lower() in ("true", "yes", "y"):
                out["security_effect_true"] += 1
    out["missing_columns"] = missing
    out["status"] = "columns_incomplete" if missing else "present"
    if missing:
        out["note"] = "missing columns: %s" % ", ".join(missing)
    return out


