# NiceMCU 8720 V1

Run `make BOARD=nicemcu-8720-v1 CONFIG=release` from the repository root with
the pinned uRT submodule, LDC, arm-none-eabi GCC and picolibc installed.
Wi-Fi and Bluetooth link Realtek's driver, which is not part of this repository.
Fetch it once with `sh third_party/urt/tools/fetch_ameba_sdk.sh third_party/urt/.ameba-sdk`,
or add `AMEBA_WLAN=0` to build without a radio.
The build produces `bin/rtl8720_nicemcu-8720-v1_release/km4_image2.bin`.
This is the KM4 application component. It requires compatible AmebaD bootloaders
and a running KM0 with the factory flash IPC handler.

## Radio

One radio serves Wi-Fi on 2.4 GHz and 5 GHz, one channel at a time, and Bluetooth
LE. A station, an access point and Bluetooth can run together. Networks are open
or WPA2 with a password of 8 to 63 characters. WPA3 is not supported.

- `band` limits which networks the station may join. With `any` it may use both.
- `channel` accepts 1 to 13, for the access point or monitoring.
- The access point works on 2.4 GHz only and always shares the station's channel.
  Beside an access point the station joins 2.4 GHz networks only, even if it was
  already on 5 GHz. With `band=5ghz` an access point does not start.
- When the station joins a network on another channel, the access point moves
  there and its clients may have to reconnect.
- Wi-Fi scans, `country` and a station's `bssid-filter` are not supported. A radio
  with `tx-power` set does not start, nor an access point with `max-clients`
  other than the default.
- Without a region programmed in the chip, 5 GHz is used only where a network is
  already heard.
- A station or access point whose `secret` is missing, has no password or is not
  enabled for the `wifi` service does not start.

## Flash layout and recovery

Before writing, read all 4 MiB twice with the AmebaD serial loader. Compare the
dumps byte for byte, save a copy off the board and confirm loader re-entry.
Verify the boot addresses, component headers and active slot against that backup.
Stop if the layout differs. These offsets describe the tested board only.

| Component | First slot | Second slot |
| --- | --- | --- |
| KM0 image2 start | 0x006000 | 0x206000 |
| KM4 start | 0x01d000 | 0x21d000 |
| Factory KM4 end (exclusive) | 0x108000 | 0x308000 |

OpenWatt mounts littlefs on the top 64 KiB of flash, 0x3f0000 to 0x400000, and
writes nothing else. A new board needs `/system/fs/format` once before
configuration can be saved. The sectors at 0x200000 and 0x201000 hold the factory AT
firmware's settings. They are not used, but keep them with the rest of the dump.

The board limits the **padded** component to 1,912,832 bytes, the room from the
second KM4 start to the filesystem. The factory image ends sooner, and the flash
after it was blank on the tested board, so check that in your dump. On that board
only the second KM4 range was updated. Preserve KM0, the first slot, bootloaders
and all other sectors, including calibration and settings. Compare a full readback
against the backup with the component overlaid. For recovery, enter the serial
loader and restore the changed KM4 sectors from the verified dump, then repeat
the full comparison before rebooting. Never use a whole-chip erase.

## Upgrading from a hashed flash UID

A provisioned factory Wi-Fi address still takes precedence. Without one, the
board now uses the eight flash UID bytes directly as an unsigned 64-bit node ID,
most-significant byte first. Upgrading from a build that hashed the flash UID
changes the node ID once. The default hostname also changes because the
suffix in `openwatt-xxxx` uses the low 16 bits of that ID. A hostname set in
`startup.conf` still overrides the default.

Keep the existing filesystem intact. After boot, check external peer and
device references for the old node ID or default hostname and update them
to use the new values.
