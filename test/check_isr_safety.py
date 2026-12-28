#!/usr/bin/env python3
"""Check recognized direct transfers and supported literal calls from resident code.

A flash-mapped callee may be unavailable during flash writes. Walk from
resident D symbols, C shim entries and the reflex NMI vector. Other SDK
code in IRAM can legitimately call flash from cache-enabled contexts.

Link-fabric tasks require @isr_safe at registration. That marker does not
enforce placement. Dynamic callback targets and runtime data residency
require separate checks.

  python3 test/check_isr_safety.py <elf> --objdump <path-to-objdump>
"""

import argparse
import re
import subprocess
import sys

RESIDENT_HINTS = ("iram", "ramfunc", "rtc_text", "rtc.text")
# All resident D functions, the C shim and the synthesized reflex NMI vector.
ROOT_PATTERNS = (
    re.compile(r"^_D[0-9]"),
    re.compile(r"^ow_"),
    re.compile(r"^xt_nmi$"),
)

SECTION_RE = re.compile(r"^\s*\d+\s+(\S+)\s+([0-9a-f]+)\s+([0-9a-f]+)\s+", re.IGNORECASE)
FUNC_RE = re.compile(r"^([0-9a-f]+) <([^>]+)>:")
INSN_RE = re.compile(r"^\s*([0-9a-f]+):\s+[0-9a-f ]+\s+(\S+)\s*(.*)$", re.IGNORECASE)
TARGET_RE = re.compile(r"\b([0-9a-f]{6,16})\s+<([^>+]+)(?:\+0x[0-9a-f]+)?>", re.IGNORECASE)
L32R_RE = re.compile(r"^l32r\s+(a\d+),", re.IGNORECASE)
CALLX_RE = re.compile(r"^callx\d+\s+(a\d+)$", re.IGNORECASE)
CALL_PREFIXES = ("call", "j", "bl")


def run(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"FAILED: {' '.join(cmd)}\n{r.stderr.strip()}")
    return r.stdout


def sections(objdump, elf):
    found = []
    for line in run([objdump, "-h", elf]).splitlines():
        m = SECTION_RE.match(line)
        if m and int(m.group(2), 16):
            vma = int(m.group(3), 16)
            found.append((m.group(1), vma, vma + int(m.group(2), 16)))
    return found


def classify(addr, secs):
    for name, lo, hi in secs:
        if lo <= addr < hi:
            return name
    return None


def resident(section):
    return section is not None and any(h in section.lower() for h in RESIDENT_HINTS)


def target_ref(operands):
    matches = TARGET_RE.findall(operands)
    if matches:
        address, name = matches[-1]
        return name, int(address, 16)
    return None


def functions(objdump, elf, section):
    found = []
    for line in run([objdump, "-d", "-j", section, elf]).splitlines():
        head = FUNC_RE.match(line)
        if head:
            found.append((head.group(2), int(head.group(1), 16), []))
        elif found:
            found[-1][2].append(line)
    for i, (name, start, lines) in enumerate(found):
        code = decode(lines)
        # LLVM jumps over the literals it places at the start of an Xtensa function.
        target = target_ref(code[0][2]) if code and code[0][1] == "j" else None
        if target and target[0] == name and target[1] > start:
            entry = target[1]
            body = [insn for insn in code if insn[0] >= entry]
            # objdump decodes the literals too, and can run past the entry in the middle of an instruction.
            if not body or body[0][0] != entry:
                stop = [f"--stop-address=0x{found[i + 1][1]:x}"] if i + 1 < len(found) else []
                body = decode(run([objdump, "-d", "-j", section, f"--start-address=0x{entry:x}", *stop, elf]).splitlines())
            if body and body[0][:2] == (entry, "entry"):
                code = body
        yield name, code


def decode(lines):
    matches = ((INSN_RE.match(line), line.strip()) for line in lines)
    return [(int(m.group(1), 16), m.group(2).lower(), m.group(3), line) for m, line in matches if m]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("elf")
    ap.add_argument("--objdump", required=True)
    args = ap.parse_args()

    secs = sections(args.objdump, args.elf)
    resident_secs = [s for s in secs if resident(s[0])]
    if not resident_secs:
        sys.exit("no resident code sections found; the ELF or section names are unexpected")

    # caller -> {(callee_name, callee_addr): instruction} across all resident code
    graph, roots = {}, set()
    for name, _, _ in resident_secs:
        for current, code in functions(args.objdump, args.elf, name):
            graph.setdefault(current, {})
            if any(p.match(current) for p in ROOT_PATTERNS):
                roots.add(current)
            registers = {}
            for _, opcode, operands, line in code:
                load = L32R_RE.match(f"{opcode} {operands}")
                if load:
                    target = target_ref(operands)
                    if target:
                        registers[load.group(1)] = target, line
                    continue
                # A load through a literal address replaces the address with a runtime value.
                if opcode in ("l32i", "l32i.n", "l16ui", "l16si", "l8ui"):
                    registers.pop(operands.split(",")[0], None)
                callx = CALLX_RE.match(f"{opcode} {operands}")
                if callx:
                    if callx.group(1) in registers:
                        target, literal = registers[callx.group(1)]
                        graph[current].setdefault(target, f"{literal}\n      {line}")
                    continue
                if opcode.startswith(CALL_PREFIXES):
                    target = target_ref(operands)
                    if target:
                        # The same libgcc block serves the SDK and the application.
                        if target[0].startswith(("__riscv_save_", "__riscv_restore_")) and not resident(classify(target[1], secs)):
                            sys.exit(f"{current} calls flash register helper {target[0]} from {name}")
                        graph[current].setdefault(target, line)

    if not graph:
        sys.exit("disassembled no functions; the checker is not doing its job")
    if not roots:
        sys.exit("found no OpenWatt/uRT symbols in resident sections; nothing was actually checked")

    # Each reached function remembers its caller and the instruction that reached it.
    seen, queue, violations, edges = dict.fromkeys(roots), list(roots), [], 0
    while queue:
        caller = queue.pop()
        for (callee, addr), instruction in graph.get(caller, {}).items():
            edges += 1
            section = classify(addr, secs)
            if section is not None and not resident(section):
                violations.append((caller, callee, section, addr, instruction))
            elif callee not in seen:
                seen[callee] = caller, instruction
                queue.append(callee)

    print(f"resident sections: {', '.join(s[0] for s in resident_secs)}")
    print(f"roots: {len(roots)}   reachable functions: {len(seen)}   direct calls: {edges}")
    if violations:
        print(f"\n{len(violations)} call(s) leave resident memory:\n")
        for caller, callee, section, addr, instruction in violations:
            print(f"  {caller}\n      -> {callee}  [{section} @ 0x{addr:08x}]\n      {instruction}")
            while seen[caller]:
                caller, instruction = seen[caller]
                print(f"    reached from {caller}\n      {instruction}")
        return 1
    print("OK: no direct interrupt-context calls reach demand-paged sections")
    return 0


if __name__ == "__main__":
    sys.exit(main())
