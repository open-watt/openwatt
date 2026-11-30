# Binary size ledger

`CONFIG=release`. Cells show flash/static RAM (remaining flash), in bytes.
`SHA:line` points to the measurement in `docs/BINARY_SIZE.md`.

- `windows-x64` uses `OS=windows ARCH=x86_64 COMPILER=ldc`, loaded PE sections and static RAM. Toolchain `1.43.0`.
- `linux-x64` uses `OS=linux ARCH=x86_64 COMPILER=ldc`, loaded ELF sections and static RAM. Toolchain `1.43.0/15.2.0`.
- `pi` uses `OS=linux ARCH=arm64 COMPILER=ldc`, loaded ELF sections and static RAM. Toolchain `1.43.0/13.3.0`.
- `smart-v30` uses `esp-idf-build BOARD=smartevse-v30`. Flash limit `1,769,472` bytes. Toolchain `LDC 1.42.0 / ESP-IDF 6.1`.
- `waveshare-s3-din` uses `esp-idf-build BOARD=waveshare-esp32-s3-rs485-can COREDUMP=1`. Flash limit `4,194,304` bytes. Toolchain `LDC 1.42.0 / ESP-IDF 6.1`.
- `esp32-c5` uses `esp-idf-build PLATFORM=esp32-c5`. Flash limit `3,670,016` bytes. Toolchain `LDC 1.43.0 / ESP-IDF 6.1`.
- `esp32-c6` uses `esp-idf-build PLATFORM=esp32-c6`. Flash limit `3,670,016` bytes. Toolchain `LDC 1.43.0 / ESP-IDF 6.1`.
- `wt99p4c5-s1` uses `make esp-idf-build BOARD=wt99p4c5-s1`. Flash limit `3,145,728` bytes. Toolchain `LDC 1.43.0 / ESP-IDF 6.1`.
- `rp2350` uses `PLATFORM=rp2350`, raw `fw.bin`. Flash limit `4,194,304` bytes. Toolchain `1.43.0/14.2.1`.
- `devebox-h7xx-m` uses `PLATFORM=stm32h7 BOARD=devebox-h7xx-m`, raw `fw.bin`. Flash limit `2,097,152` bytes. Toolchain `1.43.0/14.2.1`.
- `bl808` uses `PLATFORM=bl808`, combined M0+D0 flash image and M0 static RAM. Flash limit `4,190,208` bytes. Toolchain `1.43.0/14.2.0`.
- `bk7231n` uses `PLATFORM=bk7231n`, deflate-packed flash image. Flash limit `1,083,040` bytes. Toolchain `1.43.0/14.2.1`.
- `rb760igs` uses `make BOARD=rb760igs`. Flash limit `16,515,072` bytes.

