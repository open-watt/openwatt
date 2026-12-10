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

## urt

`urt.driver.ethernet` keeps the port as the handle: `EthPort {mac, port}` opens, sends, receives
and reports link, and the tag format and register map never leave the platform driver.
`eth_name(mac)` is the device name of a MAC: `switch<k>` for the k-th MAC with front ports, the
backend's name for a single-port MAC that has one, `eth<mac>` otherwise.
