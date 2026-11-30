# Binary size ledger

Each cell is flash/static RAM in bytes. A dash means no measurement.
All builds use `CONFIG=release`. Toolchains are listed as D compiler / GCC.

- `bl808` uses `PLATFORM=bl808`, combined M0+D0 flash image and M0 static RAM.
- `rp2350` uses `PLATFORM=rp2350`, raw `fw.bin`.
- `stm32h7` uses `PLATFORM=stm32h7 BOARD=devebox-h7xx-m`, raw `fw.bin`.
- `bk7231n` uses `PLATFORM=bk7231n`, deflate-packed flash image.

Historical measurements come from [the ad-hoc size ledger](https://github.com/open-watt/openwatt/blob/master/docs/BINARY_SIZE.md).
Only measurements with an identifiable master revision are included. Historical toolchains are unverified for CI comparisons.
The four bare-metal baselines for `742d15fe` come from [PR #1013's CI run](https://github.com/open-watt/openwatt/actions/runs/46335045952). The tested merge changed only CI tooling and documentation. The RP2350 and STM32H7 limits come from their linker scripts.
The three host baselines for that revision come from [the follow-up CI run](https://github.com/open-watt/openwatt/actions/runs/46336246011), also with CI and documentation changes only.
The other target columns hold historical measurements and fill in where matching CI builds are added.

- `bl618` is BL618, `make PLATFORM=bl618 CONFIG=release`
- `esp32-s3-devkit` is ESP32-S3 reference devkit, `make esp-idf-build PLATFORM=esp32-s3 CONFIG=release`
- `smart-v30` is SmartEVSE v3.0, `make esp-idf-build BOARD=smartevse-v30 CONFIG=release`
- `waveshare-s3-coredump` is Waveshare ESP32-S3-RS485-CAN with core dumps, `make esp-idf-build BOARD=waveshare-esp32-s3-rs485-can CONFIG=release COREDUMP=1`
- `windows-x64` is x86_64 Windows, `make COMPILER=ldc CONFIG=release`

- `linux-x64` uses `OS=linux ARCH=x86_64 COMPILER=ldc`, loaded ELF sections and static RAM.

- `pi` uses `OS=linux ARCH=arm64 COMPILER=ldc`, loaded ELF sections and static RAM.

| Master SHA | bl808 | rp2350 | stm32h7 | bk7231n | bl618 | esp32-s3-devkit | smart-v30 | waveshare-s3-coredump | windows-x64 | linux-x64 | pi | Flash limits | Toolchains |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| fc5efe57b93fe27d440d57fdb510d687e187fa5c | - | - | - | - | - | - | - | 2913664/139459 | - | - | - | waveshare-s3-coredump=4194304 | - |
| 2de5b0d55ad455286a503999fa5eae2e2daa9a8f | - | 1664172/46812 | - | - | - | - | - | - | - | - | - | rp2350=4194304 | - |
| 9f66b503f1f0fe39b500aed1d278cf3a56414a81 | 2646776/186110 | - | - | - | - | - | - | - | - | - | - | bl808=4190208 | - |
| c6e93df0b04b55bd8833af3a01c4b97b1e06e38b | - | 1609292/46412 | - | - | - | - | - | - | - | - | - | rp2350=4194304 | - |
| 8a145cbdd1eba95baf6242f2e4dce11ad8d996fc | - | 1609500/46412 | - | - | - | - | - | - | - | - | - | rp2350=4194304 | - |
| cd7edf82043ab9e58cf77ad891482b0e5803bb1d | - | - | - | - | - | - | - | - | 3887964/153592 | - | - | - | - |
| 89ff4a6ee0f6cc319e09cbe49b16ad61fd40cf8a | - | - | - | - | - | - | - | 3010784/- | - | - | - | waveshare-s3-coredump=4194304 | - |
| 79b58c6d1c22c7c163f4c3e59ed6ab92d625a828 | - | 1601716/46428 | - | - | - | - | - | - | 3878352/153592 | - | - | rp2350=4194304 | - |
| c5c2e70bfc7195c9ae688bd14074aa31b4513f82 | - | 1601780/46440 | - | - | - | 2990848/138523 | 1740112/98312 | - | - | - | - | esp32-s3-devkit=4194304; rp2350=4194304; smart-v30=1769472 | - |
| 096172cebcedd08197cf31e8bd5a19e66040c78c | - | 1535444/46440 | - | - | - | - | - | - | - | - | - | rp2350=4194304 | - |
| 742d15fe1d1a35600632e0cc2b51d871e892b31b | 3440507/187734 | 1454708/48020 | 1473560/52180 | 1086556/73140 | 2167792/54428 | - | 1680192/99608 | 2852768/143391 | 3633210/154640 | 3775445/427496 | 5309393/556848 | bk7231n=1083040; bl808=4190208; rp2350=4194304; smart-v30=1769472; stm32h7=2097152; waveshare-s3-coredump=4194304 | bk7231n=1.43.0/14.2.1; bl808=1.43.0/14.2.0; linux-x64=1.43.0/15.2.0; pi=1.43.0/13.3.0; rp2350=1.43.0/14.2.1; stm32h7=1.43.0/14.2.1; windows-x64=1.43.0 |
