"""C lexer for emulator sources: comments, literals, identifiers, numbers, adjacent-string merging."""
import re
import time

SCAN_BUDGET = 120.0          # seconds for lexing + comparing one check-1 scan


class ScanTimeout(Exception):
    """The scan did not finish inside its budget. That is a FAIL, not a pass."""


def check_deadline(deadline):
    if deadline is not None and time.monotonic() > deadline:
        raise ScanTimeout()


_WS = re.compile(r"[ \t\r\f\v]+")
_IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_NUMBER = re.compile(r"(?:0[xX]|\.?[0-9])(?:[eEpP][+-]|[0-9A-Za-z_'.])*")
_STR_BODY = re.compile(r'(?:[^"\\\n]+|\\[\s\S])*')
_CHR_BODY = re.compile(r"(?:[^'\\\n]+|\\[\s\S])*")
_DIRECTIVE = re.compile(r"#[ \t]*([A-Za-z_]\w*)")
_SKIP_DIRECTIVES = frozenset(("include", "include_next", "import", "pragma",
                              "error", "warning", "line", "ident", "sccs"))
_STR_PREFIX = frozenset(("L", "u", "U", "u8"))
_DIGITS = frozenset("0123456789")
_OPS3 = frozenset(("<<=", ">>=", "..."))
_OPS2 = frozenset(("==", "!=", "<=", ">=", "&&", "||", "++", "--", "+=", "-=",
                   "*=", "/=", "%=", "&=", "|=", "^=", "<<", ">>", "->", "##"))
ASSIGN_OPS = frozenset(("=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=",
                         "<<=", ">>="))
_ESC = re.compile(r"\\(?:(\r?\n)|x([0-9A-Fa-f]+)|([0-7]{1,3})|u([0-9A-Fa-f]{4})|"
                  r"U([0-9A-Fa-f]{8})|([\s\S]))")
_SIMPLE_ESC = {"n": 10, "t": 9, "r": 13, "a": 7, "b": 8, "f": 12, "v": 11,
               "\\": 92, "'": 39, '"': 34, "?": 63, "e": 27}


def decode_c(body):
    """Interpret C escapes."""
    out = bytearray()
    pos = 0
    for m in _ESC.finditer(body):
        out += body[pos:m.start()].encode("latin-1", "replace")
        pos = m.end()
        cont, hx, octal, u4, u8, other = m.groups()
        if cont is not None:
            continue                            # backslash-newline: line continuation
        if hx is not None:
            out.append(int(hx[-2:], 16))        # greedy hex, value truncated to a byte
        elif octal is not None:
            out.append(int(octal, 8) & 0xFF)
        elif u4 is not None or u8 is not None:
            try:
                out += chr(int(u4 or u8, 16)).encode("utf-8")
            except (ValueError, OverflowError):
                out.append(63)
        else:
            out.append(_SIMPLE_ESC.get(other, ord(other) & 0xFF))
    out += body[pos:].encode("latin-1", "replace")
    return bytes(out)


def parse_c_integer(text):
    t = text.replace("'", "")
    if len(t) > 40:
        return None                              # never feed a huge digit run to int()
    t = t.rstrip("uUlL")
    try:
        if t[:2] in ("0x", "0X"):
            return int(t[2:], 16)
        if t[:2] in ("0b", "0B"):
            return int(t[2:], 2)
        if len(t) > 1 and t[0] == "0" and t.isdigit():
            return int(t, 8)
        if t.isdigit():
            return int(t)
    except ValueError:
        return None
    return None


def _lex_quoted(src, i):
    """Lex a string or char literal starting at the quote at src[i]."""
    q = src[i]
    body_re = _STR_BODY if q == '"' else _CHR_BODY
    m = body_re.match(src, i + 1)
    j = m.end()
    closed = src.startswith(q, j)
    body = src[i + 1:j]
    nl = body.count("\n")
    if closed:
        j += 1
    elif q == "'":
        return None                              # unterminated char: not a literal
    value = decode_c(body)
    if q == '"':
        return "str", value, j, nl
    if len(value) == 1:
        return "chr", value[0], j, nl
    if not value:
        return "chr", 0, j, nl
    return "str", value, j, nl                   # multi-char constant: treat as text


