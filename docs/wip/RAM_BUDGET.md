# RAM budget survey

Step 8 of the modular build ([BUILD_MODULES.md](BUILD_MODULES.md) on `ow/build-modules-scope`, epic #919):
measure what RAM each module costs on the RAM-constrained targets, separate tunable buffers from fixed
costs, and decide how the budgets now on `Tiny` should be set. This note is the survey; the knobs it
proposes are step 7 and step 8 work, and it goes away when they land.

## Method

Four release builds of `d918f91e` (master after #1054, urt `5e18538`), built in WSL with each target's default module set:

| target | invocation | compiler | default set | flash / limit | ram |
| --- | --- | --- | --- | ---: | ---: |
| bk7231n | `make PLATFORM=bk7231n CONFIG=release` | ldc 1.43.0 | WiFi, IPv4 with `udp` and `dhcp_server`, `sync` `rdp` `wpan` | 856,193 / 1,083,040 | 67,156 |
| smart-v30 | `make esp-idf-build BOARD=smartevse-v30 CONFIG=release` | ldc 1.42.0 | WiFi, IPv4 and IPv6 with `tcp` and `dhcp_client`, `http_server` `websocket` `api` `ota` `automation` `sync` `rdp` | 1,632,496 / 1,769,472 | 92,664 |
| esp32-c6 | `make esp-idf-build PLATFORM=esp32-c6 CONFIG=release` | ldc 1.43.0 | `full` | 3,069,360 / 3,670,016 | 150,369 |
| bl808 M0 | `make PLATFORM=bl808 CONFIG=release` | ldc 1.43.0 | `full` | 3,332,863 / 4,190,208 | 176,462 |

Flash and ram are binstats' figures. The BL808 image packs D0 (959,895 flash, 72,040 ram).

Static RAM is attributed with `tools/ramreport.py --owners`, which this survey adds. It reads every sized
`.data`/`.bss`/TLS symbol from the linked ELF (the IDF `openwatt.elf` on ESP, not the relocatable
`bin/.../openwatt`), demangles the D module path, and rolls it up to the `modules.mk` key that owns the
source file, taking the file-to-key table from `dmd -run tools/modlint.d --owners`. Each byte of storage is
charged once: aliases and nested symbols at one address count once (nine SDK aliases, 756 bytes, on each ESP
image). What is left over is
`core` (owned by no key), `urt`, `sdk` (not D-mangled) and `d-literals` (LDC's unnamed
`.constarray`/`.dynarrayStorage` blobs). On ESP it also reads the size of each emulated-TLS variable, which
the linker places only as a control block and each thread allocates from the heap on first touch.

```
dmd -run tools/modlint.d --owners > owners.txt
python3 tools/ramreport.py obj/esp32-c6_release/esp-idf/openwatt.elf --objdump riscv32-esp-elf-objdump --owners owners.txt
```

Heap was not measured on hardware. The host is the only measured heap: a Linux x86-64 debug build with the
full module set, idling 12 s on a config, reading `mallinfo2` through `/system/sysinfo`. Everything said
below about target heap is an estimate and is marked as one.

## Static RAM by owner

Bytes in sized symbols. `ram` is binstats' data+bss, which also counts unsized SDK objects, alignment and
(on BL808) the 96 KB `.wifibss` the WiFi blob owns.

| owner | bk7231n | smart-v30 | esp32-c6 | bl808 M0 |
| --- | ---: | ---: | ---: | ---: |
| sdk | 33,115 | 26,070 | 40,718 | 13,724 |
| urt | 8,227 | 19,327 | 28,313 | 35,533 |
| core | 11,923 | 14,164 | 12,336 | 12,349 |
| d-literals | 5,576 | 5,787 | 14,580 | 14,900 |
| every module key together | 570 | 835 | 1,294 | 1,239 |
| emulated TLS, per thread (heap) | - | 4,142 | 4,158 | - |
| binstats `ram` | 67,156 | 92,664 | 150,369 | 176,462 |

**Little static RAM is attributed directly to a key.** The largest is `ip_stack` at 420 bytes (its module
state); every other key is a module-state struct or a couple of pointers. That is an attribution result,
not a selection delta: static RAM a module causes can sit under `urt` (its drivers: the ESP BLE tables, the
M0 WiFi queues) or `core` (the shared tables every module registers into), and these single default images
cannot say how much of that leaves with the module. Only a matched build with and without the module can.

### The largest globals

| global | bytes | targets | owner in fact | kind |
| --- | ---: | --- | --- | --- |
| `.constarray` / `.dynarrayStorage` | 5,576 to 14,900 | all | element and profile descriptor tables | **fixed, fixable**: mutable `.data`, RAM *and* flash |
| `urt.driver.bl808_m0.wifi._wifi_rx_queue` | 12,192 | M0 | `wifi_radio` | tunable depth |
| `urt.driver.esp32.idf_log._queue` | 8,712 | ESP | core (IDF log capture) | tunable depth (32 chunks) |
| `urt.driver.esp32.wifi._wifi_raw_rx_queue` | 8,200 | ESP | `wifi_radio` (raw frames) | tunable depth |
| `manager.g_bulk_events` | 6,152 | all | core | tunable depth (256 x 24 B) |
| `urt.driver.baremetal.heap._control` | 1,824 / 6,128 | bk / M0 | core (TLSF) | fixed by heap size |
| `urt.driver.esp32.ble._sessions` + `_gatt_queue` + `_notify_queue` + `_scan_queue` | 15,416 | c6 | `ble` | tunable (4 sessions, 16-deep queues) |
| `urt.driver.bl808_m0.wifi_wpa._ap_auth` | 4,344 | M0 | `wifi_ap` | tunable (stations) |
| `urt.mem.temp.tempMem` | 4,096 | all; per thread on ESP | core | tunable (`TempMemSize`) |
| `manager.collection.g_item_tables` | 2,904 | all | core | fixed 66 tables; could be sized by the key count |
| `driver.boards.smartevse.display.g_display` | 2,100 | smart-v30 | board | fixed (framebuffer) |
| `manager.g_priority_events` | 776 | all | core | tunable depth (32) |
| `manager.log.LogModule.module_state` | 504 | all | core | fixed |
| SDK WiFi tables (`rx_payload_desc` 9,316, `scanu_env`, `vif_info_tab`, `sta_info_tab`, `g_cnxMgr` ...) | most of `sdk` | all | vendor blob | fixed |

The `d-literals` line is the one surprise. They are mutable array literals (the readable ones are element
descriptor tables: `current`, `voltage`, `Make`, `Model`, circuit and meter types) that LDC places in
`.data` because the slices that hold them are not `immutable`. On ESP and BK that is RAM spent on
constants, and the initialiser is stored in flash as well. Pairs of identical size (`.constarray.N` with a
`.dynarrayStorage.M`) suggest some are also copied. Code references only part of them directly; the
rest hang off other data, so naming every owner needs compiler-side help.

## Heap

### Capacity

| target | heap the allocator owns | what else lives in it |
| --- | --- | --- |
| bk7231n | 173,872 B: DTCM 40,048 + SRAM 133,824 (linker symbols, measured) | Beken WiFi and supplicant buffers (`c_heap_flags` = SRAM) |
| smart-v30 | ESP32 internal DRAM less IDF statics: roughly 200 KB before WiFi starts (*estimate*) | IDF WiFi RX/TX buffers, mbedtls during a TLS handshake |
| esp32-c6 | 512 KB HP SRAM less IRAM code and statics: roughly 250 KB (*estimate*) | IDF WiFi, BLE and 802.15.4 controllers |
| bl808 M0 | PSRAM 975,520 B (measured) + OCRAM 24,464 B (measured) | OCRAM: DMA and `MemFlags.fast`; it ran at 20 of 21 KB with two telnet sessions (TODO.md, Bouffalo) |

M0 is not heap-constrained: it has a megabyte of PSRAM. Its constraint is the 24 KB of fast OCRAM, which
already runs near full; its budget is an OCRAM budget, not a total.

### Per-module heap (host, measured; 64-bit)

| config | heap in use at idle |
| --- | ---: |
| empty config, full module set | 86 KB |
| + HTTP server, API, sync websocket server, OTA, MQTT client on a TCP stream | 101 KB (+15 KB) |

The 86 KB baseline is what registering every module costs before any object exists: the console command
tree, collection and type registries, the log history (1,024 messages off `Tiny`), string caches and page
pool reserves. An earlier profile (2026-08) put most of it in console construction (`grow_scope`,
`insert_command`). A 32-bit target with pointer-heavy structures should come in at roughly 0.6x: about 50
KB for a full set and 9 KB for that service set (*estimate*). A per-key split of the baseline needs the
allocation profiler, which faults on Linux at this commit (see TODO.md).

### The budgets on `Tiny` today

Every RAM budget behind `Tiny` caps heap growth driven by load; none is a fixed cost.

| site | Tiny | otherwise | bounds |
| --- | ---: | ---: | --- |
| `log.d` delivery queue | 32 | 128 | log messages queued for sinks |
| `log.d` history | 32 max, 0 default | 1,024 | retained log messages |
| `log.d` `LogFollowState` | 64 default, 256 max | 256, 1,024 | `shell` only: lines a follow view keeps |
| `element.d` `sync_store_max_records` | 128 | 1,024 | records per element history |
| `element.d` `text_heap_limit` | 8 KB | 64 KB | text bytes per element bucket |
| `sync/package.d` `max_live_peers` | 4 | 32 | peers a node serves live |
| `sync/peer.d` `reassembly_budget` | 8 KB | 64 KB | per-peer reassembly |
| `ip/pool.d` `PrefixTree` block depth | 8 | 12 | allocation trie block size |
| `mqtt/broker.d` message cache | off | on | retained-message cache (a feature cut, not a budget) |

## Findings

1. **Direct key attribution is small; selection deltas are unmeasured.** At most 1.3 KB of static RAM is
   attributed to keys directly. Driver tables under `urt` are tied to modules (finding 4), and what
   deselecting a module saves needs matched with/without builds of boxed modules.
2. **Static RAM's tunables are queue depths.** `g_bulk_events` (6 KB), the ESP IDF log queue (8.7 KB), the
   raw-WiFi RX queue (8 KB), the M0 WiFi RX queue (12 KB), the ESP BLE session and event queues (15 KB),
   `tempMem` (4 KB, per thread on ESP). Together 20 to 35 KB per target, sized today for the host.
3. **`d-literals` is 6 to 15 KB of RAM spent on constants.** Making the descriptor tables `immutable`
   moves them to flash on every target. On smart-v30 and bk7231n it is the largest D-side static cost.
4. **Driver statics belong to modules but attribute to `urt`.** The ESP BLE tables exist only when `ble` is
   selected, but they are paid in full whether or not a BLE object is created; `wifi_ap`'s auth table
   likewise. Allocating them on first use moves them from static RAM into the owner's heap.
5. **The `Tiny` budgets are bimodal by accident.** Each is a host value and a small value, and no target
   sits in between: SmartEVSE (no PSRAM) gets the same caps as BK7231N, and the C6 and BL808 M0 (not
   `Tiny`) get the host's.
6. **Heap is unmeasured on every target.** `/system/sysinfo` already reports used, peak and largest free per
   pool on ESP and bare metal; no one has recorded it at idle.

## Proposal

**Classes, not numbers.** The `Tiny` budgets are caps on load-driven growth; what they need is the order of
magnitude, and three values per cap is enough. A numeric budget invites per-board tuning no one will do,
and the queue depths in finding 2 need the same classes. Derive `MEM_CLASS` in the platform from the heap
the target actually has, never from `Tiny`:

| class | heap for OpenWatt | targets |
| --- | --- | --- |
| `small` | under 192 KB | bk7231n, bk7231t, smart-v30, stm32f4 |
| `medium` | 192 KB to 2 MB | esp32-c6, esp32-c3/c5/h2, bl808 M0 (by PSRAM; OCRAM separately), rp2350 |
| `large` | over 2 MB | PSRAM ESP32-S3/P4, bl808 D0, Linux, Windows |

Each `Tiny` site and each queue depth gets one value per class. `small` keeps today's `Tiny` values;
`large` keeps today's host values; `medium` takes a value between, for example log history 128, sync live peers 8,
reassembly 16 KB, element records 256, text heap 16 KB, bulk events 128.

**Per-target idle heap budgets** (heap OpenWatt may hold at idle after startup, leaving the rest for the
vendor stack and transients; *estimates* until finding 6 is measured):

| target | heap | vendor at idle (*estimate*) | transient headroom | OpenWatt idle budget |
| --- | ---: | ---: | ---: | ---: |
| bk7231n | 174 KB | 40 KB (Beken WiFi, supplicant) | 40 KB (packet pages, console, a sync burst) | **90 KB** |
| smart-v30 | ~200 KB | 50 KB (IDF WiFi buffers) | 50 KB (a TLS handshake is 35-45 KB on its own) | **100 KB** |
| esp32-c6 | ~250 KB | 70 KB (WiFi, 802.15.4, BLE when used) | 50 KB | **130 KB** |
| bl808 M0 | 975 KB PSRAM + 24 KB OCRAM | n/a | n/a | **600 KB PSRAM; OCRAM held to 16 KB** |

**What the reference products would cost** (OpenWatt heap at idle; the 32-bit scaling of the host
baseline, plus the service delta, plus a per-object allowance; *estimates*):

| product | set | idle heap | against budget |
| --- | --- | ---: | --- |
| BK7231N plug / switch | `wifi` `ip` `dhcp_client` `mqtt` `ha_discovery` `gpio` `http_server` `ota` | 35 to 45 KB | fits 90 KB; `small` caps keep log history and element stores bounded |
| SmartEVSE v3 | `wifi` `ip` `dhcp_*` `http_server` `websocket` `tls` `api` `ota` `rdp` `sync` `modbus` | 50 to 65 KB, plus 35-45 KB transient per TLS handshake | fits 100 KB only if TLS handshakes never overlap a sync burst; the tightest product |
| Inverter dongle (esp32-c3 class) | `wifi` `ip` `dhcp_client` `dns` `ntp` `modbus` `sunspec` `goodwe` `mqtt` `tls` `http_server` `api` `ota` `rdp` `sync` | 55 to 70 KB, plus TLS transient | fits a `medium` C3; the polling register cache grows with the device list |
| BL808 M0 network node | `wifi` `ip` `dhcp_*` `http_server` `api` `ota` `telnet` `pcap` `sync` | 60 to 80 KB in PSRAM | fits; the OCRAM budget is the risk (20 of 21 KB measured) |
| ESP32-C6 Zigbee + WiFi | `wpan` `zigbee` `wifi` `ip` `dhcp_client` `http_server` `websocket` `api` `ota` `sync` `mqtt` | 70 to 100 KB; Zigbee node table grows with the network | fits 130 KB to around 50 nodes (*estimate*) |
| ESP32-H2 RCP | `wpan` `spinel` `sync`, no `shell` | under 30 KB | not constrained |

## Scope this sets for step 8

1. Measure finding 6 first: record `/system/sysinfo` at idle and after a minute of traffic on bk7231n,
   smart-v30 and esp32-c6, each running its product config. Replace the estimates above with the numbers.
2. Introduce `MEM_CLASS` from the platform (and `board.mk` for PSRAM), and move the nine `Tiny` budget sites
   onto it. Accept: `host` and `pi` identical; bk7231n and smart-v30 identical; C6 changes only by the
   `medium` values.
3. Put the queue depths in finding 2 on `MEM_CLASS`. Accept: `small` targets lose 15 KB or more of `.bss`.
4. Make the descriptor tables `immutable` (finding 3). Accept: `d-literals` near zero on every target;
   flash unchanged or smaller.
5. Allocate driver tables on first use where a module may be selected but unused (finding 4).
6. As modules are boxed, measure static RAM in matched builds with and without each module on the two
   size canaries, to replace finding 1's attribution with selection deltas.
