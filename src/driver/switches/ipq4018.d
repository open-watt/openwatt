module driver.switches.ipq4018;

version (IPQ4018):

import urt.driver.ethernet : EthLinkInfo, EthSpeed;
import urt.driver.ipq4018.datapath : set_egress_ports;
import urt.driver.ipq4018.ess : ess_read, ess_write, mac_auto, mac_enable, mac_full_duplex, mac_link_up, mac_speed_mask, mac_status_register;
import urt.driver.timer : mtime_freq_hz, mtime_read;

import driver.switches : ForwardingDomain, SwitchDriver;

nothrow @nogc:

enum SwitchDriver switch_driver = SwitchDriver(port_mask, cpu_port, &configure);

bool poll_link(out EthLinkInfo info)
{
    bool up;
    foreach (i; cpu_port + 1 .. port_count)
    {
        const status = ess_read(mac_status_register(i));
        const speed = status & mac_speed_mask;
        if (!(status & mac_link_up) || speed > EthSpeed.max || (up && speed <= info.speed))
            continue;
        up = true;
        info = EthLinkInfo(cast(EthSpeed)speed, (status & mac_full_duplex) != 0);
    }
    return up;
}

private:

enum uint port_count = 6;
enum ubyte cpu_port = 0;
enum uint port_mask = (1u << port_count) - 1;
enum uint port_lookup = 0x660, lookup_stride = 12;
enum uint vlan_mode = 3u << 8, port_state = 7u << 16;
enum uint forwarding_state = 4u << 16, port_learning = 1u << 20;
enum uint flood_control = 0x624, address_table = 0x60c;
enum uint address_busy = 1u << 31, address_flush = 1;

bool configure(scope const(ForwardingDomain)[] domains)
{
    if (domains.length != 1)
        return false;
    const domain = domains[0];
    if (!wait_for_address_table())
        return false;

    // Stop forwarding first so no intermediate write joins ports across the old and new domains.
    foreach (i; 0 .. port_count)
    {
        const lookup = port_lookup + i * lookup_stride;
        ess_write(lookup, ess_read(lookup) & ~port_state);
    }

    ess_write(address_table, address_busy | address_flush);
    if (!wait_for_address_table())
        return false;

    ess_write(flood_control, domain.unknown_unicast | (domain.unknown_multicast << 8) | (domain.broadcast << 16) | (domain.unknown_multicast << 24));
    foreach (i; 0 .. port_count)
    {
        const lookup = port_lookup + i * lookup_stride;
        const retained = ess_read(lookup) & ~(port_mask | port_learning | port_state | vlan_mode);
        const learning = domain.learning ? port_learning : 0;
        ess_write(lookup, retained | (domain.members & ~(1u << i)) | forwarding_state | learning);
        if (i == cpu_port)
            continue;
        const status = mac_status_register(i);
        ess_write(status, ess_read(status) | mac_auto | mac_enable);
    }

    set_egress_ports(domain.members & ~(1u << cpu_port));
    return true;
}

bool wait_for_address_table()
{
    const start = mtime_read();
    while (ess_read(address_table) & address_busy)
        if (mtime_read() - start >= mtime_freq_hz / 100)
            return false;
    return true;
}
