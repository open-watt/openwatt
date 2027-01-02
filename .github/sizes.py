"""Section and symbol size changes between two readelf dumps: sizes.py <dir> <old> <new>."""
import collections
import pathlib
import re
import shutil
import subprocess
import sys

d, old, new = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]


def sections(name):
    found = {}
    for line in (d / (name + ".sections")).read_text().splitlines():
        m = re.match(r"\s*\[\s*(\d+)\]\s+(\S+)\s+\S+\s+[0-9a-f]+\s+[0-9a-f]+\s+([0-9a-f]+)", line)
        if m:
            found[m[1]] = (m[2], int(m[3], 16))
    return found


def symbols(name, names):
    sizes, seen = collections.Counter(), set()
    for line in (d / (name + ".symbols")).read_text().splitlines():
        p = line.split()
        if len(p) < 8 or p[3] not in ("FUNC", "OBJECT") or p[6] not in names:
            continue
        size = int(p[2], 0)
        if size and (p[1], p[6]) not in seen:  # a folded function counts once
            seen.add((p[1], p[6]))
            sizes[(names[p[6]][0], p[7])] += size
    return sizes


a, b = sections(old), sections(new)
print(f"=== {old} -> {new}")
sa, sb = dict(a.values()), dict(b.values())
for n in sorted(set(sa) | set(sb)):
    if sa.get(n, 0) != sb.get(n, 0) and not n.startswith((".debug", ".symtab", ".strtab")):
        print(f"section {n:28} {sa.get(n, 0):>9} {sb.get(n, 0):>9} {sb.get(n, 0) - sa.get(n, 0):+}")
ya, yb = symbols(old, a), symbols(new, b)
changes = [(yb[k] - ya[k], k) for k in set(ya) | set(yb) if ya[k] != yb[k]]
totals = collections.Counter()
for v, (section, _) in changes:
    totals[section] += v
print("symbol totals", dict(totals))
demangle = shutil.which("ddemangle")
for v, (section, symbol) in sorted(changes, key=lambda c: (-abs(c[0]), c[1]))[:70]:
    if demangle:
        symbol = subprocess.run([demangle], input=symbol, capture_output=True, text=True).stdout.strip() or symbol
    print(f"{v:+6} {ya[(section, symbol)] if not demangle else ''} {section} {symbol[:170]}")
