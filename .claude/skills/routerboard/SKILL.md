---
name: routerboard
description: Build, RAM-netboot, recover, and qualify OpenWatt on MikroTik RouterBOARD hardware, especially the hEX S, hAP ac², and hAP ax². Use for RouterBOOT boot modes, netboot=1, BOOTP/TFTP bench tests, and board-specific flash or cold-boot work.
---

# OpenWatt on RouterBOARD

Confirm the physical board, factory MAC, current firmware, and bench owner before touching a live device. Start with the working console and `/system/sysinfo`. Keep the last working kernel and its boot logs available for recovery. Coordinate with anyone using the board or the wired listeners.

| Board | OpenWatt `BOARD=` | Platform |
| --- | --- | --- |
| hEX S (RB760iGS) | `rb760igs` | `mt7621` |
| hAP ac² | `hap-ac2` | `ipq4018` |
| hAP ax² | `hap-ax2` | `ipq6010` |

## Choose a boot path

- **OpenWatt with netboot support.** Stage the image and listener first, then run `/system/reboot netboot=1`. This arms RouterBOOT for one Ethernet boot and restarts the board. It can write the RouterBOOT settings sector. A board already set to persistent `ethernet` keeps that setting and needs no settings write. If OpenWatt reports that it could not arm netboot, treat the reboot as unconfirmed and check the live console.
- **OpenWatt boot-mode commands.** `/system/boot-mode` reads the saved setting. `/system/boot-mode mode=<mode>` writes it without rebooting. `ethernet` requests a network image every time, `ethernet-once` tries once and returns to flash-first, `flash` boots installed firmware, and `flash-then-ethernet` uses the network if flash boot fails. Use persistent Ethernet on a bench board when the user wants it. After read-back, a normal reboot or power cycle should request the image.
- **Build support.** The merged OpenWatt RouterBOOT implementation provides these commands on the hEX S and hAP ac². Older or reduced builds may lack them. The hAP ax² can RAM-netboot via RouterBOOT. Check the running build before assuming any OpenWatt command can write its boot settings.
- **RouterOS.** With authorized console access, inspect `/system routerboard settings print`. The RouterOS one-shot value is `boot-device=try-ethernet-once-then-nand` under `/system routerboard settings set`. Reboot after the listener is ready. Use RouterOS `boot-device=ethernet` for persistent Ethernet when requested. [MikroTik RouterBOARD settings](https://help.mikrotik.com/docs/spaces/ROS/pages/40992878/RouterBOARD).
- **Physical fallback.** Ask for RES/WPS or Reset only after verifying the image and a listener scoped to the board. Follow the model's Etherboot LED sequence. Releasing at an earlier indication can reset configuration or enable CAPs mode. Holding Reset before power-on can select backup RouterBOOT too. [MikroTik RouterBOOT reset behavior](https://help.mikrotik.com/docs/spaces/ROS/pages/136839241/RouterBOOT).

## Build and test

Build from the intended OpenWatt checkout and uRT pin with `make BOARD=<board> CONFIG=release`. Serve `bin/<platform>_<board>_release/kernel`. The board build checks the hAP RouterBOOT ELF format. `tools/check-routerboot-elf.py` can recheck ac² with entry `0` or ax² with entry `0x01100000`. Check the hEX S kernel with a MIPS ELF reader. Record the commit, build ID, and SHA-256 when qualifying a release.

For BOOTP/TFTP operation and recovery, read [Netboot and recovery](references/bench.md). For persistent installation or recovery of installed firmware, read [Flash and cold boot](references/flash.md).

Count transfer and execution separately. Acknowledge a successful transfer only after the final TFTP ACK. Qualify execution by checking management connectivity, build ID, MAC or node identity, and traffic appropriate to the test. For one-shot verification, read the boot mode before and after the round trip. A CLI disconnect or a dark USR LED alone gives no boot verdict.

Batch experiments to minimize gestures. Establish inherited or known-good traffic and send a stage report before a risky network change. Recheck management after each trial. Before trying a change that can disable Ethernet, prove the recovery route and keep the recovery listener ready. For diagnostic images, set a documented repeating USR pattern for the last reached stage when network reporting fails.
