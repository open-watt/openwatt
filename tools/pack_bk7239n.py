#!/usr/bin/env python3
"""Package a BK7239N application for the stock bootloader to install from the update slot.

Install ltchiptool==4.14.4 before packaging a release.
"""

import argparse
from io import BytesIO
from pathlib import Path

from ltchiptool.soc.bk72xx.util import BekenBinary, RBL
from ltchiptool.soc.bk72xx.util.rbl import OTACompression, OTAEncryption

# The stock bootloader's defaults.
KEY = "0123456789ABCDEF0123456789ABCDEF"
IV = "0123456789ABCDEF"


def main():
    number = lambda text: int(text, 0)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="app.bin, with a CRC behind every 32 bytes")
    parser.add_argument("ota_image", type=Path)
    parser.add_argument("slot_start", type=number)
    parser.add_argument("slot_end", type=number)
    args = parser.parse_args()

    app = args.app.read_bytes()
    if len(app) % 34 or app[0x1100 // 32 * 34:][:8] != b"BK7236\0\0":
        parser.error(f"{args.app} is not a packed BK7239N application")
    # The bootloader writes the CRCs itself.
    firmware = b"".join(app[at:at + 32] for at in range(0, len(app), 34))

    # The updater refuses an image without this name.
    rbl = RBL(compression=OTACompression.GZIP, encryption=OTAEncryption.AES256, sn="bk7239n")
    image = b"".join(BekenBinary().ota_package(BytesIO(firmware), rbl, key=KEY, iv=IV))
    limit = args.slot_end - args.slot_start
    if len(image) > limit:
        parser.error(f"OTA image exceeds {limit} bytes by {len(image) - limit} bytes")
    args.ota_image.write_bytes(image)
    print(f"OTA image: {len(image):,} / {limit:,} bytes")


if __name__ == "__main__":
    main()
