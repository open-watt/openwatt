# Switch chips behind an Ethernet MAC

A SoC whose CPU MAC is wired to a managed switch: the switch is an object bound to a hardware
device, and each front port is an ordinary ethernet interface. The CPU port then has no interface.
First target: MT7621 GE1 to the MT7530 CPU port on the MikroTik hEX S (ether1..ether5 are MT7530
ports 0..4; sfp1 is GE2 through the PHY at MDIO 7 and is not a switch port). Delete this file once
everything in it has run on hardware.

## Model

```text
/interface/switch add name=switch1 device=switch0 port-names=ether1,ether2,ether3,ether4,ether5
```

- **Devices.** A device name is what the platform calls the thing. Every MAC is an ethernet device
  (`ge1`, `ge2`, or `eth0` where the platform names none), and one with more than one front port has a
  switch device too (`switch0`). Unnamed means the first device of the class.
- **Two ways to use it.** An ethernet interface on the switch's MAC is the CPU port: every front port
  is connected in hardware, as on an unmanaged switch, and its link is always up. A switch object
  makes each front port an interface instead. `system.conf` chooses by creating one or the other.
  The first to open has the switch, and the other fails to start. Without the `eth_switch` module
  there is only the ethernet interface. `platforms/routerboot/plain` has the built-in configuration
  for that build and `switched` the one for a build with the module.
- **Switch** (`/interface/switch`, `driver.baremetal.eth_switch`, module `eth_switch`). Not an
  interface. Starting, it resolves its device and checks every port name before it touches anything:
  it fails with a status that says why if the device is unknown, is not a switch or is held by
  another switch, if there are more names than ports, or if a port name is empty, is not a legal
  name, is repeated or belongs to an interface it does not own. Then it binds one
  `/interface/ethernet` to each front port (`eth_ports(mac)`), creating the ones it does not own yet
  already bound, so a port never exists as a plain interface.
- **Ownership.** The switch keeps the ports it created, and a port is bound while it has a device.
  Only its switch binds it, and the switch never adopts an interface it did not create. Stopping,
  the switch unbinds its ports: they keep their configuration but are invalid, never a plain
  interface on another MAC. Starting again it rebinds the ports whose names it still uses and
  destroys the rest; destroyed, it destroys them all. A port the operator removes restarts the
  switch, which creates it again.
- **Ports** are created with the switch, in `system.conf`, so every later config line can name
  them. They are not dynamic: the saved configuration carries the properties set on them (address
  override, comment) under their names; its create line is refused because the port exists, and
  its set lines apply. `disabled` is the exception: a port comes up enabled after a reboot.
- **A naked port is isolated**: it forwards only to and from the CPU.
- **Bridge offload.** The switch maps bridges onto port groups: the ports of one running bridge
  without VLAN filtering share a group, numbered after the first of them, and a port in no bridge is
  group 0. It hands the whole map to `eth_set_port_groups` and recomputes it when bridge membership
  or `vlan-filtering` changes, when a bridge starts or stops, and when the switch does. A port that
  closes drops out of its group's forwarding inside the driver.
- **LAGs.** A LAG in a bridge joins the group through its active member while only one carries
  traffic, and the switch recomputes the groups when that changes. Its standby members stay
  standalone. Several active members would need a trunk in the chip, so the whole bridge then
  forwards in software. Keeping only the LAG's ports standalone is not enough: the hAP ac2's chip
  has one address table and drops a frame that a standalone port receives for an address learned on
  a grouped port.
- **Hardware domains.** Each bridge member carries a hardware domain, 0 for none. The switch sets
  the ports it has grouped to its own domain once the chip has accepted the groups. The bridge
  neither forwards nor floods a frame received on a member of a domain to another member of that
  domain; frames from the local stack and from other members still go to each grouped port. A chip
  that refuses the groups is set back to standalone ports and the bridge forwards in software; if it
  refuses that too, the switch restarts.

## urt

