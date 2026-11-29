"""Provenance checks: source-to-console, firmware strings, receive buffer, bypass records."""
import sys
from pathlib import Path

_LIB = str(Path(__file__).resolve().parents[2] / "lib")
if _LIB not in sys.path:
    sys.path.insert(0, _LIB)
