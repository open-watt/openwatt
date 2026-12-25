"""Wrap a kernel in the NPK container that RouterBOOT starts as `bootimage`."""

import struct
import sys
import zlib
from pathlib import Path


def entry(mode, name, data=b""):
    return struct.pack("<H22xIH", mode, len(data), len(name)) + name + data


def part(kind, data):
    return struct.pack("<HI", kind, len(data)) + data


def pack(kernel):
    files = entry(0o40755, b"boot") + entry(0o100755, b"boot/kernel", kernel) + entry(0o100644, b"UPGRADED", bytes(32))
    # RouterBOOT is only known to read uncompressed zlib blocks of this size.
    blocks = [files[i : i + 0x8000] for i in range(0, len(files), 0x8000)]
    stored = b"".join(struct.pack("<BHH", i == len(blocks) - 1, len(b), len(b) ^ 0xFFFF) + b for i, b in enumerate(blocks))
    payload = b"\x78\x01" + stored + struct.pack(">I", zlib.adler32(files))
    # The first part pads the empty filesystem part's data to a 4 KiB boundary.
    body = part(22, bytes(4096 - 20)) + part(21, bytes(4096)) + part(4, payload)
    return b"\x1e\xf1\xd0\xba" + struct.pack("<I", len(body)) + body


if __name__ == "__main__":
    source, target = sys.argv[1:]
    Path(target).write_bytes(pack(Path(source).read_bytes()))
