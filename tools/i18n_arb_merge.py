#!/usr/bin/env python3
"""Merge UiText translations into the 14 ARB files + emit ui_text_index.dart.

Key scheme: ut_<sha1(zh + "\\x1f" + en) 前 10 hex> — stable, re-generatable.

For every unique (zh,en) pair from the worklist:
  - key = "ut_" + sha1
  - app_zh.arb[key]  = zh  (template/source)
  - app_en.arb[key]  = en  (authoritative English)
  - app_<lang>.arb[key] = MT translation; falls back to en if missing.
Additionally backfills the existing broken key changeRecordRestoreLocalFile
into all 12 non-zh/en ARBs (translated via MT zh->lang, fallback en).

Emit lib/core/ui_text_index.dart:
  const Map<String, Map<String, String>> kUiTextIndex = {
    "zh\x1fen": {"zh": ..., "en": ..., "de": ..., ...},
    ...
  };
  const Map<String, String> kUiTextPairToKey = { "zh\x1fen": "ut_xxx", ... };
"""

import hashlib
import json
import os
import re
import subprocess
import sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
ARB_DIR = os.path.join(ROOT, "ai_terminal", "lib", "l10n")
WORKLIST = os.path.join(ROOT, "tools", "i18n_arb_worklist.json")
TRANSLATIONS = os.path.join(ROOT, "tools", "i18n_translations.json")
PLAN_PATH = os.path.join(ROOT, "tools", "i18n_rewrite_plan.json")
INDEX_DART = os.path.join(ROOT, "ai_terminal", "lib", "core", "ui_text_index.dart")
# Snapshot of already-translated keys still referenced from source but not
# recoverable from the worklist/plan (e.g. count units and manual i18n fixes).
# Regenerated on demand from the previous ARB commit; merge only uses it for
# referenced keys that the normal pipeline did not produce.
LEGACY_KEYS = os.path.join(ROOT, "tools", "i18n_legacy_ut_keys.json")

LANGS = ["zh", "en", "ar", "de", "es", "fr", "hi", "it", "ja", "ko", "pt", "ru", "th", "vi"]
MT_LANGS = ["ar", "de", "es", "fr", "hi", "it", "ja", "ko", "pt", "ru", "th", "vi"]
# Extra keys that exist in zh but were missing from the 12 ARBs — backfill.
BROKEN_KEYS = ["changeRecordRestoreLocalFile"]


def key_of(zh, en):
    return "ut_" + hashlib.sha1((zh + "\x1f" + en).encode("utf-8")).hexdigest()[:10]


def load_arb(lang):
    return json.load(open(os.path.join(ARB_DIR, "app_%s.arb" % lang), encoding="utf-8"))


def save_arb(lang, data, prev_order=None):
    """Write the ARB keeping the previous key order for existing keys and only
    appending new keys (sorted) at the end — a full rebuild used to reshuffle
    every key and produce ~4k-line diffs per locale on each run."""
    ordered = {}
    if prev_order:
        for k in prev_order:
            if k in data:
                ordered[k] = data[k]
    for k in sorted(data):
        if k not in ordered:
            ordered[k] = data[k]
    p = os.path.join(ARB_DIR, "app_%s.arb" % lang)
    # newline="\n" keeps ARBs LF on Windows (default "w" emits CRLF, which
    # made every locale a whole-file rewrite).
    with open(p, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(ordered, fh, ensure_ascii=False, indent=2)
        fh.write("\n")


def baseline_order(lang):
    """Key order of the committed ARB (HEAD), falling back to the local file.

    Previous runs had already reshuffled the working-tree ARBs, so preserving
    only the local order kept the whole-file diff alive. Anchoring on HEAD
    keeps existing keys in their committed order and appends genuinely new keys
    at the end (sorted) — the diff shows only added keys / changed values.
    """
    rel = "ai_terminal/lib/l10n/app_%s.arb" % lang
    try:
        res = subprocess.run(["git", "-C", ROOT, "show", "HEAD:%s" % rel],
                             capture_output=True, timeout=15)
        if res.returncode == 0:
            data = json.loads(res.stdout.decode("utf-8-sig"))
            if isinstance(data, dict):
                return list(data.keys())
    except Exception:
        pass
    try:
        return list(load_arb(lang).keys())
    except Exception:
        return []


_PLACEHOLDER_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*)\}")


