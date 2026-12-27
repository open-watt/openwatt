# RP2-02

Use this profile for the RP2040 board with a 12 MHz crystal and 4 MiB
of external flash. It runs core 0 at 125 MHz with a 32 KiB stack in
264 KiB of SRAM. Leave core 1 parked. Interrupt masking protects atomic
operations and flash access on core 0 only.

The CI firmware package contains the raw `fw.bin` image. For BOOTSEL drag and
drop, install `picotool` on PATH and build locally to generate `fw.uf2`.

```sh
make BOARD=rp2-02 CONFIG=release
```

Back up the entire flash in BOOTSEL with `picotool save -a original.bin`
before installing firmware. Check the backup against a second read.
Copy `bin/rp2040_rp2-02_release/fw.uf2` to RPI-RP2 or use
`picotool load -v bin/rp2040_rp2-02_release/fw.uf2` followed by
`picotool reboot`. Hold BOOTSEL while connecting USB to return to
the ROM loader.

Use a 3.3 V UART adapter at 115200 8N1. Connect GP0 (TX) to adapter RX,
GP1 (RX) to adapter TX and join grounds. Press Ctrl-C to leave the log
stream and run `/system/sysinfo`. USB is used for recovery only. The
node ID is the flash chip's 64-bit ID and changes with the flash chip.
The board has no hardware random source exposed to OpenWatt.

The board reserves the last 64 KiB (offset 0x3F0000) for LittleFS.
Check `/system/fs/info` first. To initialize blank storage, run
`/system/fs/format` and wait for completion. Formatting erases the
entire filesystem. Use `/system/config/save` to save a revision.

UART1 uses GP8 (TX) and GP9 (RX). Both UARTs use FIFO threshold and
receive timeout interrupts. Hardware PWM has eight slices. The two
channels in a slice share a period and divider. GPIOs 16 through 29
repeat the PWM routing of 0 through 13. Check which pins your board
exposes before assigning channels.

A high or low GPIO interrupt fires once if the input is already asserted
when the callback attaches, then once per new assertion. A held level
does not prevent other callbacks or foreground work from running.

For a minimal console without a filesystem use
`make PLATFORM=rp2040 CONFIG=release MODULES="serial shell"`.
