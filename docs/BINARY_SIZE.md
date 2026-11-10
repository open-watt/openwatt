# Binary Size Ledger

A loose record of deployed-image size over time, per build configuration. It exists to make
bloat visible before a target stops fitting, not to be precise. Update it opportunistically:
whenever a release build is made for any reason, append a row for that configuration. Never
run a build just to update this file.

Only release builds as they would be deployed belong here. Debug and unittest builds are
never recorded.

## How to measure

Every build prints its footprint from [tools/binstats.d](../tools/binstats.d), a host tool
the Makefile builds with the same compiler, after the link (or after `idf.py` for ESP
targets). A release build also prints a `ledger` line, which
is the row to paste here:

```
=== bin/bk7231n_release/openwatt ===
  text      952,804
  rodata    122,139
  data       10,344
  bss        61,420
  init       10,312 -> 3,408 packed (deflate), 6,904 saved
  image   1,078,400  fw.bin
  flash   1,078,400  of 1,083,040 (99%), 4,640 free
  ram        71,764
  ledger | 2026-09-09 | 62a6417e | ldc 1.43.0 | 1,078,400 | 71,764 | 1,083,040 | |
```

The tool reads the ELF or PE section table directly, so the numbers are the loaded image,
never the file on disk. `flash` is the packaged image when one exists (`fw.bin`,
`openwatt.bin`) and text+rodata+data otherwise; `ram` is data+bss. The limit comes from the
linker's `_image_limit` symbol on urt bare-metal targets and from the smallest app partition
on ESP targets. To measure an existing binary by hand:

```
bin/host/binstats bin/<outdir>/openwatt [--image bin/<outdir>/fw.bin]
```

## Row format

