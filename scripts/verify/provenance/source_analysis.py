"""Per-file facts from lexed emulator sources: output calls, literals, receive-buffer writes, timers."""
import collections
import os
import re

from .c_lexer import ASSIGN_OPS, check_deadline, collect_macros, merge_strings, tokenize

HOST_DIAG = frozenset(("error_report", "info_report", "warn_report", "qemu_log",
                       "qemu_log_mask", "error_report_once", "warn_report_once",
                       "info_report_once"))
_NAMING = re.compile(
    r"^(?:memory_region_init\w*|object_property_\w+|object_initialize\w*|object_new|"
    r"qdev_\w+|sysbus_\w+|type_register\w*|MACHINE_TYPE_NAME|blk_by_name|"
    r"qemu_chr_new|qemu_chr_fe_init|machine_class_\w+)$")
_DESC_NAMES = frozenset(("desc", "name", "fw_name"))
_KEYWORDS = frozenset(("if", "while", "switch", "return", "sizeof", "_Alignof",
                       "alignof", "__attribute__", "defined", "typeof", "__typeof__",
                       "_Static_assert", "static_assert", "else", "do", "case",
                       "goto"))
RX_SEED_NAMES = frozenset(("rx_seed", "seed_rx", "rx_inject", "inject_rx", "feed_rx"))
_RX_BUF = re.compile(r"(?i)^(?:\w*_)?(?:rx|rcv|recv|receive|rbr)"
                     r"(?:_?(?:buf|buffer|fifo|queue|data|byte|char|ring|chr))?$")
_RX_REG = re.compile(r"(?i)^(?:\w*_)?(?:rbr|rx_?(?:data|byte|char|reg|val))$")
_TIMER = re.compile(r"^(?:timer_new\w*|timer_init\w*|qemu_new_timer\w*|aio_timer_new\w*)$")
_COPY_CALLS = frozenset(("memcpy", "memmove", "memset", "strcpy", "strncpy", "strlcpy",
                         "fifo8_push", "fifo8_push_all", "fifo32_push", "fifo32_push_all"))
_STDOUT_STREAM_CALLS = frozenset(("fprintf", "fputs", "fputc", "putc", "fwrite", "vfprintf"))


class _Frame(object):
    __slots__ = ("kind", "name", "exempt", "start", "pending", "func")

    def __init__(self, kind, name, exempt, start):
        self.kind = kind          # call | group | for | brace
        self.name = name
        self.exempt = exempt      # host_diag | qemu_naming | None
        self.start = start
        self.pending = []         # literals held back until the call closes
        self.func = None


class _Run(object):
    """A comma-separated run of char/int constants inside an initializer."""
    __slots__ = ("items", "has_chr", "hexy", "line")

    def __init__(self):
        self.items = []
        self.has_chr = False
        self.hexy = False         # written as 0x.. : a byte table, not a list of codes
        self.line = 0

    def add(self, kind, value, line, text=""):
        if not self.items:
            self.line = line
        if kind == "chr":
            self.has_chr = True
            self.items.append((False, value))
            return
        if text[:2] in ("0x", "0X"):
            self.hexy = True
        if value > 0xFF:
            if value.bit_length() <= 64:
                self.items.append((True, value))
            else:
                self.items.append((False, 0xFF))   # breaks a text run
        else:
            self.items.append((False, value))


def ascii_runs(seq, minlen):
    """Runs of printable ASCII (plus tab/newline/CR) at least minlen long."""
    pat = re.compile(rb"[\x20-\x7e\t\n\r]{%d,}" % minlen)
    return [m.group() for m in pat.finditer(seq)]


def _run_candidates(run):
    items = run.items
    out, seen = [], set()
    if not any(w for (w, _v) in items):
        seq = bytes(v & 0xFF for (_w, v) in items)
        kind = "byte_array" if run.hexy and not run.has_chr else "char_list"
        for s in ascii_runs(seq, 4 if (run.hexy and not run.has_chr) else 2):
            if s not in seen:
                seen.add(s)
                out.append((kind, s))
        return out
    for order in ("little", "big"):
        parts = []
        for (wide, v) in items:
            if wide:
                parts.append(v.to_bytes(4 if v < (1 << 32) else 8, order))
            else:
                parts.append(bytes((v & 0xFF,)))
        for s in ascii_runs(b"".join(parts), 4):
            if s not in seen:
                seen.add(s)
                out.append(("wide_const", s))
    return out


