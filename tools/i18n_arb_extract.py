#!/usr/bin/env python3
"""Extract every UiText.t / UiText.count / UiText.hostGroup call site from lib/.

Outputs tools/i18n_arb_worklist.json:
  {
    "literals":      [{"zh","en","uses","files"}...],   # static string pairs
    "interpolated":  [{"zh","en","uses","files"}...],   # pairs containing $ / ${}
    "count_units":   [{"n_expr","zhUnit","enUnit","uses"}...],
    "expr_reports":  [{"kind","file","line","args":[...]]...}],  # calls we can't auto-migrate
    "interp_shapes": [{"placeholder":"<name>","examples":[...], "uses":N}...]  # placeholder name form
  }
"""

import json
import os
import re
import sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
LIB = os.path.join(ROOT, "ai_terminal", "lib")
OUT = os.path.join(ROOT, "tools", "i18n_arb_worklist.json")

CALL = re.compile(r"\bUiText\.(t|count|hostGroup)\s*\(")

LIT_START = re.compile(r'["\']')


def split_top_level(s):
    """Split a balanced Dart argument list at top-level commas. Aware of
    single- and double-quoted strings, ${} interpolation and nesting."""
    parts = []
    start = 0
    depth = 0
    i = 0
    n = len(s)
    while i < n:
        c = s[i]
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        elif c == '"' or c == "'":
            i += 1
            while i < n:
                if s[i] == "\\":
                    i += 2
                    continue
                if s[i] == c:
                    break
                if s[i] == "${":
                    # balanced interpolation
                    j = i + 1
                    d = 0
                    while j < n:
                        ch = s[j]
                        if ch == "(":
                            d += 1
                        elif ch == ")":
                            d -= 1
                        elif ch == "}":
                            if d == 0:
                                i = j
                                break
                            d -= 1
                        elif ch == '"' or ch == "'":
                            j += 1
                            while j < n and s[j] != ch:
                                if s[j] == "\\":
                                    j += 2
                                else:
                                    j += 1
                            j -= 1
                        j += 1
                    if d != 0:
                        # unterminated; fall back to just move on
                        pass
                    else:
                        i = j
                i += 1
        elif c == "," and depth == 0:
            parts.append(s[start:i].strip())
            start = i + 1
        i += 1
    parts.append(s[start:].strip())
    return parts


def decode_dart_escapes(s):
    """Decode Dart escape sequences inside a string literal body:
    \\\\ (backslash), \\' \\" (quotes), \\n \\r \\t \\0-\\7 (octal/bell),
    \\xHH (hex), \\uHHHH / \\u{...} (unicode), \\$ (literal dollar).
    Unknown escapes like \\. keep the literal backslash (matches Dart, which
    treats them as the unknown char itself, not an error)."""
    out = []
    i = 0
    n = len(s)
    while i < n:
        c = s[i]
        if c != "\\" or i + 1 >= n:
            out.append(c)
            i += 1
            continue
        nxt = s[i + 1]
        i += 2
        if nxt == "n":
            out.append("\n")
        elif nxt == "r":
            out.append("\r")
        elif nxt == "t":
            out.append("\t")
        elif nxt == "b":
            out.append("\b")
        elif nxt == "f":
            out.append("\f")
        elif nxt == "v":
            out.append("\v")
        elif nxt == "0":
            out.append("\0")
        elif nxt in "1234567":
            # octal, up to 3 digits
            j = s[i:i + 2]
            num = nxt
            for ch in j:
                if ch in "01234567" and len(num) < 3:
                    num += ch
                    i += 1
            out.append(chr(int(num, 8)))
        elif nxt == "x":
            j = s[i:i + 2]
            if len(j) == 2 and all(ch in "0123456789abcdefABCDEF" for ch in j):
                out.append(chr(int(j, 16)))
                i += 2
            else:
                out.append("\\x")
        elif nxt == "u":
            if i < n and s[i] == "{":
                k = s.find("}", i)
                if k != -1:
                    hexd = s[i + 1:k]
                    if hexd and all(ch in "0123456789abcdefABCDEF" for ch in hexd):
                        out.append(chr(int(hexd, 16)))
                        i = k + 1
                    else:
                        out.append("\\u{")
                else:
                    out.append("\\u{")
            else:
                hexd = s[i:i + 4]
                if len(hexd) == 4 and all(ch in "0123456789abcdefABCDEF" for ch in hexd):
                    out.append(chr(int(hexd, 16)))
                    i += 4
                else:
                    out.append("\\u")
        elif nxt == "$":
            out.append("$")
        elif nxt in "'\"":
            out.append(nxt)
        elif nxt == "\\":
            out.append("\\")
        else:
            # Dart: unknown escape is the escaped char itself.
            out.append(nxt)
    return "".join(out)


