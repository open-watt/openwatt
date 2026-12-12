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

- **Devices.** A device name is what the platform calls the thing, or `<class><n>` where the
  platform has only indices. A MAC with more than one front port is a switch device (`switch0`),
  never an ethernet device: an ethernet interface that names it does not validate. A single-port
  MAC is an ethernet device (`ge2`, or `eth<n>`). Unnamed means the first device of the class.
- **Switch** (`/interface/switch`, `driver.baremetal.eth_switch`, module `eth_switch`). Not an
  interface. Starting, it resolves its device and checks every port name before it touches
  anything: it fails with a status that says why if the device is unknown, is not a switch or is
  held by another switch, if two ports would share a name, or if a name belongs to an interface
  it does not own. Then it binds one `/interface/ethernet` to each front port (`eth_ports(mac)`),
  creating the ones it does not own yet already bound, so a port never exists as a plain
  interface.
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
  without VLAN filtering share a group, numbered after the lowest port, and a port in no bridge or
  alone in one is group 0. It hands the whole map to `eth_set_port_groups` and recomputes it when
  bridge membership or `vlan-filtering` changes, when a bridge starts or stops, and when the
  switch does. A port that closes drops out of its group's forwarding inside the driver.
- **Hardware domains.** Each bridge member carries a hardware domain, 0 for none. The switch sets
  its grouped ports to its own domain once the chip has accepted the groups. The bridge neither
  forwards nor floods a frame received on a member of a domain to another member of that domain;
  frames from the local stack and from other members still go to each grouped port. A chip that
  refuses the groups is set back to standalone ports and the bridge forwards in software; if it
  refuses that too, the switch restarts.

## urt

`urt.driver.ethernet` keeps the port as the handle: `EthPort {mac, port}` opens, sends, receives
and reports link, and the tag format and register map never leave the platform driver.
`eth_name(mac)` is the device name of a MAC: `switch<k>` for the k-th MAC with front ports, the
backend's name for a single-port MAC that has one, `eth<mac>` otherwise.
`eth_set_port_groups(mac, groups)` takes the complete forwarding state, one group per front port,
and answers `unsupported` where the backend has none.

The MT7530 follows what Linux's mt7530 driver does for a VLAN-unaware bridge. A grouped port runs
in fallback mode with learning on and a port matrix of the CPU and its open peers; a standalone
port runs in port-matrix mode with learning off and a matrix of the CPU alone. Every port has
PVID 0 and is transparent to tags, and one VLAN 0 entry (independent learning, FID 1, every port
a member) serves all groups, so they share an address table and only the matrix separates them.
The CPU port never learns. A group change flushes every learned address in the chip. Frames to
the reserved addresses the chip can trap (01-80-C2-00-00-00 to -03, -0E) and 802.1X PAE frames go
to the CPU alone, so a group does not forward what a software bridge would not.

On a hEX S a standalone port and a group of two have exchanged traffic with another switch, each
frame attributed to its own port; two bridges have stayed apart: a DHCP client on one leased from
the server on the other only while a cable joined them; and a group of two carried a lease and
unicast between two other switches while its ports counted only the broadcasts. Still to check: a
port in no bridge sees none of a group's traffic; the bridge's own address answers from every member; a port leaving a bridge is isolated
again; VLAN-tagged frames cross a group unchanged; an LLDP or STP frame sent into one grouped
port reaches the CPU and no other port; the five ports come up once each at boot with no failed
open in the log, and survive the switch being disabled and enabled.

## Boards

| Board | Chip | Front ports | State |
|---|---|---|---|
| hEX S | MT7621, MT7530 | ether1..5 are MT7530 ports 0..4 | Standalone ports, two groups and forwarding within a group run on hardware. |
| hAP ax2 | IPQ6010 PPE, QCA8075 | ether1..5 are PPE ports 5..1 | Front ports, their jack order, two groups and forwarding within a group run on hardware. |
| hAP ac2 | IPQ4018 ESS, QCA8075 | ether1..5 are ESS ports 5..1 | Front ports, two groups and forwarding within a group run on hardware. |

A Qualcomm MAC is `switch0`. Its switch takes its groups at any time and applies them once it is
up, a closed port and a port alone in its group count as standalone, and a group change is applied
whatever its address flush reports: `flush-failures` on the switch counts the flushes that reported
failure.

The hAP defaults bridge nothing: each jack is a naked port with its own DHCP client, so first boot
programs no group. Check on a hAP ax2 and a hAP ac2, in order: on the ac2 the ports come up within
a second or two of boot; each jack links alone and reports its own speed; `ether1..5` are the jacks
so labelled; DHCP completes on each jack alone (transmit and receive on that port); `rx-dropped`
stays still on every port (it climbs on all of them if receive attribution is wrong); a frame sent
on one port leaves no other jack; two naked jacks do not reach each other. Then bridge two jacks by
hand: `flush-failures` stays 0, on the ax2 VSI_TBL reads back the pair (PPE 0x061800 + 0x10 * (6 +
the lower port's index): word 0 holds both ports and the CPU in every byte, word 1 has bits 0 and
3, learning, set), the two forward with the bridge's forward counters still, their broadcasts still
arrive attributed to the source port, a third jack sees none of it, disabling one of the two cuts
it off from the other, and a jack taken out of the bridge stops receiving its unicast at once.
