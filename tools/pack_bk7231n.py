#!/usr/bin/env python3
"""Package a packed OpenWatt BK7231N image for UART and the stock OTA bootloader.

Install ltchiptool==4.14.4 before building the BK7231N release.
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
    args = parser.parse_args()

    board = Board("generic-bk7231n-qfn32-tuya")
    binary = BekenBinary(bytes.fromhex(board["build.bkcrypt_coeffs"]))
    firmware = args.firmware.read_bytes()

    ota = RBL(compression=OTACompression.GZIP, encryption=OTAEncryption.AES256)
    ota_image = b"".join(binary.ota_package(BytesIO(firmware), ota,
                                            key=board["build.bkota.key"],
                                            iv=board["build.bkota.iv"]))
    # Keep the last eight sectors of the download partition available for LittleFS.
    ota_limit = board.region("download")[1] - 32 * 1024
    if len(ota_image) > ota_limit:
        parser.error(f"OTA image exceeds {ota_limit} bytes by {len(ota_image) - ota_limit} bytes")

    # The flash controller uses 34 physical bytes for each 32-byte app block.
    app_start, app_limit, _ = board.region("app")
    app_address = app_start // 34 * 32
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
