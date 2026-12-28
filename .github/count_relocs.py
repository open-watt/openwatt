from pathlib import Path
import sys, struct
from elftools.elf.elffile import ELFFile
with open(sys.argv[1], "rb") as src:
    elf = ELFFile(src)
    assert elf["e_machine"] == "EM_RISCV" and elf.elfclass == 32 and elf.little_endian
    counts = [0] * 256
    for section in elf.iter_sections():
        if section["sh_type"] in ("SHT_RELA", "SHT_REL"):
            stride = section["sh_entsize"]
            assert stride in (8, 12)
            for kind in section.data()[4::stride]:
                counts[kind] += 1
    assert sum(counts) > 1000
    print("relocations",sum(counts),"R_RISCV_RELAX",counts[51])
    print("relax",counts[51])
    assert (counts[51] > 0) == (sys.argv[2] == "on")
