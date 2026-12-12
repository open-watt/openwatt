#!/usr/bin/env python3
"""Rank the static RAM a binary costs, by symbol.

Heap allocations show up in the allocation profiler; this covers the other
half, the globals the linker places in .data and .bss. On an embedded target
.data is the worse of the two: it occupies RAM *and* carries an initialiser
image in flash that gets copied at startup, so a global that only looks
zero-initialised is paying twice.

    ramreport.py <binary> [--objdump TOOL] [--top N] [--module | --owners FILE]

--owners rolls symbols up to modules.mk keys, reading the file-to-key table
that `dmd -run tools/modlint.d --owners` prints. Unowned source is `core`,
urt is `urt`, druntime is `druntime`, LDC's unnamed array literals are
`d-literals`, and anything else not D-mangled is `sdk`.
Emulated TLS (ESP targets) is reported apart: the linker places only a
control block per variable, and the variable itself is heap-allocated by
each thread that touches it.
"""

import argparse
import collections
import re
import subprocess
import sys

def classify(section):
    s = section.lower()
    if "rodata" in s or "rel.ro" in s:
        return None
    parts = set(filter(None, re.split(r"[._]+", s)))
    if parts & {"bss", "sbss", "tbss", "noinit", "common"}:
        return "bss"
    if parts & {"data", "sdata", "tdata"}:
        return "data"
    return None


def section_bytes(binary, objdump, section):
    out = subprocess.run([objdump, "-s", "-j", section, binary],
                         capture_output=True, text=True).stdout
    mem = {}
    for line in out.splitlines():
        f = line.split()
        if len(f) < 2 or not re.fullmatch(r"[0-9a-f]+", f[0]):
            continue
        addr = int(f[0], 16)
        for word in f[1:5]:
            if not re.fullmatch(r"[0-9a-f]+", word):
                break
            for i in range(0, len(word), 2):
                mem[addr] = int(word[i:i + 2], 16)
                addr += 1
    return mem


def emutls_sizes(binary, objdump, controls):
    """Read the size word (first, little-endian) of each __emutls_v control block."""
    sizes, cache = {}, {}
    for (section, addr), (name, width) in controls.items():
        if not width:
            continue
        if section not in cache:
            cache[section] = section_bytes(binary, objdump, section)
        mem = cache[section]
        if all(addr + i in mem for i in range(width)):
            sizes[(section, addr)] = (name, sum(mem[addr + i] << (8 * i) for i in range(width)))
    return sizes


