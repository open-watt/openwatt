"""Compare section and symbol sizes of two ELF dumps in one directory: size_diag.py <dir> <from> <to>."""

import collections
import pathlib
import sys

d = pathlib.Path(sys.argv[1])
old, new = sys.argv[2], sys.argv[3]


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


out = [f"=== {old} -> {new} ===", (d / "revisions.txt").read_text(), ""]
sb, sc = sections(old + ".sections"), sections(new + ".sections")
out.append(f"SECTIONS (size {old}, size {new}, delta, vma {old}, vma {new})")
for n in list(dict.fromkeys(list(sb) + list(sc))):
    b, c = sb.get(n, (0, 0)), sc.get(n, (0, 0))
    out.append(f"{n:28} {b[0]:>10} {c[0]:>10} {c[0] - b[0]:>+8}  {b[1]:#x} {c[1]:#x}")

yb, yc = symbols(old + ".symbols"), symbols(new + ".symbols")
deltas = [(yc[k] - yb[k], k) for k in set(yb) | set(yc) if yc[k] != yb[k]]
by_type = collections.Counter()
for v, k in deltas:
    by_type[k[0]] += v
out += ["", "SYMBOL DELTA TOTALS BY nm TYPE"]
out += [f"{t}  {v:+}" for t, v in sorted(by_type.items())]
fw = sum(v for v, k in deltas if "firewall" in k[1])
out += ["", f"OF WHICH symbols naming 'firewall': {fw:+}"]
out += ["", f"SYMBOLS CHANGED: {len(deltas)} (delta, {old} size, {new} size, type, name)"]
for v, k in sorted(deltas, key=lambda x: -abs(x[0]))[:200]:
    out.append(f"{v:>+7} {yb[k]:>7} {yc[k]:>7} {k[0]} {k[1][:300]}")
out += ["", f"FILES {old}", (d / (old + ".files")).read_text(), f"FILES {new}", (d / (new + ".files")).read_text()]
for tag in [old,new]:
    out.extend([tag, (d / (tag + ".layout")).read_text()])
out.append("NAMED FIREWALL AND RAM DELTAS")
for v,k in sorted(deltas,key=lambda x:-abs(x[0])):
    if 'firewall' in k[1] or 'g_item_tables' in k[1] or k[0] in 'bBdD' and abs(v)>=8:
        out.append(f"{v:+} {k[0]} {k[1][:210]}")
print("\n".join(out))