def placeholder_sig(s):
    return sorted(set(_PLACEHOLDER_RE.findall(s)))


def symbol_sig(s):
    """Pictographs/symbols that must survive translation (emoji, ⚠ ✓ ▶ ...)."""
    out = set()
    for ch in s:
        o = ord(ch)
        if 0x1F000 <= o <= 0x1FAFF or 0x2190 <= o <= 0x2BFF:
            out.add(ch)
    return out


def validate_index(arbs, index, warn):
    """Gate before writing ARBs.

    - Placeholder mismatch would make gen_l10n's generated getter call with a
      different argument set than the template declares / crash at runtime:
      fatal, refuse to write.
    - Dropped/added emoji is a visual regression only: fall back to English
      for that locale and report it (never silently ship a garbled cue).
    """
    fatal = []
    for key in sorted(index):
        rec = index[key]
        zh = rec["zh"]
        pz = placeholder_sig(zh)
        sz = symbol_sig(zh)
        for lang in MT_LANGS:
            val = arbs[lang].get(key, "")
            if placeholder_sig(val) != pz:
                # Never write a template whose placeholder set differs from
                # zh (generated getter would not match the call site): fall
                # back to English and report so the pipeline exits non-zero.
                fallback = arbs["en"].get(key, "")
                fatal.append((key, lang, "placeholder", zh, val, fallback))
                arbs[lang][key] = fallback
                rec[lang] = fallback
                continue
            if symbol_sig(val) != sz:
                fallback = arbs["en"].get(key, "")
                warn.append((key, lang, "symbol", zh, val, fallback))
                arbs[lang][key] = fallback
                rec[lang] = fallback
    return fatal


def decode_dart_escapes(s):
    """Decode Dart escape sequences inside a string literal body. Mirrors
    extract.py / rewrite_calls.py: \\ \\' \\" \\n \\r \\t \\b \\f \\v \\0,
    octal \\NNN, \\xHH, \\uHHHH / \\u{...}, \\$; unknown escapes keep the
    backslash (Dart treats the escaped char literally)."""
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
            out.append(nxt)
    return "".join(out)


def dart_quote(s):
    # Single-quoted Dart string: escape quotes, $, backslash, and all
    # control characters (notably newlines) as \n-style escapes. Also escapes
    # the rune syntax { } is safe (unlike ICU), so no brace escaping needed.
    out = []
    for ch in s:
        if ch == "\\":
            out.append("\\\\")
        elif ch == "'":
            out.append("\\'")
        elif ch == "$":
            out.append("\\$")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif ord(ch) < 0x20:
            out.append("\\x%02x" % ord(ch))
        else:
            out.append(ch)
    return "'" + "".join(out) + "'"


def _pick_placeholder_name(ordered_names, ident, idx):
    # prefer exact identifier; else fall back to position
    if ident in ordered_names:
        return ident
    if idx < len(ordered_names):
        return ordered_names[idx]
    return "value"


def convert_to_icu(template, ordered_names):
    """Replace Dart `$name` / `${expr}` tokens with ICU `{name}` placeholders.

    Token ordering in the template determines the mapping only where the token
    has no obvious identifier; otherwise we use the identifier itself against
    the ordered names (a translation may reorder placeholders, e.g. Japanese).
    """
    out = []
    pos = 0
    idx = 0
    for m in re.finditer(r"\$([A-Za-z_][A-Za-z0-9_]*)|\$\{([^}]*)\}", template):
        out.append(template[pos:m.start()])
        bare = m.group(1)
        braced = m.group(2)
        if bare is not None:
            name = _pick_placeholder_name(ordered_names, bare, idx)
        else:
            expr_idents = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", braced)
            name = _pick_placeholder_name(
                ordered_names, expr_idents[-1] if expr_idents else "", idx)
        out.append("{%s}" % name)
        pos = m.end()
        idx += 1
    out.append(template[pos:])
    return "".join(out)


