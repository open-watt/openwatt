# NiceMCU BW05S

Run `make BOARD=nicemcu-bw05s CONFIG=release` from the repository root with the
pinned uRT submodule, LDC, arm-none-eabi GCC and picolibc installed. The radio is
built from Beken's IDK, which is not part of this repository. Fetch it once with
`sh third_party/urt/tools/fetch_beken_idk.sh third_party/urt/.bk-idk/bk7239n bk7239n`.

The build produces `bin/bk7239n_nicemcu-bw05s_release/app.bin`, ready for flash
offset 0x11000: it already carries the CRC the flash controller checks behind
every 32 bytes.

OpenWatt replaces the factory application and keeps the factory bootloader.

The build also produces `openwatt.rbl`, an image for updates over the network. That
step needs `ltchiptool==4.14.4` from pip.

The light marked P18 is the status light, dimmed by PWM.

## Radio

One radio serves Wi-Fi on 2.4 and 5 GHz, one channel at a time, Bluetooth LE and
802.15.4. A station, an access point and Bluetooth can run together, and 802.15.4
runs beside a station and Bluetooth. They take turns, so frames that arrive during
another's turn have to be repeated by their sender, and Wi-Fi answers more slowly.
Networks are open or WPA2 with a password of 8 to 63 characters. WPA3 is not
supported.

802.15.4 hears nothing while the board runs an access point or `monitor` is on. It
also hears nothing after a station joins, until Wi-Fi sleeps between its own frames.
The board asks Wi-Fi to sleep when the station sends its first packet from an IPv4 or
routable IPv6 address, or after 15 seconds if it sends none, and 802.15.4 hears frames
again shortly afterwards. Getting an address is not enough by itself. An IPv6
link-local address does not count, but an IPv4 one does.

- `channel` selects the band for the access point: 1 to 13 on 2.4 GHz, 36 to 48
  and 149 to 165 on 5 GHz. With 0 the access point uses the radio's current
  channel, or 1 if it has none, or 36 with `band=5ghz`. A station that has joined
  a network always decides the channel.
- The station also finds networks on channels 52 to 64.
- When the station joins a network on another channel, the access point moves
  there and its clients have to reconnect. On channels 52 to 64 only the
  station can operate. The access point stops with a warning and cannot
  start until the station leaves or moves to a supported channel.
- The access point serves up to four clients.
- Without a station, the radio can run two access points on one channel. They
  share the four clients.
- The access point accepts a station with `four-address` set, without a setting of
  its own.
- The 802.15.4 radio uses the calibrated power for each channel. You cannot
  adjust `tx-power` on `/interface/wpan`.
- `monitor` captures raw frames, alone on `channel` or beside a station or access
  point on the network's channel. During a scan it follows the radio, and each frame
  carries the channel it was heard on. On 5 GHz, capture is tested only beside an
  access point.
- `country` is not supported, and a radio with `tx-power` set does not start.

## Flash layout and recovery

Before writing, read all 4 MiB twice with the serial loader, compare the dumps
byte for byte and save a copy off the board. These offsets describe the tested
board only.

| Range | Contents |
| --- | --- |
| 0x000000 to 0x011000 | Factory bootloader. Never write it: the loader depends on it. |
| 0x011000 to 0x1dc000 | Application |
| 0x1dc000 to 0x253000 | Unused. The bootloader erases it with every update. |
| 0x253000 to 0x37c000 | Update slot, 1188 KiB |
| 0x37c000 to 0x3fc000 | OpenWatt's littlefs, 512 KiB |
| 0x3fc000 to 0x400000 | Factory settings, unused by OpenWatt |

The factory does not write-protect this flash. OpenWatt writes only to its update
slot and littlefs, but a loader can reach the bootloader, so check its offsets.

## Updates

Network updates need `FEATURES=switch-http`, or a build with the `ota` module, and a
working network interface. Send `openwatt.rbl` to the address set in `/apps/ota`.
OpenWatt checks the package's header and checksum before it reboots, and the factory
bootloader checks them again before it replaces the application. A damaged or incomplete
upload leaves the running version in place.

Install only packages made by this build. Nothing checks the real unpacked size, so a
package made with a false one could overwrite the bootloader, and the board could then
not be recovered over serial.

## Moving from a build with the littlefs at 0x200000

Older builds kept the littlefs at 0x200000 to 0x3c0000. This one does not read it, so
saved settings are lost once, when you first write it over serial.

1. Before that, run `/system/config/export` and keep the output.
2. Write the new build, then run `/system/fs/format` and reboot.
3. Enter the exported commands on the console and save them with `/system/config/save`.

A serial read of the old range is only a recovery copy for going back to an older build.
Never write it while a newer build is installed: it is larger than the new littlefs, and
would overwrite the update slot.

## Console and recovery

The console is UART0, on the USB serial adapter at 115200 baud. A new board
needs `/system/fs/format` once before configuration can be saved.

To go back, write the factory application from the backup to 0x011000. Never use
a whole-chip erase.