def lit_val(lit):
    return decode_dart_escapes(lit[1:-1])


def is_string_literal(s):
    return (len(s) >= 2 and s[0] in "\"'" and s[-1] == s[0]
            and not re.match(r'^["\'].*".*\'.*$', s)) or False


def has_interp(s):
    """True if a literal contains $name or ${...} interpolation."""
    return "$" in s


def placeholders(s):
    """Return the placeholder names used in a literal: for $name -> name,
    for ${expr} -> expr (may itself contain sub- expressions)."""
    out = []
    i = 0
    while i < len(s):
        if s[i] == "$":
            j = i + 1
            if j < len(s) and s[j] == "{":
                d = 0
                k = j
                while k < len(s):
                    if s[k] == "{":
                        d += 1
                    elif s[k] == "}":
                        d -= 1
                        if d == 0:
                            expr = s[j + 1:k]
                            out.append(expr.strip())
                            break
                    k += 1
                i = k + 1
            else:
                # $name: consume Dart identifier chars ONLY ([A-Za-z_][A-Za-z0-9_]*);
                # CJK chars are NOT Dart identifiers, so "$prefix等待" tokenizes as
                # "$prefix" + literal "等待" (Dart allows $id right-segment rtl CJK
                # in the same string without braces).
                k = j
                if k < len(s) and not (s[k] == "_" or s[k].isalpha() and ord(s[k]) < 128):
                    k = j  # $ followed by non-identifier => literal $
                while k < len(s) and (s[k] == "_" or s[k].isalnum() and ord(s[k]) < 128):
                    k += 1
                if k > j:
                    out.append(s[j:k])
                    i = k
                else:
                    out.append("$")
                    i += 1
        else:
            i += 1
    return out


def entry_key(zh, en):
    return (zh, en)


