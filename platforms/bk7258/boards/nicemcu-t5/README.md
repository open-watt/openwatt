# NiceMCU T5

The Tuya T5-E1 module uses the BK7258 and 8 MiB of flash. Build with
`make BOARD=nicemcu-t5 CONFIG=release` using the [WB5E toolchain](../nicemcu-wb5e/README.md).
The console uses UART0 over USB at 115200 baud. The status LED pin is unknown.

## Flash layout and recovery

Before writing, read the entire flash twice with the serial loader. Compare
the reads byte for byte and keep a backup for this board.

Write `bin/bk7258_nicemcu-t5_release/app.bin` at 0x11000. It already includes
the flash CRCs. Keep the bootloader below 0x11000 intact and restore the
original flash protection after programming.

The application slot ends at 0x1dc000. OpenWatt reserves 0x600000 up to
0x7c0000 for littlefs. Run `/system/fs/format` once on a new installation
before saving settings. Leave the factory data above this range intact.

To recover, restore the application range from 0x11000 up to 0x1dc000
from this board's backup and verify it by reading it back. Avoid a chip erase.
