# Flash and cold boot

Choose deliberately between a volatile OpenWatt RAM boot, a RouterBOOT settings change, an installed OpenWatt image, and a RouterOS reinstall. A TFTP transfer of OpenWatt's board `kernel` loads RAM. The boot-mode commands change RouterBOOT settings. Firmware installation needs a board-specific installer and boot image format.

| Board | Installed firmware evidence and workflow |
| --- | --- |
| hEX S | This bench unit has booted installed OpenWatt from SPI NOR. The firmware area follows the RouterBOOT region and uses a YAFFS-style layout. The experimental updater writes a RouterBOOT boot-image record through the firmware filesystem and checks it before reboot. Check the active branch's installer and rollback support before using it. Stock master still tracks qualification of the install and update path. |
| hAP ac² | Use the board's RAM `kernel` for routine OpenWatt work. A changed boot mode and an installed-flash cold boot are separate checks. The repo tracks cold boot from installed OpenWatt as unverified. |
| hAP ax² | Use the board's RAM `kernel` for OpenWatt tests. NAND access and the physical boot NOR configuration layout need qualification before an OpenWatt installer or persistent boot-mode writer can rely on them. |

Find the current board status in OpenWatt's `TODO.md` under the RouterBOARD entries, the board profile under `platforms/<platform>/boards/<board>/`, and `src/driver/boards/routerboot/package.d` for settings behavior.

## Prepare an authorized OpenWatt install

- Verify model, storage type, firmware location and extent, erase geometry, image wrapper, and the exact branch's install command. Keep a readable backup of the original firmware and settings. Preserve RouterBOOT itself, factory identity and calibration data, and settings outside the intended operation.
- Prove RAM recovery with the known-good image before starting a persistent write. Use the installer for the board and read back and validate the result before rebooting. The RAM ELF alone is insufficient evidence of the correct on-flash layout.
- Qualify cold boot separately. Power-cycle in a flash-capable mode with test BOOTP/TFTP listeners stopped so a RAM load cannot satisfy the test. Verify the installed build ID, management, and traffic. If Ethernet came up only after RAM netboot, investigate loader-dependent initialization before claiming cold-boot support.

## Restore RouterOS

MikroTik Netinstall is the vendor reinstall path. Follow the current guide for the board's architecture, RouterOS package, and reset or Etherboot entry. Back up settings and use an isolated wired connection. Netinstall can erase existing firmware and configuration depending on selected options. Use the OpenWatt BOOTP/TFTP flow for RAM experiments and the vendor procedure when a RouterOS reinstall is intended. [MikroTik Netinstall guide](https://help.mikrotik.com/docs/spaces/ROS/pages/24805390/Netinstall).
