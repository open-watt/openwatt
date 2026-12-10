module driver.switches.ipq6010;

version (HapAx2):

import urt.driver.qualcomm.timer : GenericTimer;
import urt.driver.ethernet : EthLinkInfo, EthSpeed;
import urt.driver.ipq6010.mdio : mdio_clock_running, mdio_read;

import driver.switches : ForwardingDomain, SwitchDriver;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum SwitchDriver switch_driver = SwitchDriver((1u << (copper_ports + 1)) - 1, 0, &configure);

bool init()
{
    _timer = GenericTimer.from_cpu();
    return _timer.frequency && find_qca8075();
}

bool poll_link(out EthLinkInfo info)
{
    bool up;
    immutable base = _phy_base;
    foreach (phy; base .. _phy_end)
    {
        EthLinkInfo copper;
        immutable online = read_copper_link(phy, copper);
        configure_copper_mac(phy - base + 1, online, copper);
        if (online && (!up || copper.speed > info.speed))
        {
            up = true;
            info = copper;
        }
    }
    return up;
}

private:

enum uint copper_ports = 5;

__gshared GenericTimer _timer;
__gshared ubyte _phy_base, _phy_end;

bool configure(scope const(ForwardingDomain)[] domains)
{
    // The bring-up backend supports one shared domain with no learned FDB entries.
    if (domains.length != 1 || domains[0].learning)
        return false;
    const domain = domains[0];
    // Use a separate forwarding domain from RouterBOOT's VSIs 2 through 5.
    enum uint vsi = 6;
    enum uint vsi_entry = 0x061800 + 0x10 * vsi;
    enum uint vsi_learning = (1 << 0) | (1 << 3);
    enum uint vsi_valid = 1 << 9, vsi_id = 0x1f << 10;
    enum uint stp_state = 3, forwarding = 3;
    enum uint bridge_learning = 0x3f, bridge_isolation = 0xff << 8, bridge_tx = 1 << 16;

    write(vsi_entry, domain.members | (domain.unknown_unicast << 8) | (domain.unknown_multicast << 16) | (domain.broadcast << 24));
    update(vsi_entry + 4, vsi_learning, 0);
    foreach (port; 0u .. copper_ports + 1)
    {
        immutable vp = 0x201000 + 0x10 * port;
        immutable first = read(vp);
        immutable second = read(vp + 4);
        immutable last = read(vp + 8);
        write(vp, first);
        write(vp + 4, (second & ~(vsi_valid | vsi_id)) | vsi_valid | (vsi << 10));
        write(vp + 8, last); // Commits VP table writes.

        update(0x060100 + 4 * port, stp_state, forwarding);
        update(0x060300 + 4 * port, bridge_learning | bridge_isolation | bridge_tx, (domain.members << 8) | bridge_tx);
    }
    return true;
}

bool find_qca8075()
{
    if (!mdio_clock_running())
        return false;
    uint consecutive;
    foreach (phy; 0u .. 32u)
    {
        ushort high, low;
        if (!mdio_read(_timer, phy, 2, high) || !mdio_read(_timer, phy, 3, low))
            return false;
        consecutive = ((cast(uint)high << 16) | low) == 0x004d_d0b1 ? consecutive + 1 : 0;
        if (consecutive == copper_ports)
        {
            _phy_end = cast(ubyte)(phy + 1);
            _phy_base = cast(ubyte)(_phy_end - copper_ports);
            return true;
        }
    }
    return false;
}

bool read_copper_link(uint phy, out EthLinkInfo info)
{
    enum ushort link_status = 1 << 2, resolved = 1 << 11, full_duplex = 1 << 13;
    ushort bmsr, status;
    // The first read clears a latched link loss. The second samples current state.
    if (!mdio_read(_timer, phy, 1, bmsr) || !mdio_read(_timer, phy, 1, bmsr) || !(bmsr & link_status) || bmsr == ushort.max)
        return false;
    if (!mdio_read(_timer, phy, 0x11, status) || !(status & resolved) || status == ushort.max || (status >> 14) > EthSpeed.s1000m)
        return false;
    info = EthLinkInfo(cast(EthSpeed)(status >> 14), (status & full_duplex) != 0);
    return true;
}

void configure_copper_mac(uint port, bool up, const ref EthLinkInfo info)
{
    immutable gmac = 0x001000 + 0x200 * (port - 1);
    enum uint mac_enable = 3, duplex = 1 << 4, speed_mask = 3;
    if (up)
        update(gmac + 4, speed_mask, info.speed);
    update(gmac, mac_enable | duplex, up ? mac_enable | (info.full_duplex ? duplex : 0) : 0);
}

enum size_t ppe_base = 0x3a00_0000;

uint read(uint offset) => volatileLoad(cast(uint*)(ppe_base + offset));

void write(uint offset, uint value)
{
    volatileStore(cast(uint*)(ppe_base + offset), value);
}

void update(uint offset, uint mask, uint value)
{
    immutable current = read(offset);
    immutable next = (current & ~mask) | value;
    if (next != current)
        write(offset, next);
}
