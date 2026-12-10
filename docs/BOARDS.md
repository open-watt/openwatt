# Board build profiles

`PLATFORM` selects a chip family, architecture, toolchain, and peripheral
capabilities. `BOARD` selects populated hardware and product policy.

When `BOARD` is omitted, each embedded platform uses a reference development
configuration. This makes `make PLATFORM=...` useful for development
without pretending that every product using the same chip has the reference
board's flash or external RAM.

When `BOARD` is present, its `board.mk` supplies the default platform. A
command-line `PLATFORM` still wins:

```text
make BOARD=smartevse-v30
make BOARD=smartevse-v30 PLATFORM=esp32
```

## Board directory

A board lives at `platforms/<family>/boards/<name>/` and contains:

- `board.mk`, required. It declares `BOARD_FLASH_SIZE` and `BOARD_PSRAM_SIZE`,
  and `BOARD_PLATFORM` only where the family folder holds several chips
  (`stm32`); otherwise the folder is the platform. The family's `platform.mk`
  is read before `board.mk` and must not depend on the chip, so
  `PLATFORM_MODULES` arrives as the family's driver list, and the board edits
  it to what it wires (`PLATFORM_MODULES += sfp`,
  `PLATFORM_MODULES := $(filter-out i2c gpio ble littlefs,$(PLATFORM_MODULES)) smartevse spiffs`);
  the list names the filesystem backend too, so a board swaps it the same way;
  the board's own circuitry is a driver module in `modules.mk`, whose
  drivers are deal-breakers (`smartevse` takes `spi!`), so it drops out when
  the board removes them, and `WITH` puts them back. Where urt has no EC
  crypto backend (no mbedTLS, not Windows) the build leaves out `ecdsa`, and
  with it `tls`, unless `WITH` asks for it. The board
  names its application in `APP_MODULES` (`node ip ipv6 dhcp_client web` on
  smartevse-v30); without one it takes the platform's, `full` on most.
  `MODULES` on the command line replaces the application list, and `WITH`
  and `WITHOUT` adjust the set. Product defaults such as `TINY` also belong here. Use `?=` for
  values users may override. The board's
  own D version idents go in `BOARD_VERSIONS` (comma-separated), never
  `VERSIONS`: a caller's `VERSIONS` on the command line would silently replace
  them.
  A board that wires a PHY to an Espressif EMAC sets `USE_ETHERNET := 1` and
  adds `ethernet` to its list; the MAC alone is not a port.
  A board on a part whose clock is configured rather than fixed (MT7621) sets
  `BOARD_CPU_HZ`, so timekeeping reads the counter directly instead of scaling
  a clock measured at boot; boot reports a board value the part disagrees with.
- `system.conf`, required. It replaces the platform's baked-in startup script.
- `sdkconfig.defaults`, required for Espressif boards. ESP-IDF applies it after
  the platform defaults, so board values override the reference development
  board.
- `partitions.csv`, optional. If present, the board's `sdkconfig.defaults`
  selects it with a project-relative path such as
  `boards/example/partitions.csv`.

`BOARD_FLASH_SIZE` and `BOARD_PSRAM_SIZE` are the canonical hardware limits
visible to the Make build. The vendor configuration must express the same
limits. For ESP-IDF this means the flash-size and PSRAM settings in the board
`sdkconfig.defaults`, plus a partition table which does not exceed the fitted
flash.

ESP-IDF output and generated `sdkconfig` files live below the board-specific
OpenWatt object directory. Building two boards therefore cannot reuse one
another's generated configuration.

Bluetooth follows the `ble` module: a build that compiles it also applies
`platforms/esp32-common/sdkconfig.ble.defaults`, and the platform and board
defaults leave `CONFIG_BT_ENABLED` alone. A build regenerates its `sdkconfig`
when the list of defaults files it applies changes.

## ESP unit-test builds

