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

- `board.mk`, required. It declares `BOARD_PLATFORM`, `BOARD_FLASH_SIZE`, and
  `BOARD_PSRAM_SIZE`. Product defaults such as `FEATURES`, `HEADLESS` and
  `TINY` also belong here. Use `?=` for values users may override. The board's
  own D version idents go in `BOARD_VERSIONS` (comma-separated), never
  `VERSIONS`: a caller's `VERSIONS` on the command line would silently replace
  them.
  A board that wires a PHY to an Espressif EMAC sets `USE_ETHERNET := 1`; the
  driver is never built otherwise, since the MAC alone is not a port.
  A board on a part whose clock is configured rather than fixed (MT7621) sets
  `BOARD_CPU_HZ`, so timekeeping reads the counter directly instead of scaling
  a clock measured at boot; boot reports a board value the part disagrees with.
  An embedded board with an SFP cage sets `SFP ?= 1`; the cage and
  `/interface/sfp` are not built for embedded targets otherwise.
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

Build with `make BOARD=<name> CONFIG=release`. For ESP-IDF builds, use
`make esp-idf-build BOARD=<name> CONFIG=release`. Release images are in
`bin/<platform>_<board>_release/`. On MikroTik boards, serve the `kernel` file for RAM netboot.

A board profile’s `system.conf` configures its peripherals. Its `default.conf` sets up
network access and services for first boot.

| Board | `BOARD=` | Platform | Flash | PSRAM |
| --- | --- | --- | ---: | ---: |
| **Appliances** | | | | |
| SmartEVSE v3.0 | `smartevse-v30` | `esp32` | 4 MB | none |
| **Routers** | | | | |
| MikroTik hEX S (RB760iGS) | `rb760igs` | `mt7621` | 16 MB | none |
| MikroTik hAP ac² | `hap-ac2` | `ipq4018` | 16 MB | none |
| MikroTik hAP ax² | `hap-ax2` | `ipq6010` | 128 MB | none |
| **Industrial boards** | | | | |
| Waveshare ESP32-S3-RS485-CAN | `waveshare-esp32-s3-rs485-can` | `esp32-s3` | 16 MB | 8 MB |
| JZ-F407VET6 | `jz-f407vet6` | `stm32f4` | 512 KB | none |
| **Development boards** | | | | |
| SparkleIoT XH-WB3S | `xh-wb3s` | `bk7238` | 2 MB | none |
| [NiceMCU WB5E](../platforms/bk7258/boards/nicemcu-wb5e/README.md#flash-layout-and-recovery) | `nicemcu-wb5e` | `bk7258` | 8 MB | none |
| [NiceMCU BW05S](../platforms/bk7239n/boards/nicemcu-bw05s/README.md#flash-layout-and-recovery) | `nicemcu-bw05s` | `bk7239n` | 4 MB | none |
| ESP32-S31-Function-CoreBoard-1 | `esp32-s31-function-coreboard-1` | `esp32-s31` | 16 MB | 16 MB |
| Wireless-Tag WT99P4C5-S1 | `wt99p4c5-s1` | `esp32-p4` | 16 MB | 32 MB |
| mcudev DevEBox STM32H7XX_M | `devebox-h7xx-m` | `stm32h7` | 2 MB | none |

- **SmartEVSE v3.0**: Follow the [installation and stock firmware recovery guide](../platforms/esp32/boards/smartevse-v30/MIGRATION.md).
- **Waveshare ESP32-S3-RS485-CAN**: Connect to the `OpenWatt-Waveshare` setup network with password `openwatt-setup` for console access over Telnet.
- **Wireless-Tag WT99P4C5-S1**: Use Ethernet with DHCP or the serial console on `USB_UART`. Wireless networking is unavailable.
- **XH-WB3S** uses the onboard USB serial adapter at 115200 8N1. Install `ltchiptool==4.14.4` and run `make BOARD=xh-wb3s CONFIG=release`. Flash `openwatt.bin` at physical offset `0x11000` over UART. It includes the CRC16 after every 32 bytes that the loader requires. The default serial build (`FEATURES=switch`) produces `openwatt.rbl` for staging with the stock loader. It has no network upload service. Network updates require the HTTP OTA app (`FEATURES=switch-http` or an explicit `ota` module selection) and a working network interface. Only direct staging and loader installation have been tested on this board. Preserve the loader and all sectors from `0x132000` during UART flashing. The loader declares a 696 KiB download area. OpenWatt limits OTA to 632 KiB and reserves the last 64 KiB for LittleFS (`0x1D0000` to `0x1DFFFF`). On a new board, back up the full flash and confirm this region is unused before running `/system/fs/format` once and rebooting. Factory data starts at `0x1E0000`.
  - The default build uses the serial console. Radio support is opt-in. Wi-Fi and BLE have passed startup checks only on this board. Discovery, association, data transfer and reconnection with a peer remain unverified. The BLE host supports discovery and unpaired GATT. It does not support pairing or bonding. Use only SDKs you have permission to use. The build checks the pinned library hashes with `sha256sum`.
  - Run `python3 tools/fetch_bk7238.py` from the repository root and pass the printed SDK path to make. The script caches each pinned revision under `../bk7238-sdk` and checks the source and library hashes on every invocation. Use a clean output directory after changing SDKs.
  - To add Wi-Fi, set `BK7238_RADIO=1` and point `BK7238_SDK` at `beken378` in `Sparkleiot/matter_bk7238_lighting_sdk` revision `9716c8b5f18c2cc9f3730bf34eaf5fdc864d0d97`. Materialize the LFS archives listed in `platforms/bk7231/bk7238.mk`. Select `wifi_sta` and `wifi_ap` with the desired network modules. The AP currently supports one WPA2 client.
  - For Bluetooth LE, add `--ble` to the SDK fetch command. Also set `BK7238_BLE=1`, select `ble` and point `BK7238_BLE_SDK` at `ql_kernel/prebuilds` in `2019LuckyLiu/bk7238_quectel_sdk` revision `d266bb9ab06b5d5f9160d84bb6059dc20e465a65`. Its controller provides H4 over memory. The UART stays available to the console. The pinned controller determines the exchange memory layout and the four heap sizes in `bk7231/ble.d`. Recheck both before changing archives.
  - Use a clean output directory when changing SDKs. The full `switch-ip` selection with BLE exceeds the application partition.
  - The reduced dual-radio release with `MODULES="serial shell fs_littlefs ble wifi_sta wifi_ap ip_stack inet dhcp_client"` fits the application partition. Stock OTA fit depends on the build. The Windows build with Arm GCC 13.2.1 produced a 639,424-byte update with 7,744 bytes free. An earlier Linux build produced 651,008 bytes, exceeding the 647,168-byte limit by 3,840 bytes. Keep the LittleFS reservation intact. Check the packed size of each build before planning an update.
- **DevEBox STM32H7XX_M**: Hold K1 through reset or run `/system/reboot bootloader=1`, then flash over USB with `make BOARD=devebox-h7xx-m CONFIG=release stm32-flash`. Use the USART1 console on PA9/PA10.
- **JZ-F407VET6**: The current image exceeds the available flash.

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
