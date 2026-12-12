#!/usr/bin/env python3
"""Package an OpenWatt BL618 image using the board's original flash settings."""

import argparse
import hashlib
import struct
import zlib
from pathlib import Path


HEADER_SIZE = 0x1000
PAYLOAD_OFFSET = 0x7C
PAYLOAD_LENGTH = 0x84
PAYLOAD_HASH = 0x88
RESET_ENTRY = 0xB0
HEADER_CRC = 0xFC
RF_OFFSET = 0x400
RF_SIZE = 0x800
RF_MAGIC = b"BLRFPARAO6DkXb1k"


def package(firmware, factory):
    rf_end = RF_OFFSET + RF_SIZE
    if len(factory) < HEADER_SIZE + rf_end or factory[:4] != b"BFNP":
        raise ValueError("Expected an original BL618 ROM-bootable flash dump")

    header = bytearray(factory[:HEADER_SIZE])
    if struct.unpack_from("<I", header, PAYLOAD_OFFSET)[0] != HEADER_SIZE:
        raise ValueError("The original image must start at flash offset 0x1000")
    if struct.unpack_from("<I", header, RESET_ENTRY)[0] != 0xA0000000:
        raise ValueError("The original image must boot from the BL618 XIP window")
    if header[0x78] & 0x0F:
        raise ValueError("This tool requires an unsigned, unencrypted original image")
    if struct.unpack_from("<I", header, HEADER_CRC)[0] != zlib.crc32(header[:HEADER_CRC]):
        raise ValueError("The original boot header CRC is invalid")

    if len(firmware) < rf_end or not firmware[RF_OFFSET:rf_end].startswith(RF_MAGIC):
        raise ValueError("The firmware does not contain a linked RF parameter block")

    payload = bytearray(firmware)
    payload.extend(bytes(-len(payload) % 16))
    if HEADER_SIZE + len(payload) > len(factory):
        raise ValueError("The packaged image is larger than the original flash dump")

    header[0x7A] &= ~3
    struct.pack_into("<I", header, PAYLOAD_LENGTH, len(payload))
    header[PAYLOAD_HASH : PAYLOAD_HASH + 32] = hashlib.sha256(payload).digest()
    struct.pack_into("<I", header, HEADER_CRC, zlib.crc32(header[:HEADER_CRC]))
    return header + payload


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("firmware", type=Path, help="Raw OpenWatt fw.bin")
    parser.add_argument("factory_flash", type=Path, help="Complete original flash dump from this board")
    parser.add_argument("output", type=Path, help="New image for flashing at offset zero")
    args = parser.parse_args()

    try:
        image = package(args.firmware.read_bytes(), args.factory_flash.read_bytes())
        with args.output.open("xb") as output:
            output.write(image)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")

    print(f"{args.output}  {len(image)} bytes  SHA-256 {hashlib.sha256(image).hexdigest()}")


if __name__ == "__main__":
    main()
