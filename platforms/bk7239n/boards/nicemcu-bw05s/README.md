# NiceMCU BW05S

Run `make BOARD=nicemcu-bw05s CONFIG=release` from the repository root with the
pinned uRT submodule, LDC, arm-none-eabi GCC and picolibc installed. The build
produces `bin/bk7239n_nicemcu-bw05s_release/app.bin`, ready for flash offset
0x11000: it already carries the CRC the flash controller checks behind every
32 bytes.

OpenWatt replaces the factory application and keeps the factory bootloader. The
radio is not supported yet.

The light marked P18 is the status light, dimmed by PWM.

## Flash layout and recovery

Before writing, read all 4 MiB twice with the serial loader, compare the dumps
byte for byte and save a copy off the board. These offsets describe the tested
board only.

| Range | Contents |
| --- | --- |
| 0x000000 to 0x011000 | Factory bootloader. Never write it: the loader depends on it. |
| 0x011000 to 0x1dc000 | Application |
| 0x200000 to 0x3c0000 | OpenWatt's littlefs |
| 0x3fc000 to 0x400000 | Factory settings, unused by OpenWatt |

The factory does not write-protect this flash. OpenWatt writes only to its
littlefs, but a loader can reach the bootloader, so check its offsets.

The console is UART0, on the USB serial adapter at 115200 baud. A new board
needs `/system/fs/format` once before configuration can be saved.

To go back, write the factory application from the backup to 0x011000. Never use
a whole-chip erase.