def symbols(binary, objdump, controls=None):
    out = subprocess.run([objdump, "-t", binary],
                         capture_output=True, text=True, check=True).stdout
    for line in out.splitlines():
        # addr flags... section size name
        f = line.split()
        if len(f) < 5 or not f[0][:1].isdigit() and not f[0][:1] in "abcdef":
            continue
        section, size, name = f[-3], f[-2], f[-1]
        kind = classify(section)
        if kind is None:
            continue
        try:
            sz = int(size, 16)
        except ValueError:
            continue
        addr = int(f[0], 16)
        if controls is not None and name.startswith("__emutls_v."):
            known, width = controls.get((section, addr), (name, 0))
            controls[(section, addr)] = (min(known, name, key=rank), max(width, min(sz // 4, 8)))
        if sz:
            yield addr, sz, kind, section, name


def rank(name):
    """Of two names for the same storage, the lower ranks first for attribution."""
    return (not name.startswith(("_D", "__emutls_")), name)


def count_once(rows):
    """Charge each byte of storage once: aliases and nested symbols add nothing, overlaps only their excess."""
    out, aliases, overlaps = [], 0, 0
    by_section = collections.defaultdict(list)
    for r in rows:
        by_section[r[3]].append(r)
    for sec, rs in by_section.items():
        rs.sort(key=lambda r: (r[0], -r[1], rank(r[4])))
        end = None
        for addr, sz, kind, section, name in rs:
            if end is not None and addr + sz <= end:
                aliases += 1
                continue
            if end is not None and addr < end:
                overlaps += 1
                sz, addr = addr + sz - end, end
            out.append((addr, sz, kind, section, name))
            end = addr + sz
    return out, aliases, overlaps


def demangle(names, nm_cxxfilt="c++filt"):
    if not names:
        return {}
    try:
        out = subprocess.run([nm_cxxfilt], input="\n".join(names),
                             capture_output=True, text=True, check=True).stdout
        return dict(zip(names, out.splitlines()))
    except (subprocess.CalledProcessError, FileNotFoundError):
        return {}


# _D3urt3mem7profile9_countersS... -> urt.mem.profile._counters
DMANGLE = re.compile(r"^_D((?:\d+[A-Za-z0-9_]+)+)")


def d_demangle(name):
    m = DMANGLE.match(name)
    if not m:
        return name
    rest, parts = m.group(1), []
    while rest:
        n = re.match(r"(\d+)", rest)
        if not n:
            break
        ln = int(n.group(1))
        start = n.end()
        parts.append(rest[start:start + ln])
        rest = rest[start + ln:]
    return ".".join(parts) if parts else name


def load_owners(path):
    owners = {}
    for line in open(path):
        f = line.split()
        if not f or not f[0].startswith("src/") or not f[0].endswith(".d"):
            continue
        mod = f[0][len("src/"):-len(".d")].split("/")
        if mod[-1] == "package":
            mod = mod[:-1]
        owners[".".join(mod)] = f[1] if len(f) > 1 else "core"
    return owners


def key_of(raw, pretty, owners):
    if raw.startswith((".constarray", ".dynarrayStorage")):
        return "d-literals"
    if not re.match(r"^(__emutls_[vt]\.)?_D\d", raw):
        return "sdk"
    parts = pretty.split(".")
    if parts[0] == "urt":
        return "urt"
    for n in range(len(parts) - 1, 0, -1):
        k = owners.get(".".join(parts[:n]))
        if k:
            return k
    return "druntime" if parts[0] in ("core", "rt", "object", "ldc", "gcc") else "core"


def module_of(pretty):
    # urt.mem.profile._counters -> urt.mem.profile
    return pretty.rsplit(".", 1)[0] if "." in pretty else "(none)"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("--objdump", default="objdump")
    ap.add_argument("--top", type=int, default=30)
    ap.add_argument("--module", action="store_true",
                    help="aggregate by module instead of listing symbols")
    ap.add_argument("--owners", metavar="FILE",
                    help="aggregate by modules.mk key, from `modlint --owners` output")
    args = ap.parse_args()

    controls = {}
    raw, aliases, overlaps = count_once(list(symbols(args.binary, args.objdump, controls)))
    tls = emutls_sizes(args.binary, args.objdump, controls) if controls else {}
    syms = [(sz, kind, sec, d_demangle(nm.split(".", 1)[1] if nm.startswith("__emutls_") else nm), nm) for _, sz, kind, sec, nm in raw]
    if not syms:
        print("no RAM symbols found (stripped binary?)", file=sys.stderr)
        return 1

    total = sum(s[0] for s in syms)
    data = sum(s[0] for s in syms if s[1] == "data")
    bss = total - data
    print(f"static RAM in symbols: {total} bytes  (.data {data}, .bss {bss})")
    if aliases or overlaps:
        print(f"  {aliases} alias or nested symbol(s) counted once; {overlaps} partial overlap(s) charged their excess only")
    print()

    if tls:
        print(f"emulated TLS: {len(tls)} variables, {sum(sz for _, sz in tls.values())} bytes per thread that touches them all")
        print()

    if args.owners:
        owners = load_owners(args.owners)
        agg = collections.defaultdict(lambda: [0, 0, 0, None])
        for sz, kind, sec, name, nm in syms:
            slot = agg[key_of(nm, name, owners)]
            slot[0] += sz
            if kind == "data":
                slot[1] += sz
            if not slot[3] or sz > slot[3][0]:
                slot[3] = (sz, name)
        for nm, sz in tls.values():
            agg[key_of(nm, d_demangle(nm.split(".", 1)[1]), owners)][2] += sz
        rows = sorted(agg.items(), key=lambda kv: kv[1][0] + kv[1][2], reverse=True)
        print(f"{'bytes':>9} {'.data':>8} {'emutls':>8}  {'key':<14} largest")
        for key, (sz, dsz, tsz, big) in rows[:args.top]:
            print(f"{sz:9} {dsz:8} {tsz:8}  {key:<14} {big[1] + ' ' + str(big[0]) if big else ''}")
    elif args.module:
        agg = collections.defaultdict(lambda: [0, 0])
        for sz, kind, sec, name, nm in syms:
            slot = agg[module_of(name)]
            slot[0] += sz
            if kind == "data":
                slot[1] += sz
        rows = sorted(agg.items(), key=lambda kv: kv[1][0], reverse=True)
        print(f"{'bytes':>9} {'of which .data':>14}  module")
        for mod, (sz, dsz) in rows[:args.top]:
            print(f"{sz:9} {dsz:14}  {mod}")
    else:
        rows = syms + [(sz, "tls", "emutls", d_demangle(nm.split(".", 1)[1]), nm) for nm, sz in tls.values()]
        print(f"{'bytes':>9} {'section':>12}  symbol")
        for sz, kind, sec, name, nm in sorted(rows, key=lambda r: r[0], reverse=True)[:args.top]:
            print(f"{sz:9} {sec:>12}  {name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
