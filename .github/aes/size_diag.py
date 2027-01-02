"""Compare section and symbol sizes of the base and candidate ELF dumps in one directory."""

import collections
import pathlib
import re
import sys

d = pathlib.Path(sys.argv[1])


def sections(name):
    r = collections.OrderedDict()
    for line in (d / name).read_text().splitlines():
        p = line.split()
        if len(p) >= 6 and p[0].isdigit():
            r[p[1]] = (int(p[2], 16), int(p[3], 16))
    return r


def symbols(name):
    r = collections.Counter()
    for line in (d / name).read_text().splitlines():
        p = line.split(None, 3)
        if len(p) == 4:
            r[(p[2], p[3])] += int(p[1], 16)
    return r


out = [(d / "revisions.txt").read_text(), ""]
sb, sc = sections("base.sections"), sections("candidate.sections")
out.append("SECTIONS (size base, size candidate, delta, vma base, vma candidate)")
for n in list(dict.fromkeys(list(sb) + list(sc))):
    b, c = sb.get(n, (0, 0)), sc.get(n, (0, 0))
    out.append(f"{n:28} {b[0]:>10} {c[0]:>10} {c[0] - b[0]:>+8}  {b[1]:#x} {c[1]:#x}")

yb, yc = symbols("base.symbols"), symbols("candidate.symbols")
deltas = [(yc[k] - yb[k], k) for k in set(yb) | set(yc) if yc[k] != yb[k]]
by_type = collections.Counter()
for v, k in deltas:
    by_type[k[0]] += v
out += ["", "SYMBOL DELTA TOTALS BY nm TYPE"]
out += [f"{t}  {v:+}" for t, v in sorted(by_type.items())]


def module(name):
    m, parts = re.match(r"_D(?=\d)", name), []
    at = 2
    while m and len(parts) < 4:
        n = re.match(r"\d+", name[at:])
        if not n or name[at] == "0":
            break
        at += len(n.group())
        parts.append(name[at:at + int(n.group())])
        at += int(n.group())
    return ".".join(parts[:3]) if parts else "(C, assembly and compiler-made)"


by_module = collections.Counter()
for v, k in deltas:
    by_module[(k[0].upper() in "BD" and "ram " or "code", module(k[1]))] += v
out += ["", "BY MODULE (ram is data and bss symbols)"]
out += [f"{v:>+8} {k[0]} {k[1]}" for k, v in sorted(by_module.items(), key=lambda x: -abs(x[1]))[:60]]
out += ["", f"SYMBOLS CHANGED: {len(deltas)} (delta, base size, candidate size, type, name)"]
for v, k in sorted(deltas, key=lambda x: -abs(x[0]))[:150]:
    out.append(f"{v:>+7} {yb[k]:>7} {yc[k]:>7} {k[0]} {k[1][:300]}")
out += ["", "FILES base", (d / "base.files").read_text(), "FILES candidate", (d / "candidate.files").read_text()]
(d / "report.txt").write_text("\n".join(out))
print("\n".join(out))
