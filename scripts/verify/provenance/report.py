"""Verification-bypass report and verdict phrase (reported, not a check)."""
import os
import re

from .analysis_facts import hash_engine_state
from .bypass_records import hash_engine_needed, verify_touch
from .firmware_strings import line_shape, load_storage_kinds
from .guest_console import LINE_SPLIT

STATUS_TOKENS_FILE = "status_tokens.txt"
FIRMWARE_STATUS_TOKENS = ()


def read_status_tokens(workdir):
    """The tokens the firmware-analyzer derived for this firmware (empty when it has not)."""
    path = os.path.join(workdir, STATUS_TOKENS_FILE)
    out = []
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                tok = raw.rstrip("\r\n").split("\t", 1)[0].strip()
                if tok and not tok.startswith("#") and tok not in out:
                    out.append(tok)
    except OSError:
        pass
    return out
FAIL_MARKER = re.compile(rb"(?i)fail|error|invalid|mismatch|corrupt|reject|denied|panic")


def gpt_partitions(image_path):
    """name -> (start_byte, size_bytes) read from the GPT of a storage image."""
    import struct
    out = {}
    try:
        with open(image_path, "rb") as fh:
            for bs in (512, 4096):
                fh.seek(bs)
                hdr = fh.read(92)
                if hdr[:8] != b"EFI PART":
                    continue
                entries_lba, count, esize = struct.unpack_from("<QII", hdr, 72)
                fh.seek(entries_lba * bs)
                raw = fh.read(min(count, 1024) * esize)
                for i in range(min(count, 1024)):
                    e = raw[i * esize:(i + 1) * esize]
                    if len(e) < 128 or e[:16] == b"\0" * 16:
                        continue
                    start, end = struct.unpack_from("<QQ", e, 32)
                    name = e[56:128].decode("utf-16-le", "replace").split("\0")[0]
                    out[name] = {"start": start * bs, "size": (end - start + 1) * bs,
                                 "block_size": bs}
                return out
    except (OSError, struct.error):
        return out
    return out


def _avb_footer(image_path, part):
    try:
        with open(image_path, "rb") as fh:
            tail = min(part["size"], 1 << 20)
            fh.seek(part["start"] + part["size"] - tail)
            return b"AVBf" in fh.read(tail)
    except OSError:
        return False


def negative_result(pos_lines, neg_lines):
    """Did the firmware reject the corrupted image?"""
    pos_shapes = {line_shape(ln) for ln in pos_lines}
    new = []
    for ln in neg_lines:
        if FAIL_MARKER.search(ln) and line_shape(ln) not in pos_shapes:
            new.append(ln.decode("latin-1")[:160])
            if len(new) >= 20:
                break
    return {"performed": True, "rejected": bool(new), "new_failure_lines": new[:5]}


