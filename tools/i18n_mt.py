#!/usr/bin/env python3
"""Translate the UiText zh/en pairs into 12 target languages via the free
Google translate endpoint (through local proxy 127.0.0.1:7890), in BATCH mode.

One HTTP request per (language, chunk-of-strings). Chunks separated by the
unit separator char U+241F (␟). The endpoint preserves the separator...
usually: for some inputs it drops/merges separators or splits a line, which
silently shifts every following translation in the same request by one slot.
To keep that from corrupting the store, every batch is validated (part count
+ interpolation placeholders + leading emoji) and any suspicious batch is
recursively split down to single-string requests; single strings can't be
cross-contaminated. Missing leading emoji are re-attached from the source.

Output: tools/i18n_translations.json
  { "<zh>|<en>": {"ar": "...", "de": "...", ...}, ... }

Usage:
  python tools/i18n_mt.py                    # fill in missing translations
  python tools/i18n_mt.py --fix-missing      # same, explicit name
  python tools/i18n_mt.py --force-keys ut_xxx,ut_yyy --langs ko,ja
  python tools/i18n_mt.py --force-ranges 120-180,300-420  # sorted-key index ranges
  python tools/i18n_mt.py --probe all        # read-only drift audit (no write)
  python tools/i18n_mt.py --probe all --repair --report tools/i18n_drift_report.json
  python tools/i18n_mt.py --fix-symbols      # local: align emoji with source
"""

import argparse
import difflib
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

BASE = "https://translate.googleapis.com/translate_a/single?client=gtx&sl=zh-CN&tl=%s&dt=t&q=%s"
# clients5 accepts repeated `q=` params and returns a JSON array with one
# translation per input — no separator char to be lost, and reachable directly.
BASE5 = "https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=%s&tl=%s"
LANGS = ["ar", "de", "es", "fr", "hi", "it", "ja", "ko", "pt", "ru", "th", "vi"]
SEP = "␟"
CHUNK = 12  # strings per request; small enough to stay clear of the
# endpoint's URL-truncation / separator-loss quirks, still amortised.

# Dart identifier only: [A-Za-z_][A-Za-z0-9_]*. Python \w matches CJK which is
# NOT a valid Dart identifier — "$prefix等待..." must tokenize as "$prefix"
# + literal "等待..." (Dart allows $ident followed immediately by CJK).
INTERP_RE = re.compile(r"\$[A-Za-z_][A-Za-z0-9_]*|\$\{[^}]*\}")


def escape_interp(s):
    toks = []

    def repl(m):
        toks.append(m.group(0))
        return "PHX%dX" % (len(toks) - 1)

    return INTERP_RE.sub(repl, s), toks


def restore_interp(s, toks):
    for i, t in enumerate(toks):
        s = s.replace("PHX%dX" % i, t)
    return s


def interp_tokens(s):
    return sorted(INTERP_RE.findall(s))


def interp_names(s):
    """Placeholder names of a Dart template: `$name` -> name, `${expr}` ->
    last identifier in the expression (the same convention merge's
    convert_to_icu uses when it turns tokens into ICU placeholders).

    The zh and en sides of a pair may differ in the *literal* inside a
    ternary (`${highRisk ? '高危命令' : ...}` vs `'High-risk command'`) or
    `$prefix` vs `${prefix}` while still being the same template shape;
    comparing raw tokens flagged those as broken.
    """
    out = []
    for m in re.finditer(r"\$([A-Za-z_][A-Za-z0-9_]*)|\$\{([^}]*)\}", s):
        bare, braced = m.group(1), m.group(2)
        if bare is not None:
            out.append(bare)
        else:
            idents = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", braced)
            out.append(idents[-1] if idents else "")
    return sorted(out)


def _symbols(s):
    """Leading/standalone pictographs (emoji, ⚠ ✓ ▶ ...) we expect the MT to
    keep. CJK punctuation / full-width forms / currency are excluded."""
    out = []
    for ch in s:
        o = ord(ch)
        if 0x1F000 <= o <= 0x1FAFF or 0x2190 <= o <= 0x2BFF:
            if ch not in out:
                out.append(ch)
    return out


