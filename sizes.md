# Binary size ledger

`CONFIG=release`. Cells show flash/static RAM (remaining flash), in bytes.

- `bl808` uses `PLATFORM=bl808`, combined M0+D0 flash image and M0 static RAM. Flash limit `4,190,208` bytes. Toolchain `1.43.0/14.2.0`.
- `rp2350` uses `PLATFORM=rp2350`, raw `fw.bin`. Flash limit `4,194,304` bytes. Toolchain `1.43.0/14.2.1`.
- `stm32h7` uses `PLATFORM=stm32h7 BOARD=devebox-h7xx-m`, raw `fw.bin`. Flash limit `2,097,152` bytes. Toolchain `1.43.0/14.2.1`.
- `bk7231n` uses `PLATFORM=bk7231n`, deflate-packed flash image. Flash limit `1,083,040` bytes. Toolchain `1.43.0/14.2.1`.
- `bl618` uses `PLATFORM=bl618`, raw `fw.bin` (8 MiB linker window). Flash limit `8,388,608` bytes. Toolchain `LDC 1.43.0`.
- `esp32-s3-devkit` uses `esp-idf-build PLATFORM=esp32-s3`. Flash limit `4,194,304` bytes. Toolchain `LDC 1.42.0 / ESP-IDF 6.1`.
- `smart-v30` uses `esp-idf-build BOARD=smartevse-v30`. Flash limit `1,769,472` bytes. Toolchain `LDC 1.42.0 / ESP-IDF 6.1`.
- `waveshare-s3-coredump` uses `esp-idf-build BOARD=waveshare-esp32-s3-rs485-can COREDUMP=1`. Flash limit `4,194,304` bytes. Toolchain `LDC 1.42.0 / ESP-IDF 6.1`.
- `windows-x64` uses `OS=windows ARCH=x86_64 COMPILER=ldc`, loaded PE sections and static RAM. Toolchain `1.43.0`.
- `linux-x64` uses `OS=linux ARCH=x86_64 COMPILER=ldc`, loaded ELF sections and static RAM. Toolchain `1.43.0/15.2.0`.
- `pi` uses `OS=linux ARCH=arm64 COMPILER=ldc`, loaded ELF sections and static RAM. Toolchain `1.43.0/13.3.0`.
- `esp32-c5` uses `esp-idf-build PLATFORM=esp32-c5`. Flash limit `3,670,016` bytes. Toolchain `LDC 1.43.0 / ESP-IDF 6.1`.
- `esp32-c6` uses `esp-idf-build PLATFORM=esp32-c6`. Flash limit `3,670,016` bytes. Toolchain `LDC 1.43.0 / ESP-IDF 6.1`.
- `esp32-p4` uses `esp-idf-build PLATFORM=esp32-p4`. Flash limit `3,145,728` bytes. Toolchain `LDC 1.43.0 / ESP-IDF 6.1`.

| Master SHA | bl808 | rp2350 | stm32h7 | bk7231n | bl618 | esp32-s3-devkit | smart-v30 | waveshare-s3-coredump | windows-x64 | linux-x64 | pi | esp32-c5 | esp32-c6 | esp32-p4 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| fc5efe57b93fe27d440d57fdb510d687e187fa5c | - | - | - | - | - | - | - | 2913664/139459 (1,280,640) | - | - | - | - | - | - |
| 2de5b0d55ad455286a503999fa5eae2e2daa9a8f | - | 1664172/46812 (2,530,132) | - | - | - | - | - | - | - | - | - | - | - | - |
| 9f66b503f1f0fe39b500aed1d278cf3a56414a81 | 2646776/186110 (1,543,432) | - | - | - | - | - | - | - | - | - | - | - | - | - |
| c6e93df0b04b55bd8833af3a01c4b97b1e06e38b | - | 1609292/46412 (2,585,012) | - | - | - | - | - | - | - | - | - | - | - | - |
| 8a145cbdd1eba95baf6242f2e4dce11ad8d996fc | - | 1609500/46412 (2,584,804) | - | - | - | - | - | - | - | - | - | - | - | - |
| cd7edf82043ab9e58cf77ad891482b0e5803bb1d | - | - | - | - | - | - | - | - | 3887964/153592 | - | - | - | - | - |
| 89ff4a6ee0f6cc319e09cbe49b16ad61fd40cf8a | - | - | - | - | - | - | - | 3010784/- (1,183,520) | - | - | - | - | - | - |
| 79b58c6d1c22c7c163f4c3e59ed6ab92d625a828 | - | 1601716/46428 (2,592,588) | - | - | - | - | - | - | 3878352/153592 | - | - | - | - | - |
| c5c2e70bfc7195c9ae688bd14074aa31b4513f82 | - | 1601780/46440 (2,592,524) | - | - | - | 2990848/138523 (1,203,456) | 1740112/98312 (29,360) | - | - | - | - | - | - | - |
| 096172cebcedd08197cf31e8bd5a19e66040c78c | - | 1535444/46440 (2,658,860) | - | - | - | - | - | - | - | - | - | - | - | - |
| 742d15fe1d1a35600632e0cc2b51d871e892b31b | 3440507/187734 (749,701) | 1454708/48020 (2,739,596) | 1473560/52180 (623,592) | 1086556/73140 (-3,516) | 2167792/54428 (6,220,816) | - | 1680192/99608 (89,280) | 2852768/143391 (1,341,536) | 3633210/154640 | 3775445/427496 | 5309393/556848 | - | - | - |
| 94e5762c5236c9c2a2560646d7414dfa0277797b | 3440528/187734 (749,680) | 1454708/48020 (2,739,596) | 1473496/52188 (623,656) | 1086555/73140 (-3,515) | - | - | 1680096/99624 (89,376) | 2852576/143439 (1,341,728) | - | - | - | 3116352/168813 (553,664) | 3100224/162171 (569,792) | 2298208/66404 (847,520) |
| 1b3ac9b7f8d0765f6f652ea462a5a90dd5d47313 | 3440531/187734 (749,677) | 1454708/48020 (2,739,596) | 1473560/52180 (623,592) | 1086556/73140 (-3,516) | - | - | 1680096/99624 (89,376) | 2852576/143439 (1,341,728) | 3633210/154640 | 3775477/427512 | 5309393/556848 | 3116352/168813 (553,664) | 3100224/162171 (569,792) | 2298208/66404 (847,520) |
