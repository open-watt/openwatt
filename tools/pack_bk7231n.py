#!/usr/bin/env python3
"""Package a packed OpenWatt BK7231N or XH-WB3S image for UART and the stock OTA bootloader.

Install ltchiptool==4.14.4 before packaging a release.
"""

import argparse
from io import BytesIO
from pathlib import Path

from ltchiptool import Board
from ltchiptool.soc.bk72xx.util import BekenBinary, RBL
from ltchiptool.soc.bk72xx.util.rbl import OTACompression, OTAEncryption


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("firmware", type=Path)
    parser.add_argument("serial_image", type=Path)
    parser.add_argument("ota_image", type=Path)
    parser.add_argument("--board", choices=["bk7231n", "xh-wb3s"], default="bk7231n")
    args = parser.parse_args()

    firmware = args.firmware.read_bytes()
    signature = firmware[0x100:0x108] == b"BK7238\0\0"
    if signature != (args.board == "xh-wb3s"):
        parser.error("BK7238 signature does not match selected board")
    if signature:
        board = Board("xh-wb3s")
        binary = BekenBinary()
        # Physical FAL download starts at 0x132000. Reserve its last 64 KiB for littlefs.
        ota_limit = 0x1D0000 - 0x132000
        if len(firmware) > 0x110000 - 96:
            parser.error("Firmware overlaps the application trailer")
    else:
        board = Board("generic-bk7231n-qfn32-tuya")
        binary = BekenBinary(bytes.fromhex(board["build.bkcrypt_coeffs"]))
        ota_limit = board.region("download")[1] - 32 * 1024

    ota = RBL(compression=OTACompression.GZIP, encryption=OTAEncryption.AES256)
    if signature:
        # Distinguish the two otherwise identical app headers before staging.
        ota.sn = "xh-wb3s"
    ota_image = b"".join(binary.ota_package(BytesIO(firmware), ota,
                                            key=board["build.bkota.key"],
                                            iv=board["build.bkota.iv"]))
    if len(ota_image) > ota_limit:
        parser.error(f"OTA image exceeds {ota_limit} bytes by {len(ota_image) - ota_limit} bytes")

    # The flash controller uses 34 physical bytes for each 32-byte app block.
    app_start, app_limit, _ = board.region("app")
    app_address = app_start // 34 * 32
    if signature:
        # The XH loader accepts plain records with CRC16 and the chip signature.
        serial_image = b"".join(binary.crc(firmware.ljust((len(firmware) + 31) & ~31, b"\xff")))
    else:
        app = RBL(container_size=int(board["build.bkrbl_size_app"], 16))
        serial_image = b"".join(binary.package(BytesIO(firmware), app_address, len(firmware), app))
    if len(serial_image) > app_limit:
        parser.error(f"Serial image exceeds {app_limit} bytes by {len(serial_image) - app_limit} bytes")

    args.serial_image.write_bytes(serial_image)
    args.ota_image.write_bytes(ota_image)
    print(f"Serial image (flash at {app_start:#x}): {len(serial_image):,} bytes")
    print(f"OTA image: {len(ota_image):,} / {ota_limit:,} bytes")


if __name__ == "__main__":
    main()
