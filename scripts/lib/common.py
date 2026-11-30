"""Shared helpers for BootWeaver scripts: JSON/JSONL I/O, integer parsing, profile parsing, paths."""
from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
PLUGIN_ROOT = SCRIPTS_DIR.parent
PROFILES_DIR = PLUGIN_ROOT / "profiles"


def read_json(path: str | Path, default: Any = None) -> Any:
    """Parsed JSON from `path`, or `default` when the file is missing or unreadable."""
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return default


def read_jsonl(path: str | Path) -> list:
    """Rows of a JSON Lines file; blank and corrupt lines are skipped."""
    rows = []
    try:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    rows.append(json.loads(line))
                except json.JSONDecodeError:
                    continue
    except OSError:
        return []
    return rows


def write_json(path: str | Path, data: Any, indent: int | None = 2) -> None:
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False, indent=indent)


def append_jsonl(path: str | Path, row: Any) -> None:
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(row, ensure_ascii=False) + "\n")


def parse_int(value: Any) -> int | None:
    """int from a JSON number or a decimal / 0x / 0o / 0b string; None when it is not one."""
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    try:
        return int(str(value).strip(), 0)
    except (TypeError, ValueError):
        return None


def parse_hex(value: Any) -> int | None:
    """int from a JSON number, "0x48c03000" or bare hex "48c03000"; None when it is not one."""
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    try:
        return int(str(value).strip(), 16)
    except (TypeError, ValueError):
        return None


def memparse(value: Any) -> int:
    """int from 12, "0xe0000", "917504", "256K", "1M" (the kernel's memparse); ValueError otherwise."""
    if isinstance(value, bool):
        raise ValueError("bool")
    if isinstance(value, int):
        return value
    text = str(value).strip()
    mult = 1
    if text and text[-1] in "kKmMgG":
        mult = {"k": 1 << 10, "m": 1 << 20, "g": 1 << 30}[text[-1].lower()]
        text = text[:-1]
    return int(text, 0) * mult


def stage_entry_pc(stage: dict) -> tuple[int | None, str | None]:
    """(pc, how) a boot_stages.json stage is entered at: its entry_pc, else load_base + (entry offset - range start)."""
    pc = parse_hex(stage.get("entry_pc"))
    if pc is not None:
        return pc, "entry_pc"
    base = stage.get("base")
    load = base.get("load_base") if isinstance(base, dict) else base
    load = parse_hex(load) if load is not None else None
    off = stage.get("entry_pc_file_offset")
    rng = stage.get("file_range") or [None, None]
    if load is None or off is None or rng[0] is None:
        return None, None
    return load + (off - rng[0]), "base+entry_offset"


def profile_path(family: str) -> Path:
    return PROFILES_DIR / f"{family}.yaml"


def profile_scalar(raw: str) -> str:
    """A one-line YAML scalar without quotes or a trailing comment."""
    raw = raw.strip()
    if raw[:1] in ("'", '"'):
        end = raw.find(raw[0], 1)
        return raw[1:end] if end > 0 else raw[1:]
    return re.split(r"[ \t]#", raw, maxsplit=1)[0].strip()


def profile_list(raw: str) -> list[str]:
    """`a, "b", 'c'` -> ['a', 'b', 'c'], empty items dropped."""
    return [item for item in (profile_scalar(part) for part in raw.split(",")) if item]


def profile_top_key(text: str, key: str) -> str | None:
    """Raw value of an unindented `key: value` line, or None."""
    match = re.search(rf"^{re.escape(key)}:[ \t]*(.*?)[ \t]*$", text, re.M)
    return match.group(1) if match else None


def profile_block(text: str, key: str) -> dict[str, list[str]]:
    """`key:` followed by indented `name: [a, b]` lines -> {name: [a, b]}."""
    block = re.search(rf"^\s*{re.escape(key)}:\s*$(.*?)(?=^\S|\Z)", text, re.M | re.S)
    if not block:
        return {}
    entries = {}
    for line in block.group(1).splitlines():
        match = re.match(r"\s+([a-z0-9_]+):\s*\[(.*)\]\s*$", line)
        if match:
            entries[match.group(1)] = [item.strip().strip("\"'") for item in match.group(2).split(",")
                                       if item.strip().strip("\"'")]
    return entries