CI tracks bare-metal, ESP-IDF, and shipped host release builds in the
[automated size ledger](https://github.com/open-watt/openwatt/blob/binary-size-ledger/sizes.md).
Every master run adds measurements for its revision. PR summaries show deltas
for embedded targets against the tested merge's base SHA and flag toolchain
differences. Each PR run also uploads a single `binary-size-report` artifact.
The ledger reports the combined BL808 flash image and the measured packed size
of BK7231N even when it exceeds the flash limit. A measured flash overflow fails
the check when the exact baseline fit. An already oversized baseline keeps
reporting sizes and deltas as the image changes.

The target legend lists current flash limits and toolchains. Ledger cells show
remaining flash against the current limit, with negative values for overflow.

Master and release push runs upload Windows x64, Linux x64, and Linux ARM64
release binaries. Each run's artifacts are associated with its Git revision.
Host flash values in the ledger are loaded executable section sizes.
Run `make -j2 release unittest` to build both host configurations locally. CI
defaults to two slots and accepts a job count through `MAKEFLAGS`.
Successful bare-metal builds on those branches also upload their `fw.bin` and
any generated `fw.uf2`.

Each configuration has its own table, keyed by the exact make invocation. Columns:

| column | meaning |
| --- | --- |
| date | ISO date of the build |
| commit | short hash the build was made from |
| compiler | compiler and version, e.g. `ldc 1.42.0` |
| flash | packaged image size in bytes, or text+rodata+data when there is no package |
| ram | static RAM (data + bss) in bytes |
| limit | hard flash limit for the target, or `-` when there is none |
| note | one clause on what moved, if anything notable |

Platforms with a hard limit carry it in every row so the headroom is readable from the last
row alone. Sizes stay in bytes; round in the note if that reads better.

## Configurations

### x86_64 Windows, `make COMPILER=ldc CONFIG=release`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-11-15 | cd7edf82 | ldc 1.43.0 | 3,887,964 | 153,592 | - | master, matched control for #946 |
| 2026-11-15 | ad404872 | ldc 1.43.0 | 3,889,096 | 153,592 | - | comparison only: old #946 1c1d77e8 rebased onto cd7edf82; +1,132 B |
| 2026-11-15 | #946 | ldc 1.43.0 | 3,888,344 | 153,592 | - | validated OWS prefix, shared warning and bucket-array ownership transfer; +380 B, static RAM unchanged |
| 2026-11-18 | cd7edf82 | ldc 1.43.0 | 3,887,964 | 153,592 | - | matched #947 master baseline |
| 2026-11-18 | 0142be42 | ldc 1.43.0 | 3,890,832 | 153,592 | - | #947 before cleanup; +2,868 B vs cd7edf82 |
| 2026-11-18 | #947 | ldc 1.43.0 | 3,888,924 | 153,592 | - | shared transmit body and style cleanup; +960 B vs cd7edf82, RAM unchanged |
| 2026-11-24 | 79b58c6d | ldc 1.43.0 | 3,878,352 | 153,592 | - | #983 matched master control |
| 2026-11-24 | 0f8bd52d | ldc 1.43.0 | 3,878,656 | 153,592 | - | #983 runtime-owned process pool, urt c127e542; +304 B, RAM flat |
| 2026-11-24 | urt #418 startup probe | ldc 1.43.0 | 3,878,384 | 153,592 | - | #983 source with startup-only trim and forwarding-iterator trial; fixed BUILD_ID=79b58c6d1c22; +32 B vs 79b58c6d |
| 2026-11-24 | urt #418 5218fe63 | ldc 1.43.0 | 3,878,352 | 153,592 | - | #983 source with final size-fix candidate, not its pinned runtime; fixed BUILD_ID=79b58c6d1c22; all measured sections match 79b58c6d |
| 2026-11-24 | #983 / urt c47834e6 | ldc 1.43.0 | 3,878,352 | 153,592 | - | merged #418 pin, same tree as measured 5218fe63; fixed baseline BUILD_ID; size-neutral vs 79b58c6d |
| 2026-11-24 | c5c2e70b | ldc 1.43.0 | 3,878,352 | 153,592 | - | #946 matched master control; fixed BUILD_ID=c5c2e70bfc71 |
| 2026-11-24 | #946 shared-helper probe | ldc 1.43.0 | 3,879,068 | 153,592 | - | discarded predicate-sharing trial; +716 B vs c5c2e70b |
| 2026-11-24 | ebe13f82 | ldc 1.43.0 | 3,878,812 | 153,592 | - | #946 disk codec, tick and nested-format checks; +460 B vs c5c2e70b, RAM flat |
| 2026-11-24 | 50331e60 | ldc 1.43.0 | 3,878,828 | 153,592 | - | #946 rejects past-EOF offsets before reads; +476 B vs c5c2e70b, RAM flat |

### x86_64 linux, `make COMPILER=ldc CONFIG=release`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |

### arm64 linux (Raspberry Pi), `make ARCH=arm64 OS=linux CONFIG=release`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-10 | #687 | ldc 1.43.0 | 5,622,160 | 494,512 | | first row; DeviceBuilder as the only tree writer, deployed to the Pi as slot 152 |
| 2026-09-10 | #689 | ldc 1.43.0 | 5,635,616 | 494,512 | | integration image, master + #687 + #689, deployed to the Pi as slot 154 |
| 2026-09-16 | 7c50cea4 | ldc 1.43.0 | 5,605,168 | 483,280 | | master + sync bulk walks on the transport tx feed |
| 2026-10-08 | ow/console-prints | ldc 1.43.0 | 5,813,160 | 533,792 | | console tables and `/system/fs/read` print through the stream's pull |
| 2026-10-09 | ow/websocket-sink | ldc 1.43.0 | 5,814,504 | 533,816 | | websocket frames queue in pool pages; receive capped at the MTU |
| 2026-10-09 | ow/filter-in-place | ldc 1.43.0 | 5,790,344 | 533,784 | | Telnet and TLS frame in the request's reserved room; their pending chains go |
| 2026-10-11 | ow/http-respond | ldc 1.43.0 | 5,782,096 | 533,848 | | console output and HTTP responses are producers the stream pulls |
| 2026-10-12 | ow/api-producers | ldc 1.43.0 | 5,802,272 | 534,536 | | API responses and sync command output stream from producers |
| 2026-10-13 | ow/ash-ack-stuffing | ldc 1.43.0 | 5,809,728 | 534,656 | | ASH ACK stuffing alone, as deployed to the Pi (slot 185) |
| 2026-10-13 | ow/ash-ack-stuffing | ldc 1.43.0 | 5,805,496 | 534,656 | | ASH ACK stuffing, peering, deferred restarts, crash dump numbering |
| 2026-10-13 | ow/serial-close | ldc 1.43.0 | 5,820,648 | 534,856 | | serial close never blocks; owners tear dying children down on the next pass; as deployed to the Pi (slot 190) |
| 2026-10-13 | ow/stream-frames | ldc 1.43.0 | 5,805,592 | 534,664 | | every writer sends whole frames as pages; `Stream.write()` retired |
| 2026-10-14 | b610e54d | ldc 1.43.0 | 5,815,504 | 534,896 | | master with MQTT on the pull path; deployed to the Pi (slot 191) |
| 2026-10-18 | #851 | ldc 1.43.0 | 5,785,624 | 535,000 | | value and log bundling on master d1be2617; deployed to the Pi (slot 192) |
| 2026-10-20 | #865 | ldc 1.43.0 | 5,806,984 | 534,976 | | held streams (#857) and seq-tagged reads (#865) on master 371d7dc2; deployed to the Pi (slot 193) |
| 2026-11-04 | #869 | ldc 1.43.0 | 5,851,368 | 534,920 | | RDP sessions on #870; deployed to the Pi (slot 212), sync peered with F993 over `/interface/udp reliable=yes` |
| 2026-11-05 | ow/zigbee-attach-assert | ldc 1.43.0 | 5,835,512 | 534,920 | | master 868ba79b9 (#870) with the coordinator dropping its node ID on shutdown; deployed to the Pi (slot 213), five restarts without the attach_node assert |
| 2026-11-06 | ow/zbdongle-no-flow | ldc 1.43.0 | 5,831,112 | 534,920 | | urt #396 (DTR asserted with flow control `none`) on master b623e6fda; deployed to the Pi (slot 218) with the ZBDongle-E on `flow-control=none`, four restarts with no ASH error |

### ESP32-S3 reference devkit, `make esp-idf-build PLATFORM=esp32-s3 CONFIG=release`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-11-25 | c5c2e70b | ldc 1.42.0 | 2,990,848 | 138,507 | 4,194,304 | ESP-IDF v6.1, Windows-mounted source tree |
| 2026-11-25 | c5c2e70b | ldc 1.42.0 | 2,990,848 | 138,523 | 4,194,304 | ESP-IDF v6.1, matched compiler input order for the following rows |
| 2026-11-25 | codex/embedded-code-size | ldc 1.42.0 | 2,979,616 | 138,523 | 4,194,304 | shared collection cursor and reference lookup |
| 2026-11-25 | codex/embedded-code-size | ldc 1.42.0 | 2,954,736 | 138,523 | 4,194,304 | also share property marking |

### Waveshare ESP32-S3-RS485-CAN, `make esp-idf-build BOARD=waveshare-esp32-s3-rs485-can CONFIG=release`

Limit is the 4 MB `ota_0` partition. `ram` is internal DRAM only; PSRAM is heap.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-08 | 6b95c1e1 | ldc 1.42.0 | 3,190,272 | 150,049 | 4,194,304 | first row; LDC 1.43 bitcode is rejected by esp-clang 21, build with 1.42 |
| 2026-09-09 | a8c75cbf | ldc 1.42.0 | 2,831,712 | 129,561 | 4,194,304 | uRT now defaults to no exceptions, removing RTTI and exception metadata |
| 2026-09-16 | 2aa2b6a2 | ldc 1.42.0 | 2,868,288 | 130,621 | 4,194,304 | burst duty accumulates in q16, `window` retired; built with the uncommitted urt counter ABI fix (urt#296) |
| 2026-09-20 | #720 | ldc 1.42.0 | 2,893,056 | 136,247 | 4,194,304 | first build against ESP-IDF v6.2 (master), esp-clang 21.1.3; the RAM rise is IDF v6.2 |
| 2026-09-21 | #732 | ldc 1.42.0 | 2,903,088 | 136,079 | 4,194,304 | ESP-IDF v6.1 release; LDC 1.43 is refused on Xtensa because esp-clang 21's llc cannot read LLVM 22 bitcode |
| 2026-09-22 | fc5efe57 | ldc 1.42.0 | 2,913,664 | 139,459 | 4,194,304 | `COREDUMP=1`, with the power regulator's ISR state moved out of PSRAM |
| 2026-09-23 | #747 | ldc 1.42.0 | 2,917,648 | 139,515 | 4,194,304 | `COREDUMP=1`; boot guard ladder and retained reset record |
| 2026-09-23 | ba8561fb | ldc 1.42.0 | 2,917,952 | 139,547 | 4,194,304 | `COREDUMP=1`; wall clock kept across a reset |
| 2026-10-10 | ow/http-respond | ldc 1.42.0 | 2,976,000 | 138,507 | 4,194,304 | console output and HTTP responses are producers the stream pulls |
| 2026-10-11 | ow/http-respond | ldc 1.42.0 | 2,985,296 | 141,871 | 4,194,304 | `COREDUMP=1`, as deployed to the bench S3 |
| 2026-10-12 | ow/api-producers | ldc 1.42.0 | 2,985,552 | 141,839 | 4,194,304 | `COREDUMP=1`; API responses and sync command output stream from producers |
| 2026-10-13 | ow/ash-ack-stuffing | ldc 1.42.0 | 2,986,928 | 141,887 | 4,194,304 | `COREDUMP=1`; ASH ACK stuffing, peering, deferred restarts, crash dump numbering: +96 over master 8e7db0c4 (2,986,832) |
| 2026-10-14 | #846 | ldc 1.42.0 | 2,989,952 | 141,887 | 4,194,304 | `COREDUMP=1`; S11a, S11b and S12 together: `send()` refused at the watermark, serial watermark from baud, TCP gather, sinks never write a shared page |
| 2026-10-16 | #847 | ldc 1.42.0 | 2,991,152 | 141,871 | 4,194,304 | `COREDUMP=1`; S13 on #846: session output held and pulled, fill page in the stream base, follower offers whole records, TxWriter: +1,200 over #846 |
| 2026-10-16 | #848 | ldc 1.42.0 | 2,991,872 | 141,871 | 4,194,304 | `COREDUMP=1`; crash dumps capped at two, pruned by walking the directory: +720 over master bde9e2c6 (#847, 2,991,152) |
| 2026-10-18 | #851 | ldc 1.42.0 | 2,992,848 | 141,871 | 4,194,304 | `COREDUMP=1`; value and log bundling, binary records repeated within `val` and `log`; on master d1be2617 (#850, whose size was not recorded); deployed to 4547 and F993 |
| 2026-10-18 | #852 | ldc 1.42.0 | 2,993,408 | 141,887 | 4,194,304 | `COREDUMP=1`; buckets start at 32 bytes and grow in place: +400 over master 64b117f9 (2,993,008); PSRAM at 300 s uptime on 4547 358 KB against master's 362 KB |
| 2026-10-19 | #855 | ldc 1.42.0 | 2,993,296 | 141,887 | 4,194,304 | `COREDUMP=1`; elements count their armed sync peers, the global feed listener gone: -112 over #852 (2,993,408) |
| 2026-10-19 | #862 | ldc 1.42.0 | 2,995,376 | 141,887 | 4,194,304 | `COREDUMP=1`; a bucket ends when its final value stopped holding (64-bit end, held header rewrite for a flushed end, other formats truncated), `mark_gap` gone; on master d4ecb1a3, whose size was not recorded |
| 2026-10-20 | #857 | ldc 1.42.0 | 2,997,808 | 141,887 | 4,194,304 | `COREDUMP=1`; held elements stream every record and their gaps, sync stores, the shared pin, pending marks on the node: +2,432 over #862 (2,995,376) |
| 2026-10-30 | #865 | ldc 1.42.0 | 2,997,824 | 141,887 | 4,194,304 | `COREDUMP=1`; reads answer with seq-tagged `val`s through one sample-frame encoder, bundled, `history_req` and the value in `add` gone, `index_for_time` exact: -2,144 over master b0b2f318 (2,999,968, #857 merged); deployed to 4547 |
| 2026-11-04 | ow/tx-floor | ldc 1.42.0 | 2,998,688 | 141,887 | 4,194,304 | `COREDUMP=1`; interfaces admit by class (`tx_floor`) and invite waiting producers in turn, the packet queue invites as frames leave it, UDP sends carry a PCP and DSCP: +608 over master 6b8d0672a (2,998,080); OTA to F993 |
| 2026-11-04 | #869 | ldc 1.42.0 | 3,015,152 | 141,887 | 4,194,304 | `COREDUMP=1`; reliable UDP (`rdp_open` sessions, `/interface/udp reliable=`) on #870: per-lane assembly, egress waiters and frame room, window headroom, admission by class, idle eviction: +16,464 over #870 (2,998,688), +17,072 over master 6b8d0672a; OTA to F993, sync peered with the Pi over it; RDP=0 on TINY targets |
| 2026-11-19 | 89ff4a6e | ldc 1.42.0 | 3,010,784 | - | 4,194,304 | `COREDUMP=1`, IDF 6.1; master control row for #915 |
| 2026-11-19 | ow/sync-rdp | ldc 1.42.0 | 3,004,224 | - | 4,194,304 | `COREDUMP=1`, IDF 6.1; #915: sync over RDP, reliability sublayer deleted, one endpoint set for discovery and the sync server, writable on the RDP session timer: -6,560 vs master 89ff4a6e (3,010,784) |

### Waveshare ESP32-S3-RS485-CAN with core dumps, `make esp-idf-build BOARD=waveshare-esp32-s3-rs485-can CONFIG=release COREDUMP=1`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-11-30 | a2b2294e / urt c47834e6 | ldc 1.42.0 | 3,001,744 | 141,823 | 4,194,304 | matched control for the shed node test |
| 2026-11-30 | a2b2294e / urt c47834e6 | ldc 1.42.0 | 2,921,840 | 141,823 | 4,194,304 | compiler function merging saves 79,904 bytes, booted on the shed node with live Tesla telemetry and Pi peering |
| 2026-11-30 | 742d15fe | ldc 1.42.0 | 2,852,768 | 143,391 | 4,194,304 | matched master control for #1011 with ESP-IDF v6.1 |
| 2026-11-30 | #1011 | ldc 1.42.0 | 2,809,728 | 143,391 | 4,194,304 | compiler function merging saves 43,040 bytes |

### ESP32-C5 DevKitC-1, `make esp-idf-build PLATFORM=esp32-c5 CONFIG=release`

Limit is the 3.5 MB `ota_0` partition. `ram` is internal DRAM only; PSRAM is heap.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-21 | #732 | ldc 1.43.0 | 3,195,392 | 164,903 | 3,670,016 | first row; ESP-IDF v6.1, with the 802.15.4 interface. Built with the unmerged uRT RISC-V bring-up patched in locally, without which a C5 does not link |

### ESP32-S31 Function-CoreBoard-1, `make esp-idf-build BOARD=esp32-s31-function-coreboard-1 CONFIG=release`

Limit is the 3.5 MB `ota_0` partition. `ram` is internal DRAM only; the board also has
16 MB PSRAM.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-21 | 2cd253be | ldc 1.43.0 | 3,316,320 | 163,289 | 3,670,016 | ESP-IDF 6.1; 353,696 bytes free; 16 MB PSRAM enabled |
| 2026-09-21 | ow/esp-ethernet | ldc 1.43.0 | 3,347,584 | 165,029 | 3,670,016 | `USE_ETHERNET`: EMAC driver, esp_eth, YT8531; 91% of the slot, not run |

### ESP32-H2 DevKitM-1, `make esp-idf-build PLATFORM=esp32-h2 CONFIG=release FEATURES=switch`

4 MB part with no PSRAM. The table spends the whole 4,194,304 bytes: 131,072 for the bootloader,
partition table, nvs, phy_init and otadata, two 1,900,544 byte OTA slots, and 262,144 of storage.
The limit below is one slot. `full` is about 2.7 MB, so it cannot share the flash with a second
app partition, though it fits the 3,801,088 byte single-app layout the unittest table uses.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-21 | ow/esp32h2 | ldc 1.43.0 | 1,029,552 | 43,510 | 1,900,544 | first row; switch tier, 46% of the slot free |

### SmartEVSE v3.0, `make esp-idf-build BOARD=smartevse-v30 CONFIG=release`

Limit is the stock 0x1b0000 `ota_0` partition, which the in-place migration must not change.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-09 | a8c75cbf | ldc 1.42.0 | 1,612,576 | 91,223 | 1,769,472 | first row; 91% of the stock partition |
| 2026-09-20 | #720 | ldc 1.42.0 | 1,671,152 | 96,793 | 1,769,472 | first build against ESP-IDF v6.2 (master); 94% of the stock partition |
| 2026-09-23 | #747 | ldc 1.42.0 | 1,676,544 | 96,376 | 1,769,472 | app rollback enabled for the boot guard's firmware trial; 95% of the stock partition |
| 2026-11-25 | c5c2e70b | ldc 1.42.0 | 1,740,160 | 98,296 | 1,769,472 | ESP-IDF v6.1, Windows-mounted source tree |
| 2026-11-25 | c5c2e70b | ldc 1.42.0 | 1,740,112 | 98,312 | 1,769,472 | ESP-IDF v6.1, matched compiler input order for the following rows |
| 2026-11-25 | codex/embedded-code-size | ldc 1.42.0 | 1,736,352 | 98,312 | 1,769,472 | shared collection cursor and reference lookup |
| 2026-11-25 | codex/embedded-code-size | ldc 1.42.0 | 1,724,368 | 98,312 | 1,769,472 | also share property marking, 45,104 bytes free |
| 2026-11-28 | 742d15fe | ldc 1.42.0 | 1,680,192 | 99,608 | 1,769,472 | matched master control for #1011 with ESP-IDF v6.1 |
| 2026-11-30 | #1011 | ldc 1.42.0 | 1,663,264 | 99,608 | 1,769,472 | compiler function merging saves 16,928 bytes |

### Wireless-Tag WT99P4C5-S1, `make esp-idf-build BOARD=wt99p4c5-s1 CONFIG=release`

Limit is the 3 MB `ota_0` partition. `ram` is internal DRAM only; the module's 32 MB of HEX PSRAM
joins the heap under `SPIRAM_USE_MALLOC` and is not counted here.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-21 | ow/esp32p4 | ldc 1.43.0 | 2,371,264 | 62,622 | 3,145,728 | first row; boots, console interactive, 32 MB PSRAM in the heap |
| 2026-09-21 | ow/esp-ethernet | ldc 1.43.0 | 2,408,096 | 64,252 | 3,145,728 | `USE_ETHERNET`: EMAC driver, esp_eth, IP101 |
| 2026-09-22 | ow/checksum-offload | ldc 1.43.0 | 2,409,152 | 64,252 | 3,145,728 | checksum offload plumbing; no `tx-checksum` on the P4 |

### ESP32-P4X, `make esp-idf-build PLATFORM=esp32-p4x CONFIG=release`

Limit is the 3 MB `ota_0` partition. The P4 from revision v3.0; no such part has been run.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-21 | ow/esp32p4 | ldc 1.43.0 | 2,375,296 | 62,708 | 3,145,728 | first row; minimum revision v3.0; builds and links, never booted |

### BK7231N, `make PLATFORM=bk7231n CONFIG=release`

Limit is `_image_limit` from the linker script: the packed image must fit the app slot with
the RAM-image workspace excluded.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-09 | 62a6417e | ldc 1.43.0 | 1,078,400 | 71,764 | 1,083,040 | first row; 99% full, 4,640 bytes of headroom |
| 2026-11-28 | #1011 | ldc 1.43.0 | 1,073,561 | 73,148 | 1,083,040 | aggressive identical code folding saves 22,478 packed bytes vs 742d15fe, which overflowed by 12,999 bytes |

### BK7231T, `make PLATFORM=bk7231t CONFIG=release`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-11-28 | #1011 | ldc 1.43.0 | 1,077,850 | 77,041 | 1,083,264 | aggressive identical code folding saves 22,778 packed bytes vs 742d15fe, which overflowed by 17,364 bytes |

### RP2350, `make PLATFORM=rp2350 CONFIG=release`

Limit is the linker script's `FLASH` region, not the board: the Y23A-RP2350B carries 16MB.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-21 | ow/rp2350-bringup | ldc 1.43.0 | 1,593,336 | 41,236 | 4,194,304 | first row |
| 2026-09-23 | #747 | ldc 1.43.0 | 1,597,272 | 41,456 | 4,194,304 | boot guard ladder and retained reset record |
| 2026-09-23 | ba8561fb | ldc 1.43.0 | 1,597,768 | 41,488 | 4,194,304 | POWMAN always-on timer keeps the wall clock across a reset |
| 2026-09-30 | ow/system-panel | ldc 1.43.0 | 1,633,316 | 46,490 | 4,194,304 | panel, GPIO buttons and lights, PWM and WS2812 drives |
| 2026-10-02 | ow/drivers-to-spec | ldc 1.43.0 | 1,638,676 | 46,890 | 4,194,304 | interrupt-driven UART with RX events, rings at open; system reset through the watchdog; watchdog armed and its REASON read; GPIO edge links; debug freeze |
| 2026-10-08 | 2de5b0d5 | ldc 1.43.0 | 1,664,172 | 46,812 | 4,194,304 | master, control for #822 |
| 2026-10-08 | #822 | ldc 1.43.0 | 1,663,276 | 46,780 | 4,194,304 | GPIO capture properties and state only with a sampler: -896 flash, -68 per binding |
| 2026-11-08 | c6e93df0 | ldc 1.43.0 | 1,609,292 | 46,412 | 4,194,304 | master, control for #931 |
| 2026-11-08 | #931 | ldc 1.43.0 | 1,609,548 | 46,412 | 4,194,304 | EZSP requests queue in pool packets; a non-reentrant drain keeps wire order: +256 flash |
| 2026-11-08 | c6e93df0 | ldc 1.43.0 | 1,609,292 | 46,412 | 4,194,304 | master, control for #924 |
| 2026-11-08 | #924 | ldc 1.43.0 | 1,609,292 | 46,412 | 4,194,304 | headroom-shortfall warnings, debug builds only: no release bytes |
| 2026-11-11 | 8a145cbd | ldc 1.43.0 | 1,609,500 | 46,412 | 4,194,304 | master, control for E5c ASH/CPC packets |
| 2026-11-11 | #965 | ldc 1.43.0 | 1,609,500 | 46,412 | 4,194,304 | ASH and CPC queue the producer's packet, not a 128/256-byte buffer per message, and warn and count a drop when a message cannot be allocated: +0 flash |
| 2026-11-18 | #947 (d5dd6cca) | ldc 1.43.0 | 1,609,348 | 46,412 | 4,194,304 | matched release vs cd7edf82 (1,609,268 B); +80 B, RAM unchanged |
| 2026-11-24 | 79b58c6d | ldc 1.43.0 | 1,601,716 | 46,428 | 4,194,304 | #983 matched master control |
| 2026-11-24 | 0f8bd52d | ldc 1.43.0 | 1,601,796 | 46,428 | 4,194,304 | #983 runtime-owned process pool, urt c127e542; +80 B, RAM flat |
| 2026-11-24 | urt #418 5218fe63 | ldc 1.43.0 | 1,601,716 | 46,428 | 4,194,304 | #983 source with size-fix probes, not its pinned runtime; startup-only, forwarding and final shared-iterator probes all image-neutral; final sections match 79b58c6d; BUILD_ID=unknown |
| 2026-11-24 | #983 / urt c47834e6 | ldc 1.43.0 | 1,601,716 | 46,428 | 4,194,304 | merged #418 pin, same tree as measured 5218fe63; size-neutral vs 79b58c6d |
| 2026-11-24 | c5c2e70b | ldc 1.43.0 | 1,601,716 | 46,428 | 4,194,304 | #946 matched master control; fixed BUILD_ID=unknown |
| 2026-11-24 | #946 shared-helper probe | ldc 1.43.0 | 1,601,732 | 46,428 | 4,194,304 | discarded predicate-sharing trial; +16 B vs c5c2e70b |
| 2026-11-24 | ebe13f82 | ldc 1.43.0 | 1,601,716 | 46,428 | 4,194,304 | #946 disk checks compiled out; image, sections and RAM identical to c5c2e70b |
| 2026-11-24 | 50331e60 | ldc 1.43.0 | 1,601,716 | 46,428 | 4,194,304 | #946 past-EOF offset guard; image, sections and RAM still identical to c5c2e70b |
| 2026-11-25 | c5c2e70b | ldc 1.43.0 | 1,601,716 | 46,428 | 4,194,304 | Windows-mounted source tree |
| 2026-11-25 | codex/embedded-code-size | ldc 1.43.0 | 1,593,684 | 46,428 | 4,194,304 | shared cursor and reference lookup, Windows-mounted source tree |
| 2026-11-25 | c5c2e70b | ldc 1.43.0 | 1,601,780 | 46,440 | 4,194,304 | matched compiler input order for the following rows |
| 2026-11-25 | codex/embedded-code-size | ldc 1.43.0 | 1,599,060 | 46,440 | 4,194,304 | shared collection cursor |
| 2026-11-25 | codex/embedded-code-size | ldc 1.43.0 | 1,593,764 | 46,440 | 4,194,304 | also share reference lookup |
| 2026-11-25 | codex/embedded-code-size | ldc 1.43.0 | 1,540,724 | 46,440 | 4,194,304 | also share property marking |
| 2026-11-25 | 1102ee0f | ldc 1.43.0 | 1,540,788 | 46,448 | 4,194,304 | matched control for the boxed Variant lookup |
| 2026-11-25 | #990 / urt a448e54 | ldc 1.43.0 | 1,535,444 | 46,448 | 4,194,304 | shared boxed Variant lookup saves 5,344 bytes |
| 2026-11-25 | 096172ce | ldc 1.43.0 | 1,535,444 | 46,440 | 4,194,304 | matched source order for shared formatter and dispatch follow-up |
| 2026-11-25 | codex/embedded-code-size-followup / urt 155ed39 | ldc 1.43.0 | 1,516,572 | 46,440 | 4,194,304 | combined follow-up saves 18,872 bytes |
| 2026-11-25 | b1b1fe48 / urt 27f6ab1 | ldc 1.43.0 | 1,509,836 | 46,440 | 4,194,304 | matched control for the shared two-word move |
| 2026-11-25 | #996 / urt 6007f4e | ldc 1.43.0 | 1,508,444 | 46,440 | 4,194,304 | two-word move saves 1,392 bytes |
| 2026-11-28 | 742d15fe | ldc 1.43.0 | 1,462,036 | 48,000 | 4,194,304 | matched master control for #1011 |
| 2026-11-28 | #1011 | ldc 1.43.0 | 1,407,348 | 48,000 | 4,194,304 | aggressive identical code folding saves 54,688 bytes |

### MT7621 hEX S, `make BOARD=rb760igs CONFIG=release`

Limit is the hEX S `firmware` partition the `kernel` file lives in, before filesystem overhead;
a netbooted image is bounded by RAM instead.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-26 | ow/mt7621-board | ldc 1.43.0 | 2,762,180 | 49,640 | 16,515,072 | first row; console only |
| 2026-09-26 | ow/mt7621-network | ldc 1.43.0 | 2,784,052 | 51,096 | 16,515,072 | frame engine in urt; network defaults |
| 2026-09-26 | ow/mt7621-sfp-board | ldc 1.43.0 | 2,787,780 | 51,096 | 16,515,072 | GPIO, event links and I2C in urt; board SFP config |
| 2026-09-26 | ow/mt7621-identity | ldc 1.43.0 | 2,783,284 | 55,208 | 16,515,072 | RouterBOOT identity and frame engine, no network config |
| 2026-09-26 | all MT7621 PRs merged | ldc 1.43.0 | 2,822,632 | 56,092 | 16,515,072 | + SFP interface and binding (#774), RouterBOOT identity (#778), recovery rung (#776), urt #337 time, BOARD_CPU_HZ; RAM is routerboot's 4 KB sector buffer |
| 2026-09-26 | all MT7621 PRs merged | ldc 1.43.0 | 2,822,360 | 52,028 | 16,515,072 | port-as-handle Ethernet API (urt#332, #772, #774): no dispatch tables; routerboot's sector buffer on the stack |
| 2026-09-27 | all MT7621 PRs merged + #782 | ldc 1.43.0 | 2,824,760 | 52,044 | 16,515,072 | GE2 and the AR8033 fibre PHY in urt (urt#347); sfp1 data path |
| 2026-11-28 | 742d15fe | ldc 1.43.0 | 2,608,884 | 57,464 | 16,515,072 | matched master control for #1011 |
| 2026-11-28 | #1011 | ldc 1.43.0 | 2,490,388 | 57,464 | 16,515,072 | aggressive identical code folding saves 118,496 loaded bytes |

### BL808, `make PLATFORM=bl808 CONFIG=release`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-10-05 | ow/bl808-single-image | ldc 1.43.0 | 2,621,944 | 185,722 | 4,190,208 | first row; M0 image, which packs D0 (999,418 flash, 87,408 ram) into the same fw.bin |
| 2026-10-08 | 9f66b503 | ldc 1.43.0 | 2,646,776 | 186,110 | 4,190,208 | master, control for #825; D0 1,012,421 flash, 87,856 ram |
| 2026-10-08 | #825 | ldc 1.43.0 | 2,646,184 | 186,238 | 4,190,208 | doorbells: -592 flash, +128 ram for the handler table; D0 1,012,294 flash, 88,104 ram |
| 2026-10-08 | ow/console-prints | ldc 1.43.0 | 2,647,864 | 186,266 | 4,190,208 | M0 packing D0 (1,009,089 flash, 88,144 ram); console tables and `/system/fs/read` print through the stream's pull |
| 2026-10-10 | ow/http-respond | ldc 1.43.0 | 2,639,768 | 186,258 | 4,190,208 | M0 packing D0 (1,008,331 flash, 88,144 ram); console output and HTTP responses are producers the stream pulls |
| 2026-11-01 | ow/tx-floor | ldc 1.43.0 | 2,652,920 | 186,266 | 4,190,208 | M0 packing D0 (1,013,283 flash, 88,168 ram); interfaces admit by class and invite waiting producers in turn |
| 2026-11-28 | 742d15fe | ldc 1.43.0 | 3,469,361 | 187,818 | 4,190,208 | matched #1011 control with 2,487,448 B M0 and 981,913 B packed D0 |
| 2026-11-28 | #1011 | ldc 1.43.0 | 3,375,657 | 187,818 | 4,190,208 | aggressive identical code folding saves 93,704 B across M0 (2,405,592 B) and packed D0 (970,065 B) |

### BL808 D0, `make PLATFORM=bl808_d0 CONFIG=release`

The packaged D0 payload is also included in the combined BL808 image above.

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-11-28 | 742d15fe | ldc 1.43.0 | 981,913 | 90,704 | - | matched master control for #1011 |
| 2026-11-28 | #1011 | ldc 1.43.0 | 970,065 | 90,704 | - | aggressive identical code folding saves 11,848 packed bytes |

### BL618, `make PLATFORM=bl618 CONFIG=release`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-23 | #747 | ldc 1.43.0 | 2,237,328 | 53,248 | - | first row; boot guard ladder and retained reset record |
| 2026-09-23 | ba8561fb | ldc 1.43.0 | 2,237,392 | 53,248 | - | RTC persistence changes; BL618 wall-time retention remains unimplemented |
| 2026-11-28 | 742d15fe | ldc 1.43.0 | 2,167,792 | 54,428 | - | matched master control for #1011 |
| 2026-11-28 | #1011 | ldc 1.43.0 | 2,090,928 | 54,428 | - | aggressive identical code folding saves 76,864 bytes |

### DevEBox STM32H7XX_M, `make BOARD=devebox-h7xx-m CONFIG=release`

| date | commit | compiler | flash | ram | limit | note |
| --- | --- | --- | --- | --- | --- | --- |
| 2026-09-26 | #781 | ldc 1.43.0 | 1,623,936 | 58,372 | 2,097,152 | first row; per-bank TLSF pools and DFU recovery (urt #339-#345) |
| 2026-09-30 | ow/system-panel | ldc 1.43.0 | 1,650,256 | 59,588 | 2,097,152 | status LED and K1/K2 on system.panel |
| 2026-09-30 | 6d4d0ca1 | ldc 1.43.0 | 1,631,616 | 58,920 | 2,097,152 | master (28848010) plus #789's test-only change |
| 2026-09-30 | #790 | ldc 1.43.0 | 1,637,136 | 58,920 | 2,097,152 | virtual destructors: +4,288 destructors, -1,452 vtables |
| 2026-10-02 | ow/drivers-to-spec | ldc 1.43.0 | 1,657,824 | 50,444 | 2,097,152 | UART RX by event with H7 FIFOs, RS-485 DE, RTS/CTS, LPUART1 and rings at open; PWM on TIM1-4 and TIM8; IWDG and reset cause; EXTI buttons; debug freeze |
| 2026-10-04 | #800 | ldc 1.43.0 | 1,661,480 | 50,332 | 2,097,152 | live RX retime, rx-latency and rx-gap with actual- read-backs |
| 2026-10-08 | #825 | ldc 1.43.0 | 1,686,272 | 51,100 | 2,097,152 | doorbells; also the first row with the stream and sync series since #800 |
| 2026-11-28 | 742d15fe | ldc 1.43.0 | 1,481,184 | 52,160 | 2,097,152 | matched master control for #1011 |
| 2026-11-28 | #1011 | ldc 1.43.0 | 1,423,376 | 52,160 | 2,097,152 | aggressive identical code folding saves 57,808 bytes |

### STM32F4 and STM32F7 link overflows

The following LDC 1.43.0 release builds still exceed their flash regions with #1011.
No firmware image was produced for these configurations.

| configuration | master overflow | #1011 overflow | reduction |
| --- | --- | --- | --- |
| `make BOARD=jz-f407vet6 CONFIG=release` | 84,920 B | 71,256 B | 13,664 B |
| `make BOARD=jz-f407vet6 CONFIG=release FEATURES=switch` | 84,920 B | 71,256 B | 13,664 B |
| `make PLATFORM=stm32f7 CONFIG=release` | 431,168 B | 373,296 B | 57,872 B |

Add a section for any other configuration the first time it is deployed. Keep the make
invocation in the heading exact, including FEATURES, HEADLESS, IPV6 and GATEWAY when they
differ from the defaults; a different invocation is a different table.
