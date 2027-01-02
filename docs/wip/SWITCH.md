# Switch chips behind an Ethernet MAC

A SoC whose CPU MAC is wired to a managed switch: the switch is an object bound to a hardware
device, and each front port is an ordinary ethernet interface. The CPU port has no interface. First
target: MT7621 GE1 to the MT7530 CPU port on the MikroTik hEX S (ether1..ether5 are MT7530 ports
0..4; sfp1 is GE2 through the PHY at MDIO 7 and is not a switch port). Delete this file when the
work has run on hardware; what remains open is in TODO.md.

## Model

```text
/interface/switch add name=switch1 device=switch0 port-names=ether1,ether2,ether3,ether4,ether5
```

- **Devices.** A device name is what the platform calls the thing. A MAC with more than one front
  port is a switch device (`switch0`), never an ethernet device: an ethernet interface that names it
  does not validate. A single-port MAC is an ethernet device (`ge2`, or `eth0` where the platform
  names none). Unnamed means the first device of the class.
- **Switch** (`/interface/switch`, `driver.baremetal.eth_switch`, module `eth_switch`). Not an
  interface. Starting, it resolves its device and checks every port name before it touches anything:
  it fails with a status that says why if the device is unknown, is not a switch or is held by
  another switch, if there are more names than ports, or if a port name is empty, is not a legal
  name, is repeated or belongs to an interface it does not own. Then it binds one
  `/interface/ethernet` to each front port (`eth_ports(mac)`), creating the ones it does not own yet
  already bound, so a port never exists as a plain interface.
- **Ownership.** A port records the switch that created it and is bound while it has a device.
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
- **Hardware domains.** Each bridge member carries a hardware domain, 0 for none. The switch sets
  the ports it has grouped to its own domain once the chip has accepted the groups. The bridge
  neither forwards nor floods a frame received on a member of a domain to another member of that
  domain; frames from the local stack and from other members still go to each grouped port. A chip
  that refuses the groups is set back to standalone ports and the bridge forwards in software; if it
  refuses that too, the switch restarts.

## urt

`urt.driver.ethernet` keeps the port as the handle: `EthPort {mac, port}` opens, sends, receives
and reports link, and the tag format and register map never leave the platform driver.
`eth_name(mac)` is the device name of a MAC, `eth0` where the backend does not name its own.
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
The CPU port never learns. A group change flushes every learned address in the chip. Traps
send 802.1X PAE frames and the reserved addresses -00 to -03 and -0E to the CPU alone. The chip has
no trap for the others, so each is a static entry in VLAN 0 for the CPU port.

## Boards

| Board | Chip | Front ports |
|---|---|---|
| hEX S | MT7621, MT7530 | ether1..5 are MT7530 ports 0..4 |
| hAP ax2 | IPQ6010 PPE, QCA8075 | ether1..5 are PPE ports 5..1 |
| hAP ac2 | IPQ4018 ESS, QCA8075 | ether1..5 are ESS ports 5..1 |

A Qualcomm switch takes its groups at any time and applies them once it is up.

By default ether1 is the WAN with a DHCP client, and ether2..5 are one bridge with a DHCP server,
so first boot programs one group.

## Not proven on hardware

An earlier version of the switch object and the port groups forwarded within a group on all three
boards. This version has run on the two hAPs, with one jack cabled: it boots, survives a switch
restart and group changes, and passes the reserved addresses to the CPU. To check on each board:

- the five ports come up once each at boot with no failed open in the log, within a second or two on
  the hAP ac2, and survive the switch being disabled and enabled;
- `ether1..5` are the jacks so labelled, each links alone and reports its own speed, and DHCP
  completes on each alone;
- a frame sent on one port leaves no other jack, and two naked jacks do not reach each other;
- two bridged jacks forward with the bridge's forward counters still, and their broadcasts arrive
  attributed to the source port;
- two bridges stay apart, and a jack in no bridge sees none of a group's traffic;
- the bridge's own address answers from every member;
- disabling one of two bridged jacks cuts it off from the other, and a jack taken out of the bridge
  stops receiving its unicast at once;
- VLAN-tagged frames cross a group unchanged;
- a frame to each reserved address, 01-80-C2-00-00-00 to -0F, tagged and untagged, sent into one
  grouped port reaches the CPU, attributed to that port, and no other port.

What the hAP ax2 driver takes from the QSDK U-Boot `ipq6018_edma.c`/`ipq6018_ppe.c`, nss-dp `edma_v1`
or qca-ssdk `hppe` without proof:

- that a frame to one port bypasses lookup, VSI membership and PORT_BRIDGE_CTRL isolation, which is
  inferred; no source states it. It uses the port's unicast queue, and RouterBOOT's queue and
  scheduler tables are trusted as they are;
- VSIs 6 to 10: no reservation of them was found, and what RouterBOOT does with them is unknown.
  VSI_TBL should read back a bridged pair at PPE 0x061800 + 0x10 * (6 + the lower port's index):
  word 0 holds both ports and the CPU in every byte, word 1 has bits 0 and 3, learning, set;
- the FDB flush (FDB_TBL_OP type 4) when groups change, and that its result count tells a failure;
- the reserved address table and the APP_CTRL rule that redirects its addresses to the CPU. The rule
  takes entry 0, whatever RouterBOOT left there.

What the hAP ac2 driver takes from OpenWrt's qca8k, ipqess and essedma without proof:

- that a frame sent to one port bypasses lookup and the lookup members, which is inferred; no source
  states it;
- isolation of two naked jacks from each other. The flood destinations in GLOBAL_FW_CTRL1 stay at
  every port (`0x3f3f3f3f`), where mainline qca8k floods to the CPU alone, so isolation rests on the
  ingress port's lookup members masking them;
- the address flush of one port, ATU function 5 with a port (`qca8k_port_fast_age`);
- `ether2` and `ether5` as ESS ports 4 and 1 (OpenWrt `qcom-ipq4018-hap-ac2.dts` with
  `707-arm-dts-ipq4019-add-switch-node.patch`).
