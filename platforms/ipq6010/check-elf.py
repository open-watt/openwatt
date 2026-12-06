"""Check the ELF fields consumed by the IPQ6010 RouterBOOT loader."""

import struct
import sys
from pathlib import Path


def check(image, load_address):
    ident, kind, machine, version, entry, phoff, _, flags, ehsize, phsize, phnum, *_ = (
        struct.unpack_from("<16sHHIQQQIHHHHHH", image)
    )
    if ident[:7] != b"\x7fELF\x02\x01\x01" or (kind, machine, version, flags) != (2, 183, 1, 0):
        raise ValueError("expected a little-endian AArch64 executable")
    if (entry, phoff, ehsize, phsize, phnum) != (load_address, 64, 64, 56, 1):
        raise ValueError("expected RouterBOOT entry address and one ELF program header")

    kind, flags, offset, virt, phys, filesz, memsz, alignment = struct.unpack_from(
        "<II6Q", image, phoff
    )
    if (kind, flags, virt, phys) != (1, 7, load_address, load_address):
        raise ValueError("expected a single RWE segment loaded at the entry address")
    if alignment < 4 or alignment & (alignment - 1) or offset % alignment != entry % alignment:
        raise ValueError("invalid segment alignment")
    if offset < phoff + phsize or filesz != memsz or not 0 < filesz <= len(image) - offset:
        raise ValueError("RouterBOOT must copy the entire segment from the file")
    print(f"RouterBOOT AArch64 ELF at {entry:#010x}, {filesz} load bytes")


if __name__ == "__main__":
    path, address = sys.argv[1:]
    try:
        check(Path(path).read_bytes(), int(address, 0))
    except (ValueError, struct.error) as error:
        sys.exit(f"{path}: {error}")