def normalize_symbols(src, val):
    """Keep only the pictographs present in the source; drop any the MT
    hallucinated and re-attach leading cues the MT dropped."""
    src_syms = _symbols(src)
    src_set = set(src_syms)
    v = val
    for sym in _symbols(v):
        if sym not in src_set:
            # remove the symbol together with an optional variation selector
            v = re.sub(re.escape(sym) + "\ufe0f?", "", v)
    v = re.sub(r" {2,}", " ", v).strip()
    for sym in src_syms:
        if sym not in v:
            v = (sym + " " + v).lstrip()
    return v


def has_placeholders(raw_piece, toks):
    """`raw_piece` is the still-escaped MT output; every interpolation token
    of the source must survive as its PHX marker."""
    return all(("PHX%dX" % i) in raw_piece for i in range(len(toks)))


def plausible(source, raw_piece):
    """Cheap per-piece sanity check for batch output.

    The endpoint sometimes merges two adjacent short inputs into one segment
    and emits punctuation (e.g. `.`) as a second piece — the total piece count
    still matches, so count-only validation misses the cross-contamination.
    A piece that lost all word characters, or grew absurdly long relative to
    its source, is treated as suspect and the batch is split.
    """
    core = raw_piece.strip()
    if not core:
        return False
    src = source.strip()
    if any(ch.isalnum() for ch in src) and not any(ch.isalnum() for ch in core):
        return False
    if len(src) > 0 and len(core) > len(src) * 8 + 12:
        return False
    return True


def http_get(url, retries=5, use_proxy=False):
    last = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
            if use_proxy:
                proxy = urllib.request.ProxyHandler({
                    "http": "http://127.0.0.1:7890",
                    "https": "http://127.0.0.1:7890",
                })
            else:
                # Explicitly bypass any system/env proxy: direct egress works
                # and the local proxy is the one getting 429'd.
                proxy = urllib.request.ProxyHandler({})
            with urllib.request.build_opener(proxy).open(req, timeout=30) as r:
                return r.read().decode("utf-8")
        except Exception as e:  # noqa
            last = e
            code = getattr(e, "code", None)
            wait = (3.0 * (attempt + 1)) if code == 429 else 1.2
            time.sleep(min(wait, 15.0))
    raise RuntimeError("translate fetch failed: %s" % last)


def _raw_request(payload, lang):
    url = BASE % (lang, urllib.parse.quote(payload, safe=""))
    body = http_get(url)
    parts = []
    try:
        data = json.loads(body)
        for seg in data[0]:
            if seg and seg[0]:
                parts.append(seg[0])
    except Exception as e:
        raise RuntimeError("parse failed(%s): %s\nbody=%s" % (lang, e, body[:300]))
    return "".join(parts)


def _raw_items(payloads, lang, sl="en"):
    """Translate a list of strings via repeated q= params (one per item)."""
    sl_code = "en" if sl == "en" else "zh-CN"
    url = (BASE5 % (sl_code, lang)) + "".join(
        "&q=" + urllib.parse.quote(p, safe="") for p in payloads)
    body = http_get(url)
    try:
        data = json.loads(body)
    except Exception as e:
        raise ValueError("parse failed(%s): %s body=%s" % (lang, e, body[:200]))
    if (isinstance(data, list) and len(data) == len(payloads)
            and all(isinstance(x, str) for x in data)):
        return data
    if len(payloads) == 1 and isinstance(data, list) and len(data) == 1 \
            and isinstance(data[0], list) and data[0] \
            and isinstance(data[0][0], str):
        return [data[0][0]]
    raise ValueError("unexpected response shape(%s): %s" % (lang, body[:200]))