def main():
    literals = {}
    interp = {}
    counts = {}
    expr_reports = []
    interp_shapes = {}

    for dp, _dirs, fns in os.walk(LIB):
        for fn in sorted(fns):
            if not fn.endswith(".dart"):
                continue
            path = os.path.join(dp, fn)
            rel = os.path.relpath(path, ROOT).replace("\\", "/")
            with open(path, encoding="utf-8") as fh:
                full = fh.read()
            for m in CALL.finditer(full):
                kind = m.group(1)
                line = full.count("\n", 0, m.start()) + 1
                depth = 0
                i = m.end()
                n = len(full)
                while i < n:
                    c = full[i]
                    if c == "(":
                        depth += 1
                    elif c == ")":
                        if depth == 0:
                            break
                        depth -= 1
                    elif c in "\"'":
                        i += 1
                        while i < n and full[i] != c:
                            if full[i] == "\\":
                                i += 1
                            i += 1
                    i += 1
                inner = full[m.end():i]
                args = split_top_level(inner)
                # Adjacent Dart string literals ("a" "b") are concatenated at
                # compile time. Flatten each arg: if it is a brace-free list of
                # string literals separated by newlines, join decoded values
                # with "\n" (source spans lines) else without separator.
                new_args = []
                for a in args:
                    a = a.strip()
                    segs = [s.strip() for s in a.split("\n") if s.strip()]
                    if len(segs) > 1 and all(is_string_literal(s) for s in segs):
                        joined = "".join(lit_val(s) for s in segs)
                        new_args.append('"' + joined.replace("\\", "\\\\").replace(
                            '"', '\\"') + '"')
                    else:
                        new_args.append(a)
                args = new_args
                # strip outer parens if split_top_level left them (it shouldn't)
                if args and args[0].startswith("("):
                    args[0] = args[0][1:]
                if args and args[-1].endswith(")"):
                    args[-1] = args[-1][:-1]

                def record_expr(reason, args_list):
                    expr_reports.append({
                        "kind": kind, "file": rel, "line": line,
                        "reason": reason, "args": args_list, "uses": 1,
                    })

                if kind == "t":
                    if len(args) != 2:
                        record_expr("arg_count", args)
                        continue
                    a0, a1 = args[0], args[1]
                    if not (is_string_literal(a0) and is_string_literal(a1)):
                        record_expr("non_literal_arg", [a0, a1])
                        continue
                    zh = lit_val(a0)
                    en = lit_val(a1)
                    if has_interp(zh) or has_interp(en):
                        key = entry_key(zh, en)
                        if key not in interp:
                            interp[key] = {"zh": zh, "en": en, "uses": 0, "files": []}
                        interp[key]["uses"] += 1
                        interp[key]["files"].append(rel)
                        for ph in placeholders(zh) + placeholders(en):
                            if ph not in interp_shapes:
                                interp_shapes[ph] = {"placeholder": ph,
                                                     "examples": [], "uses": 0}
                            if len(interp_shapes[ph]["examples"]) < 3:
                                interp_shapes[ph]["examples"].append(
                                    {"zh": zh, "en": en, "file": rel, "line": line})
                            interp_shapes[ph]["uses"] += 1
                    else:
                        key = entry_key(zh, en)
                        if key not in literals:
                            literals[key] = {"zh": zh, "en": en, "uses": 0, "files": []}
                        literals[key]["uses"] += 1
                        literals[key]["files"].append(rel)
                elif kind == "count":
                    if len(args) != 3:
                        record_expr("arg_count", args)
                        continue
                    n_expr, u0, u1 = args[0], args[1], args[2]
                    if not (is_string_literal(u0) and is_string_literal(u1)):
                        record_expr("non_literal_unit", args)
                        continue
                    zh_unit = lit_val(u0)
                    en_unit = lit_val(u1)
                    key = (n_expr, zh_unit, en_unit)
                    if key not in counts:
                        counts[key] = {"n_expr": n_expr, "zhUnit": zh_unit,
                                       "enUnit": en_unit, "uses": 0}
                    counts[key]["uses"] += 1
                elif kind == "hostGroup":
                    arg = args[0] if args else ""
                    record_expr("hostGroup", [arg]) if args else record_expr("no_args", [])

    literals_out = sorted(literals.values(), key=lambda x: -x["uses"])
    interp_out = sorted(interp.values(), key=lambda x: -x["uses"])
    counts_out = sorted(counts.values(), key=lambda x: -x["uses"])
    shapes_out = sorted(interp_shapes.values(), key=lambda x: -x["uses"])

    out = {
        "literals": literals_out,
        "interpolated": interp_out,
        "count_units": counts_out,
        "interp_shapes": shapes_out,
        "expr_reports": expr_reports,
    }
    with open(OUT, "w", encoding="utf-8") as fh:
        json.dump(out, fh, ensure_ascii=False, indent=1)

    print("literals:", len(literals_out),
          "| interpolated:", len(interp_out),
          "| count_units:", len(counts_out),
          "| interp_shapes:", len(shapes_out),
          "| expr_reports:", len(expr_reports))
    print("out:", OUT)


if __name__ == "__main__":
    sys.exit(main())