def referenced_keys():
    """Keys still referenced from Dart source.

    Interpolated call sites rewritten to `L10n.str.ut_xxx(...)` no longer look
    like `UiText.t(...)`, so they are absent from the worklist; a pure rebuild
    would delete keys that generated code still calls.
    """
    out = set()
    lib = os.path.join(ROOT, "ai_terminal", "lib")
    for dp, _dirs, fns in os.walk(lib):
        for fn in fns:
            if not fn.endswith(".dart"):
                continue
            with open(os.path.join(dp, fn), encoding="utf-8") as fh:
                out.update(re.findall(r"\but_[0-9a-f]{10}\b", fh.read()))
    return out


def main():
    wl = json.load(open(WORKLIST, encoding="utf-8"))
    translations = {}
    if os.path.exists(TRANSLATIONS):
        translations = json.load(open(TRANSLATIONS, encoding="utf-8"))

    plan = {}
    if os.path.exists(PLAN_PATH):
        for e in json.load(open(PLAN_PATH, encoding="utf-8")):
            plan[(e["zh"], e["en"])] = e

    pairs = []
    for x in wl["literals"] + wl["interpolated"]:
        pairs.append((x["zh"], x["en"]))
    for x in wl["count_units"]:
        pairs.append((x["zhUnit"], x["enUnit"]))
    seen = set()
    unique = [p for p in pairs if not (p in seen or seen.add(p))]
    print("unique pairs:", len(unique))

    prev_orders = {lang: baseline_order(lang) for lang in LANGS}
    arbs = {lang: load_arb(lang) for lang in LANGS}

    # Idempotent rebuild: drop previously-generated ut_* keys, but keep the
    # ones still referenced from source (rewritten interpolated call sites).
    referenced = referenced_keys()
    retained = {}
    for lang in LANGS:
        arb = arbs[lang]
        kept = {}
        for k in [k for k in arb if k.startswith("ut_") or k.startswith("@ut_")]:
            base = k[1:] if k.startswith("@") else k
            if base in referenced:
                kept[k] = arb[k]
            del arb[k]
        retained[lang] = kept

    index = {}
    pair_to_key = {}
    for zh, en in unique:
        key = key_of(zh, en)
        # Pairs whose text contains ICU-significant {{ }} braces (e.g. runbook
        # templates like "{{host}}") can't live in ARB without breaking
        # gen_l10n. Keep them out of the ARB + index; UiText falls back to the
        # zh/en pair for them (runtime behavior unchanged).
        if "{{" in zh or "{{" in en or "}}" in zh or "}}" in en:
            continue
        # `$var` / `${expr}` is Dart interpolation, not ICU: writing it into ARB
        # makes gen_l10n fail. Interpolated pairs are either rewritten to
        # `L10n.str.ut_xxx(...)` (retained above) or left as `UiText.t(...)`,
        # which falls back to the runtime zh/en pair.
        if "$" in zh or "$" in en:
            continue
        pair_to_key["%s\x1f%s" % (zh, en)] = key
        arbs["zh"][key] = zh
        arbs["en"][key] = en
        rec = {"zh": zh, "en": en}
        tpair = translations.get("%s|%s" % (zh, en), {})
        for lang in MT_LANGS:
            val = tpair.get(lang) or en
            arbs[lang][key] = val
            rec[lang] = val
        index[key] = rec

    # Re-emit ICU entries for rewritten interpolated pairs straight from the
    # plan: their call sites are now `L10n.str.ut_xxx(...)` and therefore no
    # longer appear in the worklist. gen_l10n accepts Object placeholders,
    # which admit int/String alike; the getter body interpolates via '${...}'.
    for entry in plan.values():
        zh, en = entry["zh"], entry["en"]
        key = entry.get("key") or key_of(zh, en)
        params = entry.get("params") or []
        if not params or key in arbs["en"]:
            continue
        names = [pm["name"] for pm in params]
        zh_tmpl = convert_to_icu(zh, names)
        en_tmpl = convert_to_icu(en, names)
        pair_to_key["%s\x1f%s" % (zh, en)] = key
        arbs["zh"][key] = zh_tmpl
        arbs["en"][key] = en_tmpl
        rec = {"zh": zh_tmpl, "en": en_tmpl}
        tpair = translations.get("%s|%s" % (zh, en), {})
        for lang in MT_LANGS:
            # MT output may keep $name / ${expr}; normalize to ICU names.
            val = tpair.get(lang) or en_tmpl
            if "$" in val:
                val = convert_to_icu(val, names)
            arbs[lang][key] = val
            rec[lang] = val
        index[key] = rec
        meta = {"placeholders": {
            pm["name"]: {"type": "Object"} for pm in params}}
        for lang in LANGS:
            arbs[lang]["@%s" % key] = meta

    # Restore referenced-but-not-regenerated keys verbatim (these are the
    # interpolated pairs rewritten to L10n.str.ut_xxx(...) earlier).
    for lang in LANGS:
        for k, v in retained[lang].items():
            arbs[lang].setdefault(k, v)

    # Final fallback for referenced keys that neither the worklist nor the plan
    # can reconstruct (legacy manual fixes / rewritten count units).
    legacy = {}
    if os.path.exists(LEGACY_KEYS):
        with open(LEGACY_KEYS, encoding="utf-8") as fh:
            legacy = json.load(fh)
    for key in sorted(referenced):
        if key in arbs["en"] or key not in legacy:
            continue
        rec = legacy[key]
        for lang in LANGS:
            val = rec.get("values", {}).get(lang)
            if val is not None:
                arbs[lang][key] = val
        if rec.get("meta"):
            for lang in LANGS:
                arbs[lang]["@%s" % key] = rec["meta"]

    # Backfill broken keys into non-zh/en ARBs
    broken_zh = {k: load_arb("zh").get(k) for k in BROKEN_KEYS}
    for lang in MT_LANGS:
        arb = arbs[lang]
        for k in BROKEN_KEYS:
            if k not in arb:
                tpair = translations.get("%s|%s" % (broken_zh[k], load_arb("en").get(k)), {})
                arb[k] = tpair.get(lang) or load_arb("en").get(k)

    # Hard gate: never write an ARB whose ICU placeholders disagree with the
    # zh template (generated getter signature would not match the call site).
    warn = []
    fatal = validate_index(arbs, index, warn)
    for key, lang, kind, zh, val, fallback in warn[:40]:
        print("WARN [%s] %s/%s: zh=%r -> %r (fallback en)" % (kind, key, lang, zh[:40], val[:60]))
    if len(warn) > 40:
        print("WARN ... %d more symbol fallbacks" % (len(warn) - 40))
    if fatal:
        for key, lang, kind, zh, val, fb in fatal[:40]:
            print("ERROR [%s] %s/%s: zh=%r val=%r -> fallback en=%r" % (kind, key, lang, zh[:60], val[:60], fb[:40]))
        print("WARN: %d placeholder mismatches fell back to English; fix i18n_translations.json via tools/i18n_mt.py then re-run" % len(fatal))

    for lang in LANGS:
        save_arb(lang, arbs[lang], prev_orders.get(lang))
        print("wrote app_%s.arb (%d keys)" % (lang, len(arbs[lang])))
    if fatal:
        return 1

    # Emit Dart index
    lines = [
        "// GENERATED by tools/i18n_arb_merge.py — do not edit by hand.",
        "// Keyed by ARB key ut_*; values are per-locale translations.",
        "// Locale codes: zh en ar de es fr hi it ja ko pt ru th vi.",
        "/// Runtime lookup table for [UiText]: maps an ARB key to its",
        "/// translations in every supported locale.",
        "const Map<String, Map<String, String>> kUiTextIndex = const {",
    ]
    for key in sorted(index):
        rec = index[key]
        vals = ", ".join('"%s": %s' % (lang, dart_quote(rec[lang])) for lang in LANGS)
        lines.append('  "%s": {%s},' % (key, vals))
    lines.append("};")
    lines.append("")
    lines.append("/// Maps the runtime pair key \\\"zh\\x1fen\\\" (see [UiText]) to an ARB key.")
    lines.append("const Map<String, String> kUiTextPairToKey = const {")
    for pair, key in sorted(pair_to_key.items()):
        # Full escaping identical to dart_quote (quotes, $, backslash, all
        # control chars — notably the \x1f separator and real newlines from
        # flattened adjacent strings). Strip the outer quotes from dart_quote.
        lines.append("  '%s': '%s'," % (dart_quote(pair)[1:-1], key))
    lines.append("};")
    lines.append("")
    with open(INDEX_DART, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(lines))
        fh.write("\n")
    print("wrote", INDEX_DART, "-", len(index), "entries")


if __name__ == "__main__":
    sys.exit(main())