def _const_strings(value):
    """A 32/64-bit constant that reads as ASCII ("NoGZ" = 0x4e6f475a)."""
    if value < 0x20202020 or value.bit_length() > 64:
        return []
    width = 4 if value < (1 << 32) else 8
    out, seen = [], set()
    for order in ("big", "little"):
        for s in ascii_runs(value.to_bytes(width, order), 4):
            if s not in seen:
                seen.add(s)
                out.append(s)
    return out


def _split_args(toks, a, b):
    args, depth, s = [], 0, a
    for k in range(a, b):
        t = toks[k]
        if t[0] == "op":
            if t[1] in ("(", "[", "{"):
                depth += 1
            elif t[1] in (")", "]", "}"):
                depth -= 1
            elif t[1] == "," and depth == 0:
                args.append((s, k))
                s = k + 1
    args.append((s, b))
    return args


def _skip_subscripts(toks, j):
    """Past `[..]` chains and `.field`/`->field` that follow them."""
    n = len(toks)
    while j < n:
        if toks[j][0] == "op" and toks[j][1] == "[":
            depth = 0
            while j < n:
                if toks[j][0] == "op" and toks[j][1] == "[":
                    depth += 1
                elif toks[j][0] == "op" and toks[j][1] == "]":
                    depth -= 1
                    if depth == 0:
                        j += 1
                        break
                j += 1
            continue
        if toks[j][0] == "op" and toks[j][1] in (".", "->") and j + 1 < n \
                and toks[j + 1][0] == "id":
            j += 2
            continue
        break
    return j


class Facts(object):
    """Everything the checks need from one source file."""

    def __init__(self, path):
        self.path = path
        self.name = os.path.basename(path)
        self.literals = []         # {"kind","value","line"} that could reach the console
        self.exempt = collections.Counter()
        self.calls = []            # (callee, line, caller or None)
        self.funcs = []            # (name, first token, last token)
        self.bare_ids = set()      # identifiers used without a call: address taken
        self.registered = []       # (position, function, line) of set_handlers
        self.timer_ids = []
        self.rx_writes = []        # (line, caller, what)
        self.macro_rx = {}         # macro name -> (line, what): an rx write in its body
        self.rx_seed = []          # (line, name)
        self.be_writes = []        # (line, caller)
        self.tx_sites = []         # (line, name)
        self.stdout_writers = []   # (line, name)
        self.int_consts = []       # (value, line)
        self.unbalanced = 0