def tokenize(src, deadline=None):
    """C source text (latin-1) -> list of (kind, text, value, line, in_pp)."""
    toks = []
    n = len(src)
    i, line = 0, 1
    bol, in_pp = True, False
    tick = 0
    while i < n:
        tick += 1
        if (tick & 2047) == 0:
            check_deadline(deadline)
        c = src[i]
        if c == "\n":
            if in_pp:
                toks.append(("nl", "\n", None, line, True))
                in_pp = False
            line += 1
            i += 1
            bol = True
            continue
        if c in " \t\r\f\v":
            i = _WS.match(src, i).end()
            continue
        if c == "\\":
            if src.startswith("\n", i + 1):
                i += 2
                line += 1
                continue
            if src.startswith("\r\n", i + 1):
                i += 3
                line += 1
                continue
        if c == "/":
            nxt = src[i + 1:i + 2]
            if nxt == "*":
                j = src.find("*/", i + 2)
                j = n if j < 0 else j + 2
                line += src.count("\n", i, j)
                i = j
                continue
            if nxt == "/":
                j = i + 2
                while True:
                    k = src.find("\n", j)
                    if k < 0:
                        j = n
                        break
                    if k - 1 >= i + 2 and (src[k - 1] == "\\" or
                                          (src[k - 1] == "\r" and k - 2 >= i + 2
                                           and src[k - 2] == "\\")):
                        line += 1
                        j = k + 1
                        continue
                    j = k
                    break
                i = j
                continue
        if c == "#" and bol:
            m = _DIRECTIVE.match(src, i)
            name = m.group(1) if m else ""
            if name in _SKIP_DIRECTIVES:
                j = i
                while True:
                    k = src.find("\n", j)
                    if k < 0:
                        j = n
                        break
                    if k > i and (src[k - 1] == "\\" or
                                  (src[k - 1] == "\r" and k - 2 >= i and src[k - 2] == "\\")):
                        line += 1
                        j = k + 1
                        continue
                    j = k
                    break
                i = j
                continue
            toks.append(("pp", "#", name, line, True))
            in_pp = True
            i = m.end() if m else i + 1
            bol = False
            continue
        bol = False
        if c == '"' or c == "'":
            lit = _lex_quoted(src, i)
            if lit is not None:
                kind, value, j, nl = lit
                toks.append((kind, "", value, line, in_pp))
                line += nl
                i = j
                continue
            toks.append(("op", c, None, line, in_pp))
            i += 1
            continue
        if c == "_" or ("a" <= c <= "z") or ("A" <= c <= "Z"):
            m = _IDENT.match(src, i)
            word, j = m.group(), m.end()
            if word in _STR_PREFIX and j < n and src[j] in "\"'":
                lit = _lex_quoted(src, j)
                if lit is not None:
                    kind, value, j2, nl = lit
                    toks.append((kind, "", value, line, in_pp))
                    line += nl
                    i = j2
                    continue
            toks.append(("id", word, None, line, in_pp))
            i = j
            continue
        if c in _DIGITS or (c == "." and src[i + 1:i + 2] in _DIGITS):
            m = _NUMBER.match(src, i)
            text = m.group()
            toks.append(("num", text, parse_c_integer(text), line, in_pp))
            i = m.end()
            continue
        tri, duo = src[i:i + 3], src[i:i + 2]
        if tri in _OPS3:
            op = tri
        elif duo in _OPS2:
            op = duo
        else:
            op = c
        toks.append(("op", op, None, line, in_pp))
        i += len(op)
    return toks


_PRI = re.compile(r"^(?:PRI|SCN)([diouxX])(?:8|16|32|64|MAX|PTR|LEAST\d+|FAST\d+)$")


def _strpart(tok, macros):
    if tok[0] == "str":
        return True
    if tok[0] == "id":
        return tok[1] in macros or bool(_PRI.match(tok[1]))
    return False


def _partval(tok, macros):
    if tok[0] == "str":
        return tok[2]
    if tok[1] in macros:
        return macros[tok[1]]
    m = _PRI.match(tok[1])
    return b"l" + m.group(1).encode()            # PRIx64 -> the "lx" of "%" PRIx64


def collect_macros(toks):
    macros = {}
    n = len(toks)
    i = 0
    while i < n:
        t = toks[i]
        if t[0] == "pp" and t[2] == "define" and i + 1 < n and toks[i + 1][0] == "id":
            name = toks[i + 1][1]
            j = i + 2
            body = []
            while j < n and toks[j][0] != "nl":
                body.append(toks[j])
                j += 1
            if body and all(_strpart(b, macros) for b in body) and \
                    any(b[0] == "str" or b[1] in macros for b in body):
                macros[name] = b"".join(_partval(b, macros) for b in body)
            i = j
        else:
            i += 1
    return macros


def merge_strings(toks, macros):
    """Adjacent string literals are one literal to the compiler; so they are one here."""
    out = []
    i, n = 0, len(toks)
    while i < n:
        t = toks[i]
        if _strpart(t, macros) and not (out and out[-1][0] == "pp"):
            j = i
            while j < n and _strpart(toks[j], macros) and toks[j][4] == t[4]:
                j += 1
            run = toks[i:j]
            if any(r[0] == "str" for r in run):
                out.append(("str", "", b"".join(_partval(r, macros) for r in run),
                            run[0][3], t[4]))
            else:
                out.extend(run)
            i = j
        else:
            out.append(t)
            i += 1
    return out


