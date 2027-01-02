# NiceMCU WB5E

Run `make BOARD=nicemcu-wb5e CONFIG=release` from the repository root with the
pinned uRT submodule, LDC, arm-none-eabi GCC and picolibc installed. The radio is
built from Beken's IDK, which is not part of this repository. Fetch it once with
`sh third_party/urt/tools/fetch_beken_idk.sh third_party/urt/.bk-idk/bk7258 bk7258`.

The build produces `bin/bk7258_nicemcu-wb5e_release/app.bin`, ready for flash
offset 0x11000: it already carries the CRC the flash controller checks behind
every 32 bytes.

The build also produces `openwatt.update`, an image for updates over the network.

OpenWatt replaces the factory application and keeps the factory bootloader. It
runs on the first of the three cores.

## Radio

One radio serves Wi-Fi on 2.4 GHz, one channel at a time, and Bluetooth LE. A
station, an access point and Bluetooth can run together. Networks are open or WPA2
with a password of 8 to 63 characters. WPA3 is not supported.

- `channel` accepts 1 to 13, for the access point. With 0 the access point uses
  the radio's current channel, or 1 if it has none. A station that has joined a
  network always decides the channel.
- When the station joins a network on another channel, the access point moves
  there and its clients have to reconnect.
- The access point serves up to four clients.
- Without a station, the radio can run two access points on one channel. They
  share the four clients.
- The access point accepts a station with `four-address` set, without a setting of
  its own.
- `monitor` captures raw frames, alone on `channel` or beside a station or access
  point on the network's channel. During a scan it follows the radio, and each frame
  carries the channel it was heard on.
- `country` is not supported, and a radio with `tx-power` set does not start.
- No MAC address is assigned to these boards. Each derives a stable, locally
  administered pair from the chip's unique number.

## Flash layout and recovery

Before writing, read all 8 MiB twice with the serial loader, compare the dumps
byte for byte and save a copy off the board. These offsets describe the tested
board only.

| Range | Contents |
| --- | --- |
| 0x000000 to 0x011000 | Factory bootloader. Never write it: the loader depends on it. |
| 0x011000 to 0x1dc000 | Application |
| 0x400000 to 0x5c0000 | Update slot, 1792 KiB |
| 0x5c6000, 0x7ed000 and 0x7ee000 | Factory settings, unused by OpenWatt |
| 0x600000 to 0x7c0000 | OpenWatt's littlefs |
| 0x7cb000 to 0x7cd000 | The bootloader's record of an update to install |

The factory write-protects the lower 4 MiB in the flash's status registers. A
loader has to lift that to write the application, and should put it back.
OpenWatt never unprotects that half, so nothing it does can reach the bootloader or
itself.

## Updates

Network updates need `FEATURES=switch-http`, or a build with the `ota` module, and a
working network interface. Send `openwatt.update` to the address set in `/apps/ota`.
OpenWatt refuses a package with a damaged header before it erases anything, and checks
the rest before it reboots. A damaged or incomplete upload leaves the running version in
place.

Only send packages made by this build. The bootloader checks the unpacked application
after it has replaced the old one, so a faulty package with correct checksums leaves the
board without an application. Recover it with the serial loader.

The bootloader lifts the write protection to install, and then protects the whole flash.
OpenWatt goes back to the factory setting when it next starts.

## Console and recovery

The console is UART0, on the USB serial adapter at 115200 baud. A new board
needs `/system/fs/format` once before configuration can be saved.

To go back, write the factory application from the backup to 0x011000. Never use
a whole-chip erase.
