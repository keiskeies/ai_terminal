#!/usr/bin/env python3
"""Triage agent_core span pins against main's Dart tree.

For each pinned [from, to, sha12] window, search every Dart file under
ai_terminal/lib and ai_terminal/test for a window of the same line count whose
sha12 matches. A hit proves the span MOVED UNCHANGED, so the pin can be
re-derived mechanically. No hit means the Dart side CHANGED, so the TS port
needs real re-derivation -- those are reported separately and are never
"fixed" by re-pinning the hash.
"""
import hashlib
import pathlib
import re
import sys

ROOT = pathlib.Path(".")
DIRS = ("ai_terminal/lib", "ai_terminal/test")


def sha12(t: str) -> str:
    return hashlib.sha1(t.encode("utf-8")).hexdigest()[:12]


def corpus() -> dict[str, list[str]]:
    out: dict[str, list[str]] = {}
    for d in DIRS:
        for p in (ROOT / d).rglob("*.dart"):
            out[p.as_posix()] = (
                p.read_text(encoding="utf-8", errors="replace")
                .replace("\r\n", "\n")
                .split("\n")
            )
    return out


def find_window(corp: dict[str, list[str]], want: str, size: int, prefer: str = ""):
    hits = []
    for rel, lines in corp.items():
        for i in range(0, max(0, len(lines) - size + 1)):
            if sha12("\n".join(lines[i : i + size])) == want:
                hits.append((rel, i + 1, i + size))
    hits.sort(key=lambda h: (prefer not in h[0], len(h[0]), h[0]))
    return hits


def parse_pin_tables(ts_path: pathlib.Path, names: list[str]):
    text = ts_path.read_text(encoding="utf-8", errors="replace")
    tables: dict[str, list[tuple]] = {}
    for nm in names:
        m = re.search(r"const " + re.escape(nm) + r"(?::[^=]*)?=\s*\[(.*?)\n\];", text, re.S)
        if not m:
            print(f"!! table not found: {nm}")
            continue
        rows = re.findall(
            r'\["([^"]+)",\s*(\d+),\s*(\d+),\s*"([0-9a-f]{12})"\]', m.group(1)
        )
        tables[nm] = [(a, int(b), int(c), d) for a, b, c, d in rows]
    return tables


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    ts = ROOT / "agent_core" / "test" / sys.argv[1]
    names = sys.argv[2:]
    prefer = sys.argv[-1] if sys.argv[-1].endswith(".dart") else ""
    if prefer:
        names = names[:-1]
    corp = corpus()
    print(f"# corpus: {len(corp)} dart files\n")
    moved = changed = 0
    for table, pins in parse_pin_tables(ts, names).items():
        print(f"## {table}  ({len(pins)} pins)")
        for name, frm, to, want in pins:
            hits = find_window(corp, want, to - frm + 1, prefer)
            if hits:
                rel, a, b = hits[0]
                more = "" if len(hits) == 1 else f"   (+{len(hits) - 1} more)"
                print(f"  MOVED    {name:<24} {frm:>5}..{to:<5} -> {rel}:{a}..{b}{more}")
                moved += 1
            else:
                print(f"  CHANGED  {name:<24} {frm:>5}..{to:<5}  {want} absent -> Dart changed")
                changed += 1
        print()
    print(f"# moved={moved} changed={changed}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
