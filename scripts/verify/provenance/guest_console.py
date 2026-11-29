"""Guest console reader: UART log plus memory-dump kernel log, with QEMU host lines removed."""
import os
import re

_HOST_LINE = re.compile(rb"^(?:\d+(?:\.\d+)?\s+)?qemu-system-[A-Za-z0-9_]+:\s")
_HOST_MID = re.compile(rb"(?:\d+\.\d+\s+)?qemu-system-[A-Za-z0-9_]+:\s")
LINE_SPLIT = re.compile(rb"[\r\n]+")
_KLINE = re.compile(rb"^\s*\d+(?:\.\d+)?\s(.*)$")


def filter_host(data):
    """(guest_lines, dropped): bytes -> lines with QEMU's own diagnostics removed."""
    lines, dropped = [], 0
    for ln in LINE_SPLIT.split(data):
        if not ln:
            continue
        if _HOST_LINE.match(ln):
            dropped += 1
            continue
        m = _HOST_MID.search(ln)
        if m:                                    # a host line glued after guest text
            dropped += 1
            ln = ln[:m.start()]
            if not ln.strip():
                continue
        lines.append(ln)
    return lines, dropped


def read_guest_console(console_path, memory_log_path=None):
    """The guest console = UART lines + the merged memory-dump kernel log."""
    uart_raw = b""
    if console_path and os.path.isfile(console_path):
        with open(console_path, "rb") as fh:
            uart_raw = fh.read()
    uart, dropped = filter_host(uart_raw)
    mem, mem_dropped = [], 0
    if memory_log_path and os.path.isfile(memory_log_path):
        with open(memory_log_path, "rb") as fh:
            lines, mem_dropped = filter_host(fh.read())
        for ln in lines:
            m = _KLINE.match(ln)
            mem.append(m.group(1) if m else ln)
    lines = uart + mem
    return {"lines": lines, "bytes": b"\n".join(lines) + (b"\n" if lines else b""),
            "uart_lines": len(uart), "memory_log_lines": len(mem),
            "host_dropped": dropped + mem_dropped, "uart_bytes": len(uart_raw)}


class ConsoleView(object):
    def __init__(self, lines):
        seen, uniq = set(), []
        for ln in lines:
            if ln not in seen:
                seen.add(ln)
                uniq.append(ln)
        self.lines = lines
        self.blob = b"\n".join(uniq)
        self.lineset = {ln.strip() for ln in uniq}

    @classmethod
    def of(cls, console):
        if isinstance(console, ConsoleView):
            return console
        if isinstance(console, dict):
            return cls(console["lines"])
        return cls([ln for ln in LINE_SPLIT.split(console) if ln])