class SourceAnalyzer:
    """Single pass over merged tokens that fills a Facts record."""

    def __init__(self, src_tokens, path, deadline):
        self.toks = merge_strings(src_tokens, collect_macros(src_tokens))
        self.n = len(self.toks)
        self.facts = Facts(path)
        self.deadline = deadline
        self.stack, self.saved = [], []
        self.closed = None
        self.cur_func = None
        self.macro_name, self.macro_next = None, False
        self.run = _Run()

    def release(self, frames):
        for fr in frames:
            if fr.pending:
                self.facts.literals.extend(fr.pending)
                fr.pending = []
            if fr.kind != "brace":
                self.facts.unbalanced += 1

    def emit(self, kind, value, line, skip_brace=False, exempt=None):
        if exempt:
            self.facts.exempt[exempt] += 1
            return
        item = {"kind": kind, "value": value, "line": line}
        owner = None
        skipped = not skip_brace
        for fr in reversed(self.stack):
            if fr.kind == "call":
                owner = fr
                break
            if fr.kind == "brace":
                if not skipped:
                    skipped = True
                    continue
                break
        if owner is not None and owner.exempt:
            owner.pending.append(item)
        else:
            self.facts.literals.append(item)

    def flush(self):
        run = self.run
        for kind, s in _run_candidates(run):
            self.emit(kind, s, run.line, skip_brace=True)
        run.items = []
        run.has_chr = False
        run.hexy = False

    def rx_write(self, line, what):
        if self.cur_func is None and self.macro_name:
            self.facts.macro_rx[self.macro_name] = (line, what)
        else:
            self.facts.rx_writes.append((line, self.cur_func, what))

    def on_call_close(self, fr, idx, line):
        toks, f, name = self.toks, self.facts, fr.name
        if name.startswith("qemu_chr_fe_set_handlers"):
            args = _split_args(toks, fr.start + 1, idx)
            for pos in (1, 2, 3):
                if pos < len(args):
                    a, b = args[pos]
                    ids = [toks[k][1] for k in range(a, b) if toks[k][0] == "id"]
                    if ids and ids[-1] != "NULL":
                        f.registered.append((pos, ids[-1], line))
        elif _TIMER.match(name):
            for k in range(fr.start + 1, idx):
                if toks[k][0] == "id":
                    f.timer_ids.append(toks[k][1])
        elif name in _COPY_CALLS:
            args = _split_args(toks, fr.start + 1, idx)
            a, b = args[0]
            zeroing = (name == "memset" and len(args) > 1 and args[1][1] - args[1][0] == 1
                       and toks[args[1][0]][0] == "num" and toks[args[1][0]][2] == 0)
            if not zeroing and any(toks[k][0] == "id" and _RX_BUF.match(toks[k][1]) for k in range(a, b)):
                self.rx_write(line, name + "()")
        if name in _STDOUT_STREAM_CALLS:
            if any(toks[k][0] == "id" and toks[k][1] == "stdout" for k in range(fr.start + 1, idx)):
                f.stdout_writers.append((line, name))
        elif name in ("write", "dprintf") and fr.start + 1 < idx \
                and toks[fr.start + 1][0] == "num" and toks[fr.start + 1][2] == 1:
            f.stdout_writers.append((line, name))

    def on_value(self, kind, text, value, line, in_list):
        usable = value is not None and (kind == "num" or isinstance(value, int))
        if kind == "num" and value is not None:
            self.facts.int_consts.append((value, line))
        if in_list and usable:
            self.run.add(kind, value, line, text)
            return
        if self.run.items:
            self.flush()
        if kind == "num" and value is not None:
            for s in _const_strings(value):
                self.emit("wide_const", s, line)

    def on_string(self, idx, value, line):
        toks = self.toks
        desc = (idx >= 3 and toks[idx - 1][0] == "op" and toks[idx - 1][1] == "="
                and toks[idx - 2][0] == "id" and toks[idx - 2][1] in _DESC_NAMES
                and toks[idx - 3][0] == "op" and toks[idx - 3][1] == "->")
        self.emit("string", value, line, exempt="qemu_naming" if desc else None)

    def on_identifier(self, idx, text, line):
        toks, n, f = self.toks, self.n, self.facts
        if self.macro_next:
            self.macro_name, self.macro_next = text, False
        nxt = toks[idx + 1] if idx + 1 < n else None
        called = nxt is not None and nxt[0] == "op" and nxt[1] == "("
        if called:
            if text in RX_SEED_NAMES:
                f.rx_seed.append((line, text))
        else:
            f.bare_ids.add(text)
        prev = toks[idx - 1] if idx else None
        if _RX_BUF.match(text) and nxt is not None and nxt[0] == "op" and nxt[1] == "[":
            j = _skip_subscripts(toks, idx + 1)
            decl = prev is not None and prev[0] == "id" and prev[1] not in ("else", "do", "return", "case")
            zero = (j + 2 < n and toks[j][1] == "=" and toks[j + 1][0] == "num"
                    and toks[j + 1][2] == 0 and toks[j + 2][0] == "op"
                    and toks[j + 2][1] in (";", ",", ")"))
            if j < n and toks[j][0] == "op" and toks[j][1] in ASSIGN_OPS and not decl and not zero:
                self.rx_write(line, text + "[]")
        elif _RX_REG.match(text) and nxt is not None and nxt[0] == "op" and nxt[1] in ASSIGN_OPS:
            decl = (prev is not None and
                    ((prev[0] == "id" and prev[1] not in ("else", "do", "return", "case"))
                     or (prev[0] == "op" and prev[1] == "*" and idx >= 2
                         and toks[idx - 2][0] == "id" and toks[idx - 2][1] not in _KEYWORDS)))
            if not decl:
                self.rx_write(line, text)

    def on_open_paren(self, idx, line, pp):
        toks, n, f = self.toks, self.n, self.facts
        prev = toks[idx - 1] if idx else None
        name = prev[1] if (prev is not None and prev[0] == "id") else None
        if name == "for":
            frame_kind = "for"
        elif name is None or name in _KEYWORDS:
            frame_kind = "group"
        else:
            frame_kind = "call"
        exempt = None
        if frame_kind == "call":
            if name in HOST_DIAG:
                exempt = "host_diag"
            elif name == "fprintf" and idx + 2 < n and toks[idx + 1][1] == "stderr" and toks[idx + 2][1] == ",":
                exempt = "host_diag"
            elif _NAMING.match(name):
                exempt = "qemu_naming"
            if (self.cur_func is not None or pp) and not (pp and name == self.macro_name):
                f.calls.append((name, line, self.cur_func))
            if name.startswith("qemu_chr_fe_write") or name in ("qemu_chr_write", "qemu_chr_write_all"):
                f.tx_sites.append((line, name))
            elif name.startswith("qemu_chr_be_write"):
                f.be_writes.append((line, self.cur_func))
            elif name in ("printf", "vprintf", "puts", "putchar"):
                f.stdout_writers.append((line, name))
        self.stack.append(_Frame(frame_kind, name, exempt, idx))

    def on_close_paren(self, idx, line):
        stack = self.stack
        if stack and stack[-1].kind in ("call", "group", "for"):
            fr = stack.pop()
            if fr.pending:
                self.facts.exempt[fr.exempt] += len(fr.pending)
                fr.pending = []
            self.closed = (fr.name, fr.kind, idx)
            if fr.kind == "call":
                self.on_call_close(fr, idx, line)
        else:
            self.facts.unbalanced += 1

    def on_open_brace(self, idx, pp):
        closed = self.closed
        is_func = (not pp and self.cur_func is None and closed is not None
                   and all(x.kind == "brace" and not x.func for x in self.stack)
                   and closed[2] == idx - 1 and closed[1] == "call"
                   and closed[0] not in _KEYWORDS)
        fr = _Frame("brace", None, None, idx)
        if is_func:
            fr.func = closed[0]
            self.cur_func = closed[0]
        self.stack.append(fr)

    def on_close_brace(self, idx):
        stack = self.stack
        while stack and stack[-1].kind != "brace":
            self.release([stack.pop()])
        if stack:
            fr = stack.pop()
            if fr.func:
                self.facts.funcs.append((fr.func, fr.start, idx))
                self.cur_func = None
        else:
            self.facts.unbalanced += 1

    def on_operator(self, idx, text, line, pp):
        if text == "(":
            self.on_open_paren(idx, line, pp)
        elif text == ")":
            self.on_close_paren(idx, line)
        elif text == "{":
            self.on_open_brace(idx, pp)
        elif text == "}":
            self.on_close_brace(idx)
        elif text == ";":
            while self.stack and self.stack[-1].kind in ("call", "group"):
                self.release([self.stack.pop()])

    def step(self, idx):
        kind, text, value, line, pp = self.toks[idx]
        top = self.stack[-1] if self.stack else None
        in_list = top is not None and top.kind == "brace"
        if kind in ("chr", "num"):
            self.on_value(kind, text, value, line, in_list)
            return
        if in_list and self.run.items and kind == "op" and text == ",":
            return
        if self.run.items:
            self.flush()
        if kind == "pp":
            self.saved.append((self.stack, self.closed))
            self.stack, self.closed = [], None
            self.macro_name, self.macro_next = None, value == "define"
        elif kind == "nl":
            self.release(self.stack)
            self.stack, self.closed = self.saved.pop() if self.saved else ([], None)
            self.macro_name, self.macro_next = None, False
        elif kind == "str":
            self.on_string(idx, value, line)
        elif kind == "id":
            self.on_identifier(idx, text, line)
        elif kind == "op":
            self.on_operator(idx, text, line, pp)

    def analyze(self):
        for idx in range(self.n):
            if (idx & 4095) == 0:
                check_deadline(self.deadline)
            self.step(idx)
        if self.run.items:
            self.flush()
        self.release(self.stack)
        for stack, _closed in self.saved:
            self.release(stack)
        return self.facts


def analyze(src_tokens, path, deadline=None):
    return SourceAnalyzer(src_tokens, path, deadline).analyze()


def read_source(path):
    with open(path, "rb") as fh:
        return fh.read().decode("latin-1")


def analyze_file(path, deadline=None):
    return analyze(tokenize(read_source(path), deadline), path, deadline)


def analyze_files(paths, deadline=None):
    return [analyze_file(p, deadline) for p in paths]