`CONFIG=unittest` loads an optional platform `sdkconfig.unittest.defaults` before
board and coredump overrides. C5 and H2 use larger single-app test layouts with
the same data-partition offsets and sizes as their normal layouts. Flash the
complete test image and partition table with
`make esp-flash PLATFORM=esp32-c5 CONFIG=unittest`; app-only OTA does not install
the test layout. Regenerate an existing build's `sdkconfig` when changing defaults.
Filesystem tests still require formatted storage; remaining embedded test limits
are tracked in TODO.md.

## ESP core-dump builds

`COREDUMP=1` is an opt-in diagnostic feature for ESP32-S3, S31, C5 and C6. It selects
the platform's coredump partition table, reserving 512 KiB of flash, and places
the result in a separate `*_coredump` build directory:

```bash
make esp-idf-build PLATFORM=esp32-s3 CONFIG=debug COREDUMP=1
```

Use this only for a board compatible with that partition layout, and flash the
partition table together with the coredump-enabled image. The normal
`COREDUMP=0` build keeps the full storage partition.
CI builds the Waveshare ESP32-S3-RS485-CAN with `COREDUMP=1` to match the
deployed core-dump partition layout.

## Supported boards

Board profiles in the tree. Build with `make esp-idf-build BOARD=<name> CONFIG=release`; the
output lands in `bin/<platform>_<board>_<config>/`. Each board's `system.conf` wires its
peripherals and its `default.conf` brings up the HTTP API, sync, OTA and file server, so a fresh
unit is reachable before it has any credentials. Boards with a radio also open a setup access
point; a board without one is reachable over its console until a `startup.conf` gives it a
network.

| Board | `BOARD=` | Platform | Flash | PSRAM |
| --- | --- | --- | ---: | ---: |
| SmartEVSE v3.0 | `smartevse-v30` | `esp32` | 4 MB | none |
| Waveshare ESP32-S3-RS485-CAN | `waveshare-esp32-s3-rs485-can` | `esp32-s3` | 16 MB | 8 MB |
| ESP32-S31-Function-CoreBoard-1 | `esp32-s31-function-coreboard-1` | `esp32-s31` | 16 MB | 16 MB |
| Wireless-Tag WT99P4C5-S1 | `wt99p4c5-s1` | `esp32-p4` | 16 MB | 32 MB |
| mcudev DevEBox STM32H7XX_M | `devebox-h7xx-m` | `stm32h7` | 2 MB | none |
| JZ-F407VET6 | `jz-f407vet6` | `stm32f4` | 512 KB | none |

