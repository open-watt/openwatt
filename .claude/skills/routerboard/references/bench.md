# Netboot and recovery

## Start the listeners

1. Confirm the wired interface and the board's full factory MAC. Check who owns the board and whether another listener already serves it. Use the board's RouterBOOT-facing Ethernet port, usually `ether1` on these bench units. Keep other boards safe by scoping replies to the full MAC and serving the image only to its intended temporary address.
2. Verify the board's `kernel`, hash, and known-good recovery image. Use a host IP on the wired subnet and an unused temporary loader IP. The runtime may obtain a different DHCP address.
3. Start BOOTP and TFTP on the wired host. The repo helper accepts the full MAC as its last argument even though it calls the argument a prefix.

   ```text
   python -u tools/netboot/netboot.py <kernel-path> <wired-host-ip> <temporary-loader-ip> <full-factory-mac>
   ```

   Look for both listening messages. This helper responds to BOOTP requests and ignores DHCP requests carrying a message type. Check the loader protocol if all observed requests are DHCP. If the UDP socket helper misses requests on Windows, capture on the wired NIC and use a board-scoped listener on that interface. Retain the owner PID and log paths so cleanup targets only the listeners started for this run.
4. Choose the software or physical trigger from the skill. Capture BOOTP request and offer, TFTP request and block progress, final ACK, runtime DHCP or ARP, and the console banner.

## Read the failure

| Last evidence | Check next |
| --- | --- |
| No BOOTP request | Board power, wired link and port, reset sequence, boot mode, and interface capture. |
| Request without an offer | MAC filter, host interface and permissions, another listener, and BOOTP versus DHCP. |
| Offer without a TFTP request | Offered address, boot file name, host address, wired path, and possible competing offers. |
| TFTP stops mid-transfer | Last acknowledged block, retransmissions, transfer peer, and host pacing. Stage a fresh verified session before asking for another gesture. |
| Final ACK without console | Runtime IP and MAC, DHCP/ARP, UART or available netconsole, and diagnostic LED stage. A complete copy can still fail to start. |

For recovery, serve the exact known-good kernel for that board and compare the post-boot console and traffic against the baseline. A board confirmed in persistent Ethernet mode can normally recover with a power cycle while its listener is ready. A board running from flash-first may need a software one-shot or the physical Etherboot gesture. Stop your listeners after verification or handoff.