| Master SHA | Branch | windows-x64 | linux-x64 | pi | smart-v30 | waveshare-s3-din | esp32-c5 | esp32-c6 | wt99p4c5-s1 | rp2350 | devebox-h7xx-m | bl808 | bk7231n | rb760igs |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| [20b8f3dd:76](https://github.com/open-watt/openwatt/blob/20b8f3ddc5ed0802ba5a628874d04a9608b5fc42/docs/BINARY_SIZE.md#L76) | - | - | - | - | - | 3190272/150049 (1,004,032) | - | - | - | - | - | - | - | - |
| [20b8f3dd:77](https://github.com/open-watt/openwatt/blob/20b8f3ddc5ed0802ba5a628874d04a9608b5fc42/docs/BINARY_SIZE.md#L77) | - | - | - | - | - | 2831712/129561 (1,362,592) | - | - | - | - | - | - | - | - |
| [20b8f3dd:85](https://github.com/open-watt/openwatt/blob/20b8f3ddc5ed0802ba5a628874d04a9608b5fc42/docs/BINARY_SIZE.md#L85) | - | - | - | - | 1612576/91223 (156,896) | - | - | - | - | - | - | - | - | - |
| [20b8f3dd:94](https://github.com/open-watt/openwatt/blob/20b8f3ddc5ed0802ba5a628874d04a9608b5fc42/docs/BINARY_SIZE.md#L94) | - | - | - | - | - | - | - | - | - | - | - | - | 1078400/71764 (4,640) | - |
| [64fbda84:69](https://github.com/open-watt/openwatt/blob/64fbda8460acc358cdbfda1c533236573b64e0f4/docs/BINARY_SIZE.md#L69) | - | - | - | 5622160/494512 | - | - | - | - | - | - | - | - | - | - |
| [f44d1125:70](https://github.com/open-watt/openwatt/blob/f44d112527c2841766f41ae7f623ef2afba7b7de/docs/BINARY_SIZE.md#L70) | - | - | - | 5635616/494512 | - | - | - | - | - | - | - | - | - | - |
| [24946f5d:71](https://github.com/open-watt/openwatt/blob/24946f5daa62071b8c82e13c16c25ef0bce1cff5/docs/BINARY_SIZE.md#L71) | - | - | - | 5605168/483280 | - | - | - | - | - | - | - | - | - | - |
| [63d11e92:80](https://github.com/open-watt/openwatt/blob/63d11e9241ee5ca2a8b75b3438448823245f6e71/docs/BINARY_SIZE.md#L80) | - | - | - | - | - | 2868288/130621 (1,326,016) | - | - | - | - | - | - | - | - |
| [2e2056b2:81](https://github.com/open-watt/openwatt/blob/2e2056b22b49575fb0a5351acc17e3fd53ca6457/docs/BINARY_SIZE.md#L81) | - | - | - | - | - | 2893056/136247 (1,301,248) | - | - | - | - | - | - | - | - |
| [2e2056b2:90](https://github.com/open-watt/openwatt/blob/2e2056b22b49575fb0a5351acc17e3fd53ca6457/docs/BINARY_SIZE.md#L90) | - | - | - | - | 1671152/96793 (98,320) | - | - | - | - | - | - | - | - | - |
| [1ae88eba:83](https://github.com/open-watt/openwatt/blob/1ae88eba47a58f5f45f91bb354cf8b1f079d72a6/docs/BINARY_SIZE.md#L83) | - | - | - | - | - | 2903088/136079 (1,291,216) | - | - | - | - | - | - | - | - |
| [1ae88eba:91](https://github.com/open-watt/openwatt/blob/1ae88eba47a58f5f45f91bb354cf8b1f079d72a6/docs/BINARY_SIZE.md#L91) | - | - | - | - | - | - | 3195392/164903 (474,624) | - | - | - | - | - | - | - |
| [24db4d49:129](https://github.com/open-watt/openwatt/blob/24db4d498843716d0ffd98a7291a485b7c0db688/docs/BINARY_SIZE.md#L129) | - | - | - | - | - | - | - | - | 2371264/62622 (774,464) | - | - | - | - | - |
| [fc51b341:131](https://github.com/open-watt/openwatt/blob/fc51b341751f2cce80162816a1d8d6e6ed76b8ca/docs/BINARY_SIZE.md#L131) | - | - | - | - | - | - | - | - | 2408096/64252 (737,632) | - | - | - | - | - |
| [d305fda9:118](https://github.com/open-watt/openwatt/blob/d305fda90f190950b71d7c1c457a345f7cac8c9c/docs/BINARY_SIZE.md#L118) | - | - | - | - | - | - | - | - | - | 1593336/41236 (2,600,968) | - | - | - | - |
| [1b8cbb80:132](https://github.com/open-watt/openwatt/blob/1b8cbb80d797cdf362ea7d0ef3670286311837ba/docs/BINARY_SIZE.md#L132) | - | - | - | - | - | - | - | - | 2409152/64252 (736,576) | - | - | - | - | - |
| [fc5efe57](https://github.com/open-watt/openwatt/commit/fc5efe57b93fe27d440d57fdb510d687e187fa5c) | ow/esp32p4 | - | - | - | - | 2913664/139459 (1,280,640) | - | - | - | - | - | - | - | - |
| [6741c47a:85](https://github.com/open-watt/openwatt/blob/6741c47aaff1c36b2f0b73997e6f6dfae6a46f7b/docs/BINARY_SIZE.md#L85) | - | - | - | - | - | 2917648/139515 (1,276,656) | - | - | - | - | - | - | - | - |
| [0c83539b:86](https://github.com/open-watt/openwatt/blob/0c83539bb4dc5bfb53109e8764921e6e3f29233b/docs/BINARY_SIZE.md#L86) | - | - | - | - | - | 2917952/139547 (1,276,352) | - | - | - | - | - | - | - | - |
| [6741c47a:124](https://github.com/open-watt/openwatt/blob/6741c47aaff1c36b2f0b73997e6f6dfae6a46f7b/docs/BINARY_SIZE.md#L124) | - | - | - | - | 1676544/96376 (92,928) | - | - | - | - | - | - | - | - | - |
| [6741c47a:162](https://github.com/open-watt/openwatt/blob/6741c47aaff1c36b2f0b73997e6f6dfae6a46f7b/docs/BINARY_SIZE.md#L162) | - | - | - | - | - | - | - | - | - | 1597272/41456 (2,597,032) | - | - | - | - |
| [0c83539b:164](https://github.com/open-watt/openwatt/blob/0c83539bb4dc5bfb53109e8764921e6e3f29233b/docs/BINARY_SIZE.md#L164) | - | - | - | - | - | - | - | - | - | 1597768/41488 (2,596,536) | - | - | - | - |
| [d3c18354:173](https://github.com/open-watt/openwatt/blob/d3c183543d829faed530ccbbe0dbd69b2baf32fd/docs/BINARY_SIZE.md#L173) | - | - | - | - | - | - | - | - | - | - | - | - | - | 2762180/49640 (13,752,892) |
| [688912b2:174](https://github.com/open-watt/openwatt/blob/688912b252ad9750c42a537891b56083fbdcd727/docs/BINARY_SIZE.md#L174) | - | - | - | - | - | - | - | - | - | - | - | - | - | 2784052/51096 (13,731,020) |
| [3668968e:175](https://github.com/open-watt/openwatt/blob/3668968e89ff898d3ab4a45a9be9964d09c51f90/docs/BINARY_SIZE.md#L175) | - | - | - | - | - | - | - | - | - | - | - | - | - | 2787780/51096 (13,727,292) |
| [90183b31:176](https://github.com/open-watt/openwatt/blob/90183b31b0060fa180024f908ee37e922893bc0a/docs/BINARY_SIZE.md#L176) | - | - | - | - | - | - | - | - | - | - | - | - | - | 2783284/55208 (13,731,788) |
| [3668968e:176](https://github.com/open-watt/openwatt/blob/3668968e89ff898d3ab4a45a9be9964d09c51f90/docs/BINARY_SIZE.md#L176) | - | - | - | - | - | - | - | - | - | - | - | - | - | 2822632/56092 (13,692,440) |
| [3668968e:177](https://github.com/open-watt/openwatt/blob/3668968e89ff898d3ab4a45a9be9964d09c51f90/docs/BINARY_SIZE.md#L177) | - | - | - | - | - | - | - | - | - | - | - | - | - | 2822360/52028 (13,692,712) |
| [59ca6392:197](https://github.com/open-watt/openwatt/blob/59ca6392cd51a2e480cd91437e1f14e1db0c5729/docs/BINARY_SIZE.md#L197) | - | - | - | - | - | - | - | - | - | - | 1623936/58372 (473,216) | - | - | - |
| [3668968e:178](https://github.com/open-watt/openwatt/blob/3668968e89ff898d3ab4a45a9be9964d09c51f90/docs/BINARY_SIZE.md#L178) | - | - | - | - | - | - | - | - | - | - | - | - | - | 2824760/52044 (13,690,312) |
| [2b06b747:164](https://github.com/open-watt/openwatt/blob/2b06b7479fb7228a439c9d3a253e9d7feeaab208/docs/BINARY_SIZE.md#L164) | - | - | - | - | - | - | - | - | - | 1633316/46490 (2,560,988) | - | - | - | - |
| [2b06b747:198](https://github.com/open-watt/openwatt/blob/2b06b7479fb7228a439c9d3a253e9d7feeaab208/docs/BINARY_SIZE.md#L198) | - | - | - | - | - | - | - | - | - | - | 1650256/59588 (446,896) | - | - | - |
| [7176f060:200](https://github.com/open-watt/openwatt/blob/7176f060a57701b8ad6505509aa26309eb4cf0e7/docs/BINARY_SIZE.md#L200) | - | - | - | - | - | - | - | - | - | - | 1631616/58920 (465,536) | - | - | - |
| [7176f060:201](https://github.com/open-watt/openwatt/blob/7176f060a57701b8ad6505509aa26309eb4cf0e7/docs/BINARY_SIZE.md#L201) | - | - | - | - | - | - | - | - | - | - | 1637136/58920 (460,016) | - | - | - |
| [231331fd:165](https://github.com/open-watt/openwatt/blob/231331fd28efa24b49b0c7ae917708fb4c14fa8e/docs/BINARY_SIZE.md#L165) | - | - | - | - | - | - | - | - | - | 1638676/46890 (2,555,628) | - | - | - | - |
| [231331fd:200](https://github.com/open-watt/openwatt/blob/231331fd28efa24b49b0c7ae917708fb4c14fa8e/docs/BINARY_SIZE.md#L200) | - | - | - | - | - | - | - | - | - | - | 1657824/50444 (439,328) | - | - | - |
| [df16ac59:204](https://github.com/open-watt/openwatt/blob/df16ac598a8ed0c3c9d080897d11c4caf3acde38/docs/BINARY_SIZE.md#L204) | - | - | - | - | - | - | - | - | - | - | 1661480/50332 (435,672) | - | - | - |
| [df16ac59:186](https://github.com/open-watt/openwatt/blob/df16ac598a8ed0c3c9d080897d11c4caf3acde38/docs/BINARY_SIZE.md#L186) | - | - | - | - | - | - | - | - | - | - | - | 2621944/185722 (1,568,264) | - | - |
| [1368fddd:72](https://github.com/open-watt/openwatt/blob/1368fddd0a8a7d2d0227b2ef251bf019240d9e00/docs/BINARY_SIZE.md#L72) | - | - | - | 5813160/533792 | - | - | - | - | - | - | - | - | - | - |
| [e9d5ac75:167](https://github.com/open-watt/openwatt/blob/e9d5ac75beb9dcdfc7761f7273ba2e110f44b180/docs/BINARY_SIZE.md#L167) | - | - | - | - | - | - | - | - | - | 1663276/46780 (2,531,028) | - | - | - | - |
| [81885528:188](https://github.com/open-watt/openwatt/blob/81885528eb87601cb6594d37ff0436742afe22f6/docs/BINARY_SIZE.md#L188) | - | - | - | - | - | - | - | - | - | - | - | 2646184/186238 (1,544,024) | - | - |
| [1368fddd:190](https://github.com/open-watt/openwatt/blob/1368fddd0a8a7d2d0227b2ef251bf019240d9e00/docs/BINARY_SIZE.md#L190) | - | - | - | - | - | - | - | - | - | - | - | 2647864/186266 (1,542,344) | - | - |
| [81885528:207](https://github.com/open-watt/openwatt/blob/81885528eb87601cb6594d37ff0436742afe22f6/docs/BINARY_SIZE.md#L207) | - | - | - | - | - | - | - | - | - | - | 1686272/51100 (410,880) | - | - | - |
| [2de5b0d5](https://github.com/open-watt/openwatt/commit/2de5b0d55ad455286a503999fa5eae2e2daa9a8f) | ow/console-relay-room | - | - | - | - | - | - | - | - | 1664172/46812 (2,530,132) | - | - | - | - |
| [9f66b503](https://github.com/open-watt/openwatt/commit/9f66b503f1f0fe39b500aed1d278cf3a56414a81) | ow/ci-baremetal-parallel | - | - | - | - | - | - | - | - | - | - | 2646776/186110 (1,543,432) | - | - |
| [f0dea484:73](https://github.com/open-watt/openwatt/blob/f0dea4846ff36f1f679e52f881249cea570de0c1/docs/BINARY_SIZE.md#L73) | - | - | - | 5814504/533816 | - | - | - | - | - | - | - | - | - | - |
| [c2c6c045:74](https://github.com/open-watt/openwatt/blob/c2c6c045a61295ea07ee448bca39a1b46c229473/docs/BINARY_SIZE.md#L74) | - | - | - | 5790344/533784 | - | - | - | - | - | - | - | - | - | - |
| [984f9ad6:91](https://github.com/open-watt/openwatt/blob/984f9ad612f9a8d0f08e0da80ddf399473a8da8c/docs/BINARY_SIZE.md#L91) | - | - | - | - | - | 2976000/138507 (1,218,304) | - | - | - | - | - | - | - | - |
| [984f9ad6:196](https://github.com/open-watt/openwatt/blob/984f9ad612f9a8d0f08e0da80ddf399473a8da8c/docs/BINARY_SIZE.md#L196) | - | - | - | - | - | - | - | - | - | - | - | 2639768/186258 (1,550,440) | - | - |
| [984f9ad6:75](https://github.com/open-watt/openwatt/blob/984f9ad612f9a8d0f08e0da80ddf399473a8da8c/docs/BINARY_SIZE.md#L75) | - | - | - | 5782096/533848 | - | - | - | - | - | - | - | - | - | - |
| [984f9ad6:92](https://github.com/open-watt/openwatt/blob/984f9ad612f9a8d0f08e0da80ddf399473a8da8c/docs/BINARY_SIZE.md#L92) | - | - | - | - | - | 2985296/141871 (1,209,008) | - | - | - | - | - | - | - | - |
| [352da0d4:76](https://github.com/open-watt/openwatt/blob/352da0d4a766ced4174e9dd41f2198abe5422177/docs/BINARY_SIZE.md#L76) | - | - | - | 5802272/534536 | - | - | - | - | - | - | - | - | - | - |
| [352da0d4:94](https://github.com/open-watt/openwatt/blob/352da0d4a766ced4174e9dd41f2198abe5422177/docs/BINARY_SIZE.md#L94) | - | - | - | - | - | 2985552/141839 (1,208,752) | - | - | - | - | - | - | - | - |
| [beabfd9d:77](https://github.com/open-watt/openwatt/blob/beabfd9dc33a6b44f0b37a0ab502d42f44e74c43/docs/BINARY_SIZE.md#L77) | - | - | - | 5809728/534656 | - | - | - | - | - | - | - | - | - | - |
| [beabfd9d:78](https://github.com/open-watt/openwatt/blob/beabfd9dc33a6b44f0b37a0ab502d42f44e74c43/docs/BINARY_SIZE.md#L78) | - | - | - | 5805496/534656 | - | - | - | - | - | - | - | - | - | - |
| [ef902bf2:79](https://github.com/open-watt/openwatt/blob/ef902bf26116996155b8311ed969eac89f118efe/docs/BINARY_SIZE.md#L79) | - | - | - | 5820648/534856 | - | - | - | - | - | - | - | - | - | - |
| [e10f821e:77](https://github.com/open-watt/openwatt/blob/e10f821e07bda176dadef54ed5a510635db03c32/docs/BINARY_SIZE.md#L77) | - | - | - | 5805592/534664 | - | - | - | - | - | - | - | - | - | - |
| [beabfd9d:98](https://github.com/open-watt/openwatt/blob/beabfd9dc33a6b44f0b37a0ab502d42f44e74c43/docs/BINARY_SIZE.md#L98) | - | - | - | - | - | 2986928/141887 (1,207,376) | - | - | - | - | - | - | - | - |
| [bbb68594:81](https://github.com/open-watt/openwatt/blob/bbb68594abaee6d6e0a43a297735607a7204ed64/docs/BINARY_SIZE.md#L81) | - | - | - | 5815504/534896 | - | - | - | - | - | - | - | - | - | - |
| [d2180ebe:101](https://github.com/open-watt/openwatt/blob/d2180ebe3ae5c3bb967b9188a03757587d567bdb/docs/BINARY_SIZE.md#L101) | - | - | - | - | - | 2989952/141887 (1,204,352) | - | - | - | - | - | - | - | - |
| [0234377b:102](https://github.com/open-watt/openwatt/blob/0234377b098a0ba0f321382a6abe62e3438446c4/docs/BINARY_SIZE.md#L102) | - | - | - | - | - | 2991152/141871 (1,203,152) | - | - | - | - | - | - | - | - |
| [58142bdc:103](https://github.com/open-watt/openwatt/blob/58142bdcea547fa820f2dafa0e973b451b5bff35/docs/BINARY_SIZE.md#L103) | - | - | - | - | - | 2991872/141871 (1,202,432) | - | - | - | - | - | - | - | - |
| [e7cacce2:82](https://github.com/open-watt/openwatt/blob/e7cacce2ab33b8506df25dddb8bc0f794a0bacae/docs/BINARY_SIZE.md#L82) | - | - | - | 5785624/535000 | - | - | - | - | - | - | - | - | - | - |
| [e7cacce2:105](https://github.com/open-watt/openwatt/blob/e7cacce2ab33b8506df25dddb8bc0f794a0bacae/docs/BINARY_SIZE.md#L105) | - | - | - | - | - | 2992848/141871 (1,201,456) | - | - | - | - | - | - | - | - |
| [0f0aa885:106](https://github.com/open-watt/openwatt/blob/0f0aa88592f82d6843721ffb98467fa67d74200b/docs/BINARY_SIZE.md#L106) | - | - | - | - | - | 2993408/141887 (1,200,896) | - | - | - | - | - | - | - | - |
| [77786cc5:107](https://github.com/open-watt/openwatt/blob/77786cc522ed65e2bc300bfca0f5b3004157eed6/docs/BINARY_SIZE.md#L107) | - | - | - | - | - | 2993296/141887 (1,201,008) | - | - | - | - | - | - | - | - |
| [dd03ad5f:108](https://github.com/open-watt/openwatt/blob/dd03ad5f571c57240cc515a118b0a5895c87d59d/docs/BINARY_SIZE.md#L108) | - | - | - | - | - | 2995376/141887 (1,198,928) | - | - | - | - | - | - | - | - |
| [644c486a:83](https://github.com/open-watt/openwatt/blob/644c486a7d84ca68b2dd0f97fe0cd62ecbb7c7bd/docs/BINARY_SIZE.md#L83) | - | - | - | 5806984/534976 | - | - | - | - | - | - | - | - | - | - |
| [b8115d68:109](https://github.com/open-watt/openwatt/blob/b8115d68ffbcf551c1470db1474732087e778674/docs/BINARY_SIZE.md#L109) | - | - | - | - | - | 2997808/141887 (1,196,496) | - | - | - | - | - | - | - | - |
| [644c486a:111](https://github.com/open-watt/openwatt/blob/644c486a7d84ca68b2dd0f97fe0cd62ecbb7c7bd/docs/BINARY_SIZE.md#L111) | - | - | - | - | - | 2997824/141887 (1,196,480) | - | - | - | - | - | - | - | - |
| [b8140477:219](https://github.com/open-watt/openwatt/blob/b8140477e13738c18eb5ca7ede008c64431fab3f/docs/BINARY_SIZE.md#L219) | - | - | - | - | - | - | - | - | - | - | - | 2652920/186266 (1,537,288) | - | - |
| [ef38ee2f:84](https://github.com/open-watt/openwatt/blob/ef38ee2f2bd196c72ba6c812d3c008f78092cf76/docs/BINARY_SIZE.md#L84) | - | - | - | 5851368/534920 | - | - | - | - | - | - | - | - | - | - |
| [b8140477:112](https://github.com/open-watt/openwatt/blob/b8140477e13738c18eb5ca7ede008c64431fab3f/docs/BINARY_SIZE.md#L112) | - | - | - | - | - | 2998688/141887 (1,195,616) | - | - | - | - | - | - | - | - |
| [ef38ee2f:114](https://github.com/open-watt/openwatt/blob/ef38ee2f2bd196c72ba6c812d3c008f78092cf76/docs/BINARY_SIZE.md#L114) | - | - | - | - | - | 3015152/141887 (1,179,152) | - | - | - | - | - | - | - | - |
| [d3abf999:85](https://github.com/open-watt/openwatt/blob/d3abf999be92004038a065202355d925acdd3e90/docs/BINARY_SIZE.md#L85) | - | - | - | 5835512/534920 | - | - | - | - | - | - | - | - | - | - |
| [9208b285:86](https://github.com/open-watt/openwatt/blob/9208b2859fe92a7c12e5142606a5499d36d065f1/docs/BINARY_SIZE.md#L86) | - | - | - | 5831112/534920 | - | - | - | - | - | - | - | - | - | - |
| [ceb5554a:199](https://github.com/open-watt/openwatt/blob/ceb5554ae4603bf7f6bda77a6383ca0f87f455c5/docs/BINARY_SIZE.md#L199) | - | - | - | - | - | - | - | - | - | 1609548/46412 (2,584,756) | - | - | - | - |
| [c6e93df0](https://github.com/open-watt/openwatt/commit/c6e93df0b04b55bd8833af3a01c4b97b1e06e38b) | ow/modbus-in-place | - | - | - | - | - | - | - | - | 1609292/46412 (2,585,012) | - | - | - | - |
| [8a145cbd](https://github.com/open-watt/openwatt/commit/8a145cbdd1eba95baf6242f2e4dce11ad8d996fc) | codex/daily-solar-reconciliation | - | - | - | - | - | - | - | - | 1609500/46412 (2,584,804) | - | - | - | - |
| [cd7edf82](https://github.com/open-watt/openwatt/commit/cd7edf82043ab9e58cf77ad891482b0e5803bb1d) | todo/expr-relational-le-ge | 3887964/153592 | - | - | - | - | - | - | - | - | - | - | - | - |
| [f5217902:66](https://github.com/open-watt/openwatt/blob/f52179022ada3d1cc5d21e33767241cc2b2b0ab6/docs/BINARY_SIZE.md#L66) | - | 3888924/153592 | - | - | - | - | - | - | - | - | - | - | - | - |
| [f5217902:212](https://github.com/open-watt/openwatt/blob/f52179022ada3d1cc5d21e33767241cc2b2b0ab6/docs/BINARY_SIZE.md#L212) | - | - | - | - | - | - | - | - | - | 1609348/46412 (2,584,956) | - | - | - | - |
| [89ff4a6e](https://github.com/open-watt/openwatt/commit/89ff4a6ee0f6cc319e09cbe49b16ad61fd40cf8a) | codex/dhcp-validated-datagram | - | - | - | - | 3010784/- (1,183,520) | - | - | - | - | - | - | - | - |
| [6d6ca347:126](https://github.com/open-watt/openwatt/blob/6d6ca3475be576b27500dafad58db1de38d1d5e3/docs/BINARY_SIZE.md#L126) | - | - | - | - | - | 3004224/- (1,190,080) | - | - | - | - | - | - | - | - |
| [79b58c6d](https://github.com/open-watt/openwatt/commit/79b58c6d1c22c7c163f4c3e59ed6ab92d625a828) | codex/audit-visuald-project | 3878352/153592 | - | - | - | - | - | - | - | 1601716/46428 (2,592,588) | - | - | - | - |
| [c5c2e70b](https://github.com/open-watt/openwatt/commit/c5c2e70bfc7195c9ae688bd14074aa31b4513f82) | codex/application-pagepool-shutdown | - | - | - | 1740112/98312 (29,360) | - | - | - | - | 1601780/46440 (2,592,524) | - | - | - | - |
| [21434fbc:183](https://github.com/open-watt/openwatt/blob/21434fbc31b890c0413e8a5f195a979ee9eea200/docs/BINARY_SIZE.md#L183) | - | - | - | - | 1724368/98312 (45,104) | - | - | - | - | - | - | - | - | - |
| [21434fbc:242](https://github.com/open-watt/openwatt/blob/21434fbc31b890c0413e8a5f195a979ee9eea200/docs/BINARY_SIZE.md#L242) | - | - | - | - | - | - | - | - | - | 1540724/46440 (2,653,580) | - | - | - | - |
| [e33abad1:243](https://github.com/open-watt/openwatt/blob/e33abad1afe143aac1ce8299fd79a6ddd98ac243/docs/BINARY_SIZE.md#L243) | - | - | - | - | - | - | - | - | - | 1540788/46448 (2,653,516) | - | - | - | - |
| [e33abad1:244](https://github.com/open-watt/openwatt/blob/e33abad1afe143aac1ce8299fd79a6ddd98ac243/docs/BINARY_SIZE.md#L244) | - | - | - | - | - | - | - | - | - | 1535444/46448 (2,658,860) | - | - | - | - |
| [562bdf71:246](https://github.com/open-watt/openwatt/blob/562bdf71625f80e24c72280913d2e5b18d386276/docs/BINARY_SIZE.md#L246) | - | - | - | - | - | - | - | - | - | 1516572/46440 (2,677,732) | - | - | - | - |
| [562bdf71:247](https://github.com/open-watt/openwatt/blob/562bdf71625f80e24c72280913d2e5b18d386276/docs/BINARY_SIZE.md#L247) | - | - | - | - | - | - | - | - | - | 1509836/46440 (2,684,468) | - | - | - | - |
| [562bdf71:248](https://github.com/open-watt/openwatt/blob/562bdf71625f80e24c72280913d2e5b18d386276/docs/BINARY_SIZE.md#L248) | - | - | - | - | - | - | - | - | - | 1508444/46440 (2,685,860) | - | - | - | - |
| [096172ce](https://github.com/open-watt/openwatt/commit/096172cebcedd08197cf31e8bd5a19e66040c78c) | codex/embedded-code-size | - | - | - | - | - | - | - | - | 1535444/46440 (2,658,860) | - | - | - | - |
| [742d15fe](https://github.com/open-watt/openwatt/commit/742d15fe1d1a35600632e0cc2b51d871e892b31b) | codex/beken-id-storage | 3633210/154640 | 3775445/427496 | 5309393/556848 | 1680192/99608 (89,280) | 2852768/143391 (1,341,536) | - | - | - | 1454708/48020 (2,739,596) | 1473560/52180 (623,592) | 3440507/187734 (749,701) | 1086556/73140 (-3,516) | - |
| [94e5762c](https://github.com/open-watt/openwatt/commit/94e5762c5236c9c2a2560646d7414dfa0277797b) | codex/esp-idf-object-cache | - | - | - | 1680096/99624 (89,376) | 2852576/143439 (1,341,728) | 3116352/168813 (553,664) | 3100224/162171 (569,792) | - | 1454708/48020 (2,739,596) | 1473496/52188 (623,656) | 3440528/187734 (749,680) | 1086555/73140 (-3,515) | - |
| [1b3ac9b7](https://github.com/open-watt/openwatt/commit/1b3ac9b7f8d0765f6f652ea462a5a90dd5d47313) | codex/ci-size-ledger | 3633210/154640 | 3775477/427512 | 5309393/556848 | 1680096/99624 (89,376) | 2852576/143439 (1,341,728) | 3116352/168813 (553,664) | 3100224/162171 (569,792) | - | 1454708/48020 (2,739,596) | 1473560/52180 (623,592) | 3440531/187734 (749,677) | 1086556/73140 (-3,516) | - |
| [7589f6c6](https://github.com/open-watt/openwatt/commit/7589f6c6638bc303b27f0984c014f0d1f91f880c) | codex/ci-size-report-artifact | 3633210/154640 | 3775477/427512 | 5309393/556848 | 1680096/99624 (89,376) | 2852576/143439 (1,341,728) | 3116352/168813 (553,664) | 3100224/162171 (569,792) | 2334928/68070 (810,800) | 1454708/48020 (2,739,596) | 1473496/52188 (623,656) | 3440532/187734 (749,676) | 1086557/73140 (-3,517) | - |
| [19ee3103](https://github.com/open-watt/openwatt/commit/19ee3103d8d4304d9578c7a2a889a81859eb72a4) | codex/ci-artifact-node24 | 3633210/154640 | 3775477/427512 | 5309393/556848 | 1680096/99624 (89,376) | 2852576/143439 (1,341,728) | 3116352/168813 (553,664) | 3100224/162171 (569,792) | 2334928/68070 (810,800) | 1454708/48020 (2,739,596) | 1473560/52180 (623,592) | 3440504/187734 (749,704) | 1086556/73140 (-3,516) | - |
| [de72cc36](https://github.com/open-watt/openwatt/commit/de72cc369a910b4ba2c50d39ad9f621bb8792717) | codex/beken-safe-icf | 3633210/154640 | 3775445/427496 | 5309393/556848 | 1663216/99624 (106,256) | 2809568/143439 (1,384,736) | 3116352/168813 (553,664) | 3100224/162171 (569,792) | 2334928/68070 (810,800) | 1400036/48020 (2,794,268) | 1415656/52188 (681,496) | 3349307/187686 (840,901) | 1064055/73140 (18,985) | - |
| [350f5304](https://github.com/open-watt/openwatt/commit/350f5304763a7288f10b89709c9aba2de0fb245a) | codex/share-property-default-stubs | 3633210/154640 | 3775253/427512 | 5308841/556848 | 1662960/99624 (106,512) | 2809264/143439 (1,385,040) | 3116144/168813 (553,872) | 3100016/162171 (570,000) | 2334752/68070 (810,976) | 1400020/48020 (2,794,284) | 1415624/52188 (681,528) | 3344904/187734 (845,304) | 1064022/73140 (19,018) | - |