**ESP32-S31-Function-CoreBoard-1** enables the fitted 16 MB octal PSRAM at 200 MHz.
Its setup AP is at `192.168.4.1`. The RJ45 is `eth1`, a Motorcomm YT8531 on RGMII (`phy=yt8531`), built but not yet run.
Espressif documents its fitted memory on the [S31 board page](https://esp32-s31.espressif.com/en).

**SmartEVSE v3.0** replaces the stock SmartEVSE firmware in place. The build is `switch-http`,
headless and tiny, with Modbus, the HTTP client and the file server compiled out, and the
`SmartEVSE` version set selects the EVSE hardware driver (`/driver/boards/smartevse`), its
binding, the front panel, and RS485 on UART1. The image is app-only: it retains the stock partition
table, NVS and SPIFFS, is uploaded through the stock web interface's `/update` page, and the open
`OpenWatt-SmartEVSE` access point accepts a stock `firmware.bin` back through `/ota` to return the
unit. The full procedure is in
[platforms/esp32/boards/smartevse-v30/MIGRATION.md](../platforms/esp32/boards/smartevse-v30/MIGRATION.md).

**Waveshare ESP32-S3-RS485-CAN** is the reference industrial gateway board: RS485 on UART1, CAN
through the TWAI controller, a PCF85063 RTC on I2C that seeds system time at boot (`startup.conf`
waits on `object:rtc?state=online` before proceeding), the USB-serial console, LittleFS storage,
and WiFi running access point and station concurrently alongside BLE scanning. Its setup access
point is WPA2 (`OpenWatt-Waveshare`, password `openwatt-setup`) and it also opens a telnet
console.

The STM32 boards build with `make BOARD=<name> CONFIG=release` and flash over the ROM's USB DFU
with `make BOARD=<name> CONFIG=release stm32-flash`. They bring up only a console on USART1
(PA9/PA10); no network yet.

**mcudev DevEBox STM32H7XX_M** carries an STM32H743VIT6 with a 25 MHz crystal. It has no BOOT
button, so K1 (PE3) held through reset enters the ROM bootloader, as does
`/system/reboot bootloader=1` from a running image.

**JZ-F407VET6** is a Chinese industrial board (RS232, RS485, two CAN ports, RMII Ethernet)
carrying a Geehy APM32F407VET6, which builds as `stm32f4`. Its image does not fit yet: the
`switch` build is about 70 KB over the 512 KB flash. DFU is through the BOOT0 jumper.

**Wireless-Tag WT99P4C5-S1** is a WT0132P4-A1 module (ESP32-P4 N16R32, 16 MB flash and 32 MB HEX
PSRAM) on a carrier with a 10/100 Ethernet port, an ESP32-C5-WROOM-1 for Wi-Fi 6, BLE and
802.15.4, RS485, an SD slot and MIPI DSI/CSI connectors. `BOARD=` matters more than usual here:
it selects `esp32-p4`, and an `esp32-p4x` image will not boot this one. The console is
UART0 out of the USB-C marked USB_UART. The RJ45 is `eth1`, an IP101GRI on the EMAC, and takes an
address by DHCP out of the box. **The C5 has no driver yet**, so the wire is the only network; its
SDIO pin map is recorded in `system.conf`.

## Espressif reference profiles

| Platform | Reference development board | Flash | PSRAM |
| --- | --- | ---: | ---: |
| `esp32` | ESP32-DevKitC V4 with ESP32-WROOM-32E | 4 MB | none |
| `esp32-s2` | ESP32-S2-DevKitC-1-N8R2 | 8 MB | 2 MB |
| `esp32-s3` | ESP32-S3-DevKitC-1-N16R8 | 16 MB | 8 MB |
| `esp32-s31` | Generic S31 development configuration | 16 MB | none |
| `esp32-c2` | ESP8684-DevKitC-02, 4 MB variant | 4 MB | none |
| `esp32-c3` | ESP32-C3-DevKitM-1 | 4 MB | none |
| `esp32-c5` | ESP32-C5-DevKitC-1 with N8R8 module | 8 MB | 8 MB |
| `esp32-c6` | ESP32-C6-DevKitC-1 with 16 MB flash | 16 MB | none |
| `esp32-h2` | ESP32-H2-DevKitM-1-N4 | 4 MB | none |
| `esp32-p4` | WT0132P4-A1 module | 16 MB | 32 MB |
| `esp32-p4x` | ESP32-P4X-Function-EV-Board | 16 MB | 32 MB |

The ESP32-P4 needs two platforms because it is two parts. Revisions below v3.0 and
from v3.0 up have different register maps and different ISA extensions, and ESP-IDF
makes supporting them mutually exclusive. Espressif sells the v3.x part as the ESP32-P4X, so
`esp32-p4` is the original silicon and `esp32-p4x` the v3.x one. Neither image boots the other's silicon, and the
bootloader's minimum-revision field refuses it at flash time rather than at boot.
Read the revision off the part with `esptool chip-id` before choosing.

These are development defaults, not chip capabilities. A production board
must declare its fitted memory even when it happens to match the reference
profile.

The generic S31 configuration assumes 16 MB external flash and no PSRAM. Both
the platform and Function-CoreBoard-1 profiles create the chip's `wifi1` and
`wpan1` radios; set `wpan1`'s channel before using the 802.15.4 radio.

The H2 profile creates the chip's `wpan1` radio the same way; it has no WiFi.

The C5 and C6 layouts use two 3.5 MiB OTA slots, and the H2 two 1.8125 MiB slots with a
256 KiB LittleFS partition at the top of its 4 MB. When migrating from the old
layouts, back up filesystem contents and flash the new partition table and
application together; an app-only OTA cannot update the table. Reformat and
restore the moved filesystem. The NVS, PHY and OTA metadata offsets are unchanged.
