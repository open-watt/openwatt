#!/usr/bin/env python3
"""Package a BK7258 application for the factory bootloader to install from the update slot."""

import argparse
import lzma
from pathlib import Path
import struct
from zlib import crc32

FULL_IMAGE = 0x4C5A4350
SECTOR = 4096


def compress(firmware):
    # The bootloader unpacks with a 4 KiB dictionary, and hangs if lc + lp exceeds 3.
    settings = {"id": lzma.FILTER_LZMA2, "preset": 9 | lzma.PRESET_EXTREME, "dict_size": SECTOR, "lc": 2, "lp": 1, "pb": 1}
    return lzma.compress(firmware, lzma.FORMAT_XZ, lzma.CHECK_CRC32, filters=[settings])


def pack(firmware):
    body = compress(firmware)

    def header(checksum):
        # version, type, checksum of this header, CRC of the new image, old and new length, body offset and start,
        # body length and CRC, step, buffer size, mode, file index, minimum version, chip name, extension length
        return struct.pack("<12IBBH8sI", 1, FULL_IMAGE, checksum, crc32(firmware), 0, len(firmware), 64, 0,
                           len(body), crc32(body), 0, SECTOR, 0, 0, 0, b"bk7258", 0)

    return header(crc32(header(0))) + body


def main():
    def number(text):
        return int(text, 0)

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="app.bin, with a CRC behind every 32 bytes")
    parser.add_argument("update", type=Path)
    parser.add_argument("slot_start", type=number)
    parser.add_argument("slot_end", type=number)
    args = parser.parse_args()

    app = args.app.read_bytes()
    if len(app) % 34 or app[0x100 // 32 * 34:][:8] != b"BK7236\0\0":
        parser.error(f"{args.app} is not a packed BK7258 application")
    # The bootloader writes the CRCs itself.
    image = pack(b"".join(app[at:at + 32] for at in range(0, len(app), 34)))
    limit = args.slot_end - args.slot_start
    if len(image) > limit:
        parser.error(f"update exceeds {limit} bytes by {len(image) - limit} bytes")
    args.update.write_bytes(image)
    print(f"Update: {len(image):,} / {limit:,} bytes")


if __name__ == "__main__":
    main()
