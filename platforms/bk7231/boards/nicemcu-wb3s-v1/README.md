# NiceMCU WB3S V1

The board carries a BK7238 on a SparkleIoT XH-WB3S module.

Run `make BOARD=nicemcu-wb3s-v1 CONFIG=release` from the repository root. The console is
on the board's USB serial adapter at 115200 baud.

The red and green light on P24 and P26 is the status light.

## Wi-Fi and Bluetooth

The default build leaves the radio out. For Wi-Fi, run
`python tools/fetch_beken_radio.py`, then build with `BK7238_RADIO=1` and the
path it prints.

For Wi-Fi and Bluetooth LE, run the script with `--ble` and pass both paths it
prints:

```sh
make BOARD=nicemcu-wb3s-v1 CONFIG=release BK7238_RADIO=1 BK7238_BLE=1 WITH=dhcp_server \
    MODULES="serial shell gpio ble ip_stack inet udp wifi_sta wifi_ap dhcp_client" ...
```

The default modules with `ble` added do not fit the update slot.

## Installing over serial

Back up the full flash first. With `ltchiptool==4.14.4`, write `openwatt.bin` at
physical offset 0x11000. It already carries the CRC that the loader requires
after every 32 bytes. Do not write to the loader or to anything from 0x132000 up.

## Updates

The build also produces `openwatt.rbl`, which the stock loader installs from the
update slot. The default build is serial only and has no network upload service.
Network updates need `FEATURES=switch-http`, or a build with the `ota` module,
and a working network interface. Only staging the file directly and installing it
with the loader have been tested on this board.

## Flash layout

| Range | Contents |
| --- | --- |
| 0x000000 to 0x011000 | Factory bootloader. Never write it. |
| 0x011000 to 0x132000 | Application |
| 0x132000 to 0x1d0000 | Update slot, 632 KiB |
| 0x1d0000 to 0x1e0000 | OpenWatt's littlefs |
| 0x1e0000 to 0x200000 | Factory data |

The loader itself treats 0x132000 to 0x1e0000 as one 696 KiB update slot, so
OpenWatt refuses larger updates to protect its filesystem. On a new board, check
in the backup that the littlefs range is unused. Then run `/system/fs/format`
once and reboot.
