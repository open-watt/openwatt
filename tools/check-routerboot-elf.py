"""Check the ELF fields consumed by MikroTik's RouterBOOT netboot loader."""

import struct
import sys
from pathlib import Path

# The ARM startup never enables CP10 or CP11, so its image must be soft-float EABI5.
MACHINES = {(1, 40): ("ARM", 0x05000200), (1, 8): ("MIPS", None), (2, 183): ("AArch64", 0)}


def check(image, load_address):
    ident = image[:16]
    if ident[:4] != b"\x7fELF" or ident[4] not in (1, 2) or ident[5:7] != b"\x01\x01":
        raise ValueError("expected a little-endian ELF")
    wide = ident[4] == 2
    header = "<HHIQQQIHHHHHH" if wide else "<HHIIIIIHHHHHH"
    kind, e_machine, version, entry, phoff, _, e_flags, ehsize, phsize, phnum, *_ = struct.unpack_from(header, image, 16)
    if (kind, version) != (2, 1) or (ident[4], e_machine) not in MACHINES:
        raise ValueError("expected an ARM, MIPS or AArch64 executable")
    name, expected_flags = MACHINES[ident[4], e_machine]
    if expected_flags is not None and e_flags != expected_flags:
        raise ValueError(f"expected {name} ELF flags {expected_flags:#x}, found {e_flags:#x}")
    if (entry, phoff, ehsize, phsize, phnum) != ((load_address, 64, 64, 56, 1) if wide else (load_address, 52, 52, 32, 1)):
        raise ValueError("expected RouterBOOT entry address and one ELF program header")

    if wide:
        kind, flags, offset, virt, phys, filesz, memsz, alignment = struct.unpack_from("<II6Q", image, phoff)
    else:
        kind, offset, virt, phys, filesz, memsz, flags, alignment = struct.unpack_from("<8I", image, phoff)
    if (kind, flags, virt, phys) != (1, 7, load_address, load_address):
        raise ValueError("expected a single RWE segment loaded at the entry address")
    if alignment < 4 or alignment & (alignment - 1) or offset % alignment != entry % alignment:
        raise ValueError("invalid segment alignment")
    if offset < phoff + phsize or filesz != memsz or not 0 < filesz <= len(image) - offset:
        raise ValueError("RouterBOOT must copy the entire segment from the file")
    print(f"RouterBOOT {name} ELF at {entry:#010x}, {filesz} load bytes")


if __name__ == "__main__":
    path, address = sys.argv[1:]
    try:
        check(Path(path).read_bytes(), int(address, 0))
    except (ValueError, struct.error) as error:
        sys.exit(f"{path}: {error}")
