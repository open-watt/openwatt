# BK7231N and BK7231T

Build for the switch tier with `make PLATFORM=bk7231n` or `bk7231t`.

## BK7231N radio

Run `python tools/fetch_beken_radio.py` once before building.

- An access point serves up to two clients, or one while the radio also runs a station. With a station, it starts once
  the station has connected and uses its channel.
- Without a station, the radio can run two access points on one channel. They share the two clients.
- The access point accepts a station with `four-address` set, without a setting of its own.
- The default configuration starts an open `OpenWatt-BK9231N` network at `192.168.4.1` with DHCP.
- `WITH=ble` adds Bluetooth LE. It only scans.

## BK7231N updates

An update can be up to 664 KiB. A board running a release that stopped at 632 KiB refuses a larger one and keeps its
firmware. Flash it over serial, or first install a build of this or a later release that fits in 632 KiB.