def translate_batch(texts, lang, sl="en"):
    """Translate a list of source strings (en by default); same length out.

    English is the authoritative source text for the app (short UI labels such
    as "OK"/"Command" lose their meaning when MT runs from standalone Chinese
    words, e.g. 确定 -> "Sicher"/"주문하다"). Each input is a separate `q=`
    parameter on one request and clients5 returns an aligned JSON array; no
    separator char can be dropped. If the response is mis-shaped, a piece lost
    its interpolation placeholder / emoji / looks implausible, or the URL would
    get too long, the batch is split in half and retried recursively.
    """
    if not texts:
        return []
    esc = []
    for t in texts:
        s, toks = escape_interp(t)
        esc.append((s, toks))

    def do(items):
        if len(items) == 1:
            i = items[0]
            raw = _raw_items([esc[i][0]], lang, sl)[0]
            if not has_placeholders(raw, esc[i][1]):
                # MT destroyed an interpolation marker: keep source text
                # rather than shipping a broken template.
                return {i: texts[i]}
            return {i: restore_interp(raw, esc[i][1]).strip()}
        payloads = [esc[i][0] for i in items]
        sl_code = "en" if sl == "en" else "zh-CN"
        url_len = len(BASE5 % (sl_code, lang)) + sum(
            len(urllib.parse.quote(p, safe="")) + 3 for p in payloads)
        outs = None
        if url_len <= 4500:
            try:
                outs = _raw_items(payloads, lang, sl)
            except ValueError:
                outs = None
        ok = outs is not None and len(outs) == len(items)
        if ok:
            for i, piece in zip(items, outs):
                if (not has_placeholders(piece, esc[i][1])
                        or not plausible(esc[i][0], piece)):
                    ok = False
                    break
        if not ok:
            mid = len(items) // 2
            left = do(items[:mid])
            right = do(items[mid:])
            left.update(right)
            return left
        res = {}
        for i, piece in zip(items, outs):
            res[i] = restore_interp(piece, esc[i][1]).strip()
        return res

    got = do(list(range(len(texts))))
    out = []
    for i, t in enumerate(texts):
        out.append(normalize_symbols(t, got[i]))
    return out


def load_pairs():
    d = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                    "i18n_arb_worklist.json"), encoding="utf-8"))
    pairs = {}
    for bucket in ("literals", "interpolated"):
        for x in d[bucket]:
            z, e = x["zh"], x["en"]
            pairs[(z, e)] = {"zh": z, "en": e}
    for c in d["count_units"]:
        z, e = c["zhUnit"], c["enUnit"]
        pairs[(z, e)] = {"zh": z, "en": e}
    return pairs


def out_path():
    return os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "i18n_translations.json")


def save_translations(done):
    # newline="\n" keeps the store LF on Windows (no spurious CRLF churn).
    with open(out_path(), "w", encoding="utf-8", newline="\n") as fh:
        json.dump(done, fh, ensure_ascii=False, indent=1)
        fh.write("\n")


