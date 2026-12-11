#!/usr/bin/env python3
"""Encode the M0P board's DTS radio profile as the BL618 RF TLV block."""

import argparse
import re
import struct
from pathlib import Path


MAGIC = b"BLRFPARAO6DkXb1k"
PROFILE_SIZE = 2048
DTS_HEADER = "/dts-v1/;"
TOKEN = re.compile(
    r'\s*(?:(/|\w+)\s*\{|(\}\s*;)|(\w+)\s*=\s*("[^"\n]*"|<[^<>]*>)\s*;)'
)

# The SDK's RF TLV field ordering and element widths.
FIELDS = {
    "wifi/brd_rf": (
        (0x01, "xtal_mode", "2s"),
        (0x02, "xtal", "5I"),
        (0x03, "pwr_mode", "2s"),
        (0x05, "pwr_table_11b", "4B"),
        (0x06, "pwr_table_11g", "8B"),
        (0x08, "pwr_offset", "14B"),
        (0x11, "pwr_offset_lp", "14B"),
        (0x07, "pwr_table_11n_ht20", "8B"),
        (0x09, "pwr_table_11n_ht40", "8B"),
        (0x0A, "pwr_table_11ac_vht20", "10B"),
        (0x0B, "pwr_table_11ac_vht40", "10B"),
        (0x0C, "pwr_table_11ac_vht80", "10B"),
        (0x0D, "pwr_table_11ax_he20", "12B"),
        (0x0E, "pwr_table_11ax_he40", "12B"),
        (0x0F, "pwr_table_11ax_he80", "12B"),
        (0x10, "pwr_table_11ax_he160", "12B"),
    ),
    "wifi/rf_temp": (
        (0x20, "en_tcal", "B"),
        (0x21, "linear_or_follow", "B"),
        (0x22, "Tchannels", "5H"),
        (0x23, "Tchannel_os", "5H"),
        (0x24, "Tchannel_os_low", "5H"),
        (0x25, "Troom_os", "H"),
    ),
    "bluetooth_zigbee/brd_rf": (
        (0x30, "pwr_table_ble", "I"),
        (0x31, "pwr_offset", "5B"),
        (0x32, "pwr_table_bt", "3I"),
        (0x33, "pwr_table_zigbee", "I"),
    ),
    "info/brd": ((0x50, "country_code", "H"),),
}


def properties(source):
    source = re.sub(r"/\*.*?\*/|//[^\n]*", "", source, flags=re.S).strip()
    if not source.startswith(DTS_HEADER):
        raise ValueError(f"Expected a {DTS_HEADER} header")
    nodes = []
    values = {}
    seen_root = False
    position = len(DTS_HEADER)
    while position < len(source):
        match = TOKEN.match(source, position)
        if not match:
            raise ValueError(f"Invalid RF DTS syntax near {source[position:position + 32].strip()!r}")
        position = match.end()
        node, end, name, raw = match.groups()
        if node:
            if node == "/":
                if seen_root:
                    raise ValueError("Duplicate root node")
                seen_root = True
            elif not nodes:
                raise ValueError("Expected an RF node inside the root node")
            nodes.append(node)
        elif not nodes:
            raise ValueError("Expected a root node")
        elif end:
            nodes.pop()
        else:
            key = ("/".join(nodes[1:]), name)
            if key in values:
                raise ValueError(f"Duplicate property {key[0]}/{name}")
            values[key] = raw
    if nodes:
        raise ValueError("Unclosed DTS node")
    return values


def encode(source):
    values = properties(source)
    profile = bytearray(MAGIC)
    for node, fields in FIELDS.items():
        for tag, name, encoding in fields:
            key = (node, name)
            raw = values.pop(key, None)
            try:
                if raw is None:
                    raise ValueError("missing property")
                if encoding.endswith("s") and re.fullmatch(r'"[A-Za-z]+"', raw):
                    text = raw[1:-1].encode("ascii")
                    if len(text) != struct.calcsize("<" + encoding):
                        raise ValueError("wrong string length")
                    data = struct.pack("<" + encoding, text)
                elif not encoding.endswith("s") and raw.startswith("<") and raw.endswith(">"):
                    data = struct.pack("<" + encoding, *(int(value, 0) for value in raw[1:-1].split()))
                else:
                    raise ValueError("expected a string or an array of numeric cells")
            except (ValueError, struct.error) as error:
                raise ValueError(f"{node}/{name}: {error}") from error
            profile.extend(struct.pack("<HH", tag, len(data)))
            profile.extend(data)
    if values:
        node, name = next(iter(values))
        raise ValueError(f"Unsupported property {node}/{name}")
    if len(profile) + 4 > PROFILE_SIZE:
        raise ValueError("RF profile does not fit in the 2 KiB slot")
    return profile.ljust(PROFILE_SIZE, b"\0")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dts", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        args.output.write_bytes(encode(args.dts.read_text(encoding="utf-8")))
    except (OSError, ValueError) as error:
        parser.exit(1, f"{args.dts}: {error}\n")


if __name__ == "__main__":
    main()