`urt.driver.ethernet` keeps the port as the handle: `EthPort {mac, port}` opens, sends, receives
and reports link, and the tag format and register map never leave the platform driver.
`eth_name(mac)` is the device name of a MAC, `eth0` where the backend does not name its own, and
`eth_switch_name(mac)` that of the switch behind it. Port `eth_ports(mac)` of a switch is the CPU's
own. The front ports are isolated until something opens; opening the CPU port joins them and closing
it parts them again. It and the front ports never open together, and the front ports open only after
`eth_set_port_groups`, so a configuration that separates them never joins them on the way up.
`eth_set_port_groups(mac, groups)` takes the complete forwarding state, one group per front port. A
closed port, and a port alone in its group, is standalone. A change flushes the learned addresses. If
the flush fails, the call fails with the ports confined to the peers their old and new groups share,
and the next call flushes again; the switch object then tries standalone ports, and restarts if that
fails too. A driver must not let a group forward the reserved addresses, 01-80-C2-00-00-00 to -0F.

The MT7530 follows what Linux's mt7530 driver does for a VLAN-unaware bridge. A grouped port runs
in fallback mode with learning on and a port matrix of the CPU and its open peers; a standalone
port runs in port-matrix mode with learning off and a matrix of the CPU alone. Every port has
PVID 0 and is transparent to tags, and one VLAN 0 entry (independent learning, FID 1, every port
a member) serves all groups, so they share an address table and only the matrix separates them.
The CPU port learns only while the ports are joined. A group change flushes every learned address in
the chip. Traps send 802.1X PAE frames and the reserved addresses -00 to -03 and -0E to the CPU
alone. The chip has no trap for the others, so each is a static entry in VLAN 0 for the CPU port.

## Boards

| Board | Chip | Front ports |
|---|---|---|
| hEX S | MT7621, MT7530 | ether1..5 are MT7530 ports 0..4 |
| hAP ax2 | IPQ6010 PPE, QCA8075 | ether1..5 are PPE ports 5..1 |
| hAP ac2 | IPQ4018 ESS, QCA8075 | ether1..5 are ESS ports 5..1 |

A Qualcomm switch takes its groups at any time and applies them once it is up.

By default ether1 is the WAN with a DHCP client, and ether2..5 are one bridge with a DHCP server,
so first boot programs one group. On the hAP ac2 both Wi-Fi access points join that bridge, which
forwards between them and the jacks in software.

## Hardware status

Run on the hEX S, the hAP ax2 and the hAP ac2 with ether2 and ether3 cabled to a PC:

- frames cross a group both ways, tagged and untagged, between a gigabit link and a 100 Mb/s one, and
  known unicast does not reach the CPU;
- a jack taken out of the bridge or put in another bridge is cut off, and comes back when it returns;
- the group survives a switch restart;
- a frame to each reserved address, 01-80-C2-00-00-00 to -0F, tagged or untagged, reaches the CPU
  from its own jack and no other jack.

On the two hAPs, a disabled jack is also cut off, and the bridge's own address answers on the jack that
asked and on no other. Not run on any board: ether4, ether5 and a 10 Mb/s link.

What the hAP ax2 driver takes from the QSDK U-Boot `ipq6018_edma.c`/`ipq6018_ppe.c`, nss-dp `edma_v1`
or qca-ssdk `hppe` without proof:

- that a frame to one port bypasses lookup, VSI membership and PORT_BRIDGE_CTRL isolation, which is
  inferred; no source states it. It uses the port's unicast queue, and RouterBOOT's queue and
  scheduler tables are trusted as they are;
- VSIs 6 to 10: no reservation of them was found, and what RouterBOOT does with them is unknown.
  VSI_TBL should read back a bridged pair at PPE 0x061800 + 0x10 * (6 + the lower port's index):
  word 0 holds both ports and the CPU in every byte, word 1 has bits 0 and 3, learning, set;
- the FDB flush (FDB_TBL_OP type 4) when groups change, and that its result count tells a failure;
- that entry 0 of APP_CTRL, which the reserved address rule takes, held nothing RouterBOOT needs.

What the hAP ac2 driver takes from OpenWrt's qca8k, ipqess and essedma without proof:

- that a frame sent to one port bypasses lookup and the lookup members, which is inferred; no source
  states it;
- that a frame sent to all five ports at once, which is how the CPU port sends, needs nothing more;
  OpenWrt's ipqess does it without DSA;
- the address flush of one port, ATU function 5 with a port (`qca8k_port_fast_age`);
- `ether4` and `ether5` as ESS ports 2 and 1 (OpenWrt `qcom-ipq4018-hap-ac2.dts` with
  `707-arm-dts-ipq4019-add-switch-node.patch`).