def bypass_report(workdir, entries, console, neg_lines=None, storage_image=None,
                  provenance=None, manifest=None, status_tokens=(), hash_state=None):
    """verify_bypass {count, signals, status, hash_engine}. Signals (a)-(e) of verification.md §7."""
    signals = []

    flagged = []
    for e in entries:
        meta = e.get("meta") or {}
        why = None
        if "F" in (meta.get("mark") or []):
            why = "mark F"
        else:
            word = verify_touch(e)
            if word:
                why = "'%s' in the heading, Target, Reason or Method" % word
        if why:
            flagged.append({"id": e.get("id"), "heading": (e.get("heading") or "")[:80],
                            "why": why})
    signals.append({"id": "ledger", "label": "verification-bypass entries in the bypass ledger (mark F, or avb, "
                                             "digest, "
                    "memcmp, unlock, verifiedboot, sbc, hash, signature ... in the heading, Target, Reason or "
                    "Method)", "count": len(flagged),
                    "items": flagged[:50]})

    kinds = load_storage_kinds(workdir, provenance, manifest)
    image = storage_image or os.path.join(workdir, "storage", "storage.img")
    parts = gpt_partitions(image) if os.path.isfile(image) else {}
    forged = []
    for name, v in sorted(kinds.items()):
        if v["kind"] == "forged":
            ent = {"partition": name}
            if name in parts:
                ent["avb_footer"] = _avb_footer(image, parts[name])
            forged.append(ent)
    signals.append({"id": "forged_storage", "label": "forged partitions of the storage (kind=forged, AVB footer)",
                    "count": len(forged), "items": forged})

    mods = [{"partition": n} for n, v in sorted(kinds.items()) if v["kind"] == "modified"]
    signals.append({"id": "modified_images", "label": "image modification (I) - bytes of a signed image changed",
                    "count": len(mods), "items": mods})

    text = console["bytes"] if isinstance(console, dict) else console
    seen = []
    tokens = []
    for tok in tuple(FIRMWARE_STATUS_TOKENS) + tuple(read_status_tokens(workdir)) + tuple(status_tokens):
        if tok and tok not in tokens:
            tokens.append(tok)
    for tok in tokens:
        b = tok.encode("utf-8")
        at = text.find(b)
        if at >= 0:
            ln = text.rfind(b"\n", 0, at) + 1
            end = text.find(b"\n", at)
            seen.append({"token": tok, "line": text[ln:end if end >= 0 else None]
                         .decode("latin-1")[:160]})
    signals.append({"id": "firmware_status",
                    "label": "the firmware's own status lines (guest console)" +
                             ("" if tokens else " - not searched: no derived tokens (status_tokens.txt)"),
                    "count": len(seen), "items": seen})

    if neg_lines is None:
        neg = {"performed": False, "rejected": None, "new_failure_lines": []}
        signals.append({"id": "negative_test", "label": "negative test (corrupted image) - not run: "
                        "firmware verification not proven", "count": 0,
                        "items": []})
    else:
        pos = console["lines"] if isinstance(console, dict) else \
            [ln for ln in LINE_SPLIT.split(console) if ln]
        neg = negative_result(pos, neg_lines)
        signals.append({"id": "negative_test",
                        "label": "negative test (corrupted image)" +
                                 (" - the firmware rejected the corruption" if neg["rejected"]
                                  else " - no failure after the corruption (evidence that verification is bypassed)"),
                        "count": 0 if neg["rejected"] else 1,
                        "items": [] if neg["rejected"] else [{"detail": "no new failure line"}]})
    count = sum(s["count"] for s in signals)
    hstate = hash_state if hash_state is not None else hash_engine_state(workdir)
    needed = [{"id": e.get("id"), "heading": (e.get("heading") or "")[:80], "word": w}
              for e in entries for w in [hash_engine_needed(e)] if w]
    hash_engine = {"row": hstate["status"] == "hardware", "status": hstate["status"],
                   "value": hstate["value"], "evidence": hstate["evidence"],
                   "line": hstate["line"], "conflict": hstate["conflict"],
                   "static": hstate["path"] if hstate["exists"] else None,
                   "needed_by": needed,
                   "unbacked": [n["id"] or n["heading"] for n in needed
                                if hstate["status"] != "hardware"]}
    return {"count": count, "status": "present" if count else "none",
            "signals": signals, "negative_test": neg,
            "unproven": neg_lines is None, "hash_engine": hash_engine}


def bypass_count_text(n):
    """`1 verification bypass` / `N verification bypasses`: the count phrase of the verdict."""
    return "%d verification bypass%s" % (n, "" if n == 1 else "es")


def verdict_label(checks_ok, bypass_count):
    if checks_ok:
        if bypass_count:
            return ("VERIFIED (provenance checks passed) · %s · verify_ok: reached_bypassed"
                    % bypass_count_text(bypass_count))
        return "provenance checks passed"
    if bypass_count:
        return "UNVERIFIED (provenance checks failed) · %s" % bypass_count_text(bypass_count)
    return "provenance checks failed"