def translate_many(done, items, langs, source="en"):
    """Fill missing (key, lang) cells. Returns number of failed cells."""
    failed = 0
    for lang in langs:
        pending = []
        for (z, e) in items:
            key = "%s|%s" % (z, e)
            if key in done and done[key].get(lang):
                continue
            pending.append((z, e))
        if not pending:
            continue
        print("lang %s: %d pending" % (lang, len(pending)), flush=True)
        for start in range(0, len(pending), CHUNK):
            chunk = pending[start:start + CHUNK]
            srcs = [(e or z) if source == "en" else z for (z, e) in chunk]
            try:
                tr = translate_batch(srcs, lang, source)
            except Exception as ex:
                failed += len(chunk)
                print("  !! chunk %d failed (%s); will retry later" % (start, ex))
                continue
            for (z, e), t in zip(chunk, tr):
                key = "%s|%s" % (z, e)
                rec = done.setdefault(key, {})
                rec[lang] = t
            save_translations(done)
            print("  lang %s chunk %d/%d done" % (
                lang, start // CHUNK + 1, (len(pending) + CHUNK - 1) // CHUNK),
                flush=True)
            time.sleep(0.1)
    return failed


def _key_zh(key):
    return key.split("|", 1)[0] if "|" in key else ""


def _key_en(key):
    return key.split("|", 1)[1] if "|" in key else ""


def _key_src(key, source="en"):
    if source == "en":
        return _key_en(key) or _key_zh(key)
    return _key_zh(key)


def _chunks(items, size):
    for i in range(0, len(items), size):
        yield items[i:i + size]


def force_cells(done, keys, langs, workers=4, source="en"):
    """Re-translate (key, lang) cells; returns (updated, failed) counts.

    Old values are only replaced after a validated response; on failure they
    stay intact and the caller gets a non-zero failure count (never a wiped
    cell from popping before the request).
    """
    requested = sorted(set(keys))
    invalid = [k for k in requested if k not in done]
    keys = [k for k in requested if k in done]
    if not keys:
        print("no target keys found")
        return 0, max(1, len(invalid))
    updated = 0
    failed = 0

    def run_batch(batch, lang):
        srcs = [_key_src(k, source) for k in batch]
        return batch, translate_batch(srcs, lang, source)

    for lang in langs:
        print("force lang %s: %d cells" % (lang, len(keys)), flush=True)
        with ThreadPoolExecutor(max_workers=max(1, workers)) as ex:
            fut_map = {ex.submit(run_batch, b, lang): b
                       for b in _chunks(keys, CHUNK)}
            for fut in as_completed(fut_map):
                batch = fut_map[fut]
                try:
                    _b, values = fut.result()
                except Exception as exc:  # noqa
                    failed += len(batch)
                    print("  !! force chunk failed (%d cells): %s" % (len(batch), exc),
                          flush=True)
                    continue
                for k, v in zip(batch, values):
                    if not isinstance(v, str) or not v:
                        failed += 1
                        continue
                    done[k][lang] = v
                    updated += 1
        save_translations(done)
        time.sleep(0.1)
    return updated, failed + len(invalid)


def force_ranges(done, ranges, langs, workers=4, source="en"):
    """Re-translate half-open ranges over keys sorted lexicographically.
    Kept for compatibility; prefer --force-keys (order independent)."""
    keys = sorted(done.keys())
    targets = []
    bad = 0
    for lo, hi in ranges:
        if lo < 0 or hi > len(keys) or lo >= hi:
            print("range %d-%d out of bounds (0..%d)" % (lo, hi, len(keys)))
            bad += 1
            continue
        targets.extend(k for k in keys[lo:hi] if "|" in k)
    updated, failed = force_cells(done, targets, langs, workers, source)
    print("force-ranges updated=%d failed=%d" % (updated, failed + bad), flush=True)
    return failed + bad


def parse_ranges(spec):
    out = []
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" not in part:
            raise ValueError("bad range %r (expected lo-hi)" % part)
        lo, hi = part.split("-", 1)
        out.append((int(lo), int(hi)))
    return out


def parse_langs(spec):
    if not spec:
        return list(LANGS)
    names = [x.strip() for x in spec.split(",") if x.strip()]
    if not names or "all" in names:
        return list(LANGS)
    unknown = [x for x in names if x not in LANGS]
    if unknown:
        raise SystemExit("unknown lang(s): %s (valid: %s)" % (
            ",".join(unknown), ",".join(LANGS)))
    return names


def read_keys_file(path):
    with open(path, encoding="utf-8") as fh:
        raw = fh.read()
    text = raw.strip()
    if not text:
        return []
    if text[0] in "[{":
        data = json.loads(text)
        if isinstance(data, dict):
            data = data.get("keys", [])
        return [str(x).strip() for x in data if str(x).strip()]
    return [line.strip() for line in raw.splitlines()
            if line.strip() and not line.lstrip().startswith("#")]


def resolve_force_keys(spec):
    """--force-keys accepts comma-separated keys or @file (one per line / JSON list)."""
    if not spec:
        return []
    if spec.startswith("@"):
        return read_keys_file(spec[1:])
    return [x.strip() for x in spec.split(",") if x.strip()]


def _norm(s):
    return re.sub(r"\s+", " ", s).strip().casefold()


def audit(done, langs, workers=4, threshold=0.55, repair=False, report_path="",
          source="en"):
    """Per-language audit of every stored cell against a fresh, validated MT.

    Flags: empty value, interpolation placeholder mismatch, symbol mismatch
    that normalize_symbols could not prevent, and semantic drift (normalised
    similarity below threshold) — the signature of the old batched-request
    misalignment where stored values belong to a neighbour key.

    With repair=True flagged cells are replaced by the freshly validated
    translation and saved; errors leave the old value intact and are counted.
    Returns (report, failed_requests).
    """
    keys = [k for k in done.keys() if "|" in k]
    report = {"threshold": threshold, "langs": {}, "cells": [], "errors": []}
    total_errors = 0

    def run_chunk(chunk, lang):
        srcs = [_key_src(k, source) for k in chunk]
        return chunk, translate_batch(srcs, lang, source)

    for lang in langs:
        flagged = 0
        repaired = 0
        errors = 0
        print("audit lang %s: %d cells" % (lang, len(keys)), flush=True)
        batches = list(_chunks(keys, CHUNK))
        with ThreadPoolExecutor(max_workers=max(1, workers)) as ex:
            fut_map = {ex.submit(run_chunk, b, lang): b for b in batches}
            for fut in as_completed(fut_map):
                batch = fut_map[fut]
                try:
                    chunk, fresh = fut.result()
                except Exception as exc:  # noqa
                    errors += len(batch)
                    report["errors"].append(
                        {"lang": lang, "keys": batch, "error": str(exc)[:300]})
                    print("  !! audit chunk failed (%d cells): %s" % (
                        len(batch), exc), flush=True)
                    continue
                for k, f in zip(chunk, fresh):
                    z = _key_zh(k)
                    src = _key_src(k, source)
                    stored = done[k].get(lang)
                    stored_s = stored if isinstance(stored, str) else ""
                    reason = None
                    if not stored_s:
                        reason = "empty"
                    elif (interp_names(stored_s) != interp_names(src)
                          and interp_names(stored_s) != interp_names(z)):
                        reason = "placeholder"
                    elif _norm(stored_s) == _norm(f):
                        continue
                    elif set(_symbols(stored_s)) != set(_symbols(src)):
                        reason = "symbol"
                    elif not f or interp_names(f) != interp_names(src):
                        reason = "fresh_invalid"
                    else:
                        ratio = difflib.SequenceMatcher(
                            None, _norm(stored_s), _norm(f)).ratio()
                        if ratio < threshold:
                            reason = "drift:%.2f" % ratio
                        else:
                            continue
                    flagged += 1
                    cell = {
                        "lang": lang,
                        "key": k,
                        "zh": z,
                        "stored": stored_s[:200],
                        "fresh": f[:200],
                        "reason": reason,
                    }
                    if repair and reason != "fresh_invalid":
                        fixed = normalize_symbols(src, f)
                        if fixed:
                            done[k][lang] = fixed
                            repaired += 1
                            cell["repaired"] = True
                    report["cells"].append(cell)
        if repair and repaired:
            save_translations(done)
        report["langs"][lang] = {
            "total": len(keys),
            "flagged": flagged,
            "repaired": repaired,
            "errors": errors,
        }
        print("audit lang %s: flagged=%d repaired=%d errors=%d" % (
            lang, flagged, repaired, errors), flush=True)
        total_errors += errors
        time.sleep(0.1)

    if report_path:
        with open(report_path, "w", encoding="utf-8", newline="\n") as fh:
            json.dump(report, fh, ensure_ascii=False, indent=1)
            fh.write("\n")
        print("report ->", report_path, flush=True)
    return report, total_errors


def probe(done, langs, workers=4, threshold=0.55, repair=False, report_path="",
          source="en"):
    """Backward-compatible wrapper around audit()."""
    report, errors = audit(done, langs, workers=workers, threshold=threshold,
                           repair=repair, report_path=report_path, source=source)
    for lang in langs:
        s = report["langs"][lang]
        print("%s: flagged=%d repaired=%d errors=%d" % (
            lang, s["flagged"], s["repaired"], s["errors"]))
    return errors


def fix_symbols(done, source="en"):
    """Local, network-free repair: align emoji/symbol sets of stored
    translations with their zh source (drops MT-hallucinated emoji, restores
    dropped leading cues). Returns number of changed cells."""
    changed = 0
    for k in list(done.keys()):
        if "|" not in k:
            continue
        z = _key_src(k, source)
        rec = done[k]
        for lang in LANGS:
            v = rec.get(lang)
            if not isinstance(v, str) or not v:
                continue
            fixed = normalize_symbols(z, v)
            if fixed != v:
                rec[lang] = fixed
                changed += 1
    if changed:
        save_translations(done)
    return changed


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fix-missing", action="store_true",
                    help="translate pairs/languages not yet present (default)")
    ap.add_argument("--force-keys", default="",
                    help="comma-separated exact pair keys, or @file (one per line / JSON list)")
    ap.add_argument("--force-ranges", default="",
                    help="half-open index ranges over sorted keys, e.g. 120-180,300-420")
    ap.add_argument("--langs", default="",
                    help="comma separated langs for --force-*/--probe (default all)")
    ap.add_argument("--probe", nargs="?", const="all", default=None,
                    metavar="LANGS",
                    help="read-only drift audit; LANGS is comma list or 'all' (default all)")
    ap.add_argument("--repair", action="store_true",
                    help="with --probe: replace flagged cells with fresh translations")
    ap.add_argument("--report", default="",
                    help="with --probe/--audit: write JSON drift report to this path")
    ap.add_argument("--repair-report", default="",
                    help="comma-separated drift report JSON(s): re-translate only the flagged (lang, key) cells")
    ap.add_argument("--threshold", type=float, default=0.55,
                    help="similarity ratio under which a cell is flagged (default 0.55)")
    ap.add_argument("--source", choices=["en", "zh"], default="en",
                    help="MT source text: en (default, authoritative) or zh")
    ap.add_argument("--workers", type=int, default=4,
                    help="parallel HTTP chunks for --force-*/--probe (default 4)")
    ap.add_argument("--fix-symbols", action="store_true",
                    help="local repair: strip extra / restore missing emoji in stored values")
    args = ap.parse_args()

    pairs = load_pairs()
    done = {}
    if os.path.exists(out_path()):
        done = json.load(open(out_path(), encoding="utf-8"))
    entries = list(pairs.keys())
    print("total pairs:", len(entries))

    if args.probe is not None:
        langs = parse_langs(args.probe)
        errors = probe(done, langs, workers=args.workers,
                       threshold=args.threshold, repair=args.repair,
                       report_path=args.report, source=args.source)
        return 1 if errors else 0

    if args.fix_symbols:
        print("symbol fixes:", fix_symbols(done, args.source))
        if not args.force_keys and not args.force_ranges:
            return 0

    failed = 0
    if args.repair_report:
        by_lang = {}
        for rp in [x.strip() for x in args.repair_report.split(",") if x.strip()]:
            with open(rp, encoding="utf-8") as fh:
                rep = json.load(fh)
            for cell in rep.get("cells", []):
                lang = cell.get("lang")
                key = cell.get("key")
                if lang in LANGS and key:
                    by_lang.setdefault(lang, set()).add(key)
        for lang in [l for l in LANGS if l in by_lang]:
            keys = sorted(by_lang[lang])
            updated, f_failed = force_cells(done, keys, [lang],
                                            workers=args.workers, source=args.source)
            print("repair-report %s: targets=%d updated=%d failed=%d" % (
                lang, len(keys), updated, f_failed), flush=True)
            failed += f_failed

    if args.force_keys or args.force_ranges:
        langs = parse_langs(args.langs)
        targets = resolve_force_keys(args.force_keys)
        if args.force_ranges:
            try:
                ranges = parse_ranges(args.force_ranges)
            except ValueError as exc:
                print("ERROR:", exc)
                return 2
            keys_sorted = sorted(done.keys())
            for lo, hi in ranges:
                if lo < 0 or hi > len(keys_sorted) or lo >= hi:
                    print("range %d-%d out of bounds (0..%d)" % (
                        lo, hi, len(keys_sorted)))
                    failed += 1
                    continue
                targets.extend(k for k in keys_sorted[lo:hi] if "|" in k)
        updated, f_failed = force_cells(done, targets, langs,
                                        workers=args.workers, source=args.source)
        print("force updated=%d failed=%d" % (updated, f_failed), flush=True)
        failed += f_failed

    failed += translate_many(done, entries, LANGS, source=args.source)

    print("final entries:", len(done), "/", len(entries), "->", out_path())
    if len(done) < len(entries):
        print("WARN: incomplete")
        failed += 1
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
