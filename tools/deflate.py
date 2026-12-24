"""Compress a file to its size, as a 32-bit word, and a raw deflate stream."""

import struct
import sys
import zlib
from pathlib import Path

if __name__ == "__main__":
    source, target = sys.argv[1:]
    deflate = zlib.compressobj(9, zlib.DEFLATED, -15, 9)
    data = Path(source).read_bytes()
    Path(target).write_bytes(struct.pack("<I", len(data)) + deflate.compress(data) + deflate.flush())
