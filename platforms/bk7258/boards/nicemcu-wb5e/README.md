# NiceMCU WB5E

Run `make BOARD=nicemcu-wb5e CONFIG=release` from the repository root with the
pinned uRT submodule, LDC, arm-none-eabi GCC and picolibc installed. The build
produces `bin/bk7258_nicemcu-wb5e_release/app.bin`, ready for flash offset
0x11000: it already carries the CRC the flash controller checks behind every
32 bytes.

OpenWatt replaces the factory application and keeps the factory bootloader. It
runs on the first of the three cores. The radio is not supported yet.

## Flash layout and recovery

Before writing, read all 8 MiB twice with the serial loader, compare the dumps
byte for byte and save a copy off the board. These offsets describe the tested
board only.

| Range | Contents |
| --- | --- |
| 0x000000 to 0x011000 | Factory bootloader. Never write it: the loader depends on it. |
| 0x011000 to 0x1dc000 | Application |
| 0x5c6000, 0x7ed000 and 0x7ee000 | Factory settings, unused by OpenWatt |
| 0x600000 to 0x7c0000 | OpenWatt's littlefs |

The factory write-protects the lower 4 MiB in the flash's status registers. A
loader has to lift that to write the application, and should put it back.
OpenWatt never lifts it, so nothing it does can reach the bootloader or itself.

The console is UART0, on the USB serial adapter at 115200 baud. A new board
needs `/system/fs/format` once before configuration can be saved.

To go back, write the factory application from the backup to 0x011000. Never use
a whole-chip erase.
