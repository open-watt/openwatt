module router.iface.igmp_snooping;

version (igmp_snooping):

import urt.array;
import urt.time;

import router.iface.bridge : ip_upper_layer;
import router.iface.mac;
import router.iface.packet;

nothrow @nogc:


enum Duration membership_timeout  = 260.seconds;    // RFC 3376 group membership interval
enum Duration router_port_timeout = 255.seconds;    // RFC 3376 other querier present interval


// Group membership learned from IGMP/MLD control traffic crossing a bridge. Ports are bridge member indices.
struct MulticastSnoop
{
nothrow @nogc:

    struct PortEntry
    {
        ubyte port;
        MonoTime expiry;
    }

    struct Group
    {
        ulong address;      // the bridge's universal dst address of the group (mac | vlan | type)
        Array!PortEntry members;
    }

    // Learns members from reports and router ports from queries. Returns true for IGMP/MLD control frames, which
    // must flood rather than be masked by the tables they build. `dst_address` is the frame's destination as the
    // bridge keys it; groups carried in the payload take its vlan and type.
    bool snoop(const(Packet)* packet, ubyte src_port, bool learn, ulong dst_address)
    {
        MonoTime now = packet.creation_time;
        if (now >= _next_sweep)
            sweep(now);

        ubyte protocol;
        ushort ether_type;
        const(ubyte)[] msg = ip_upper_layer(packet, ether_type, protocol);
        ulong domain = dst_address & ~0xFFFF_FFFF_FFFF;

        if (ether_type == EtherType.ip4 && protocol == 2)
        {
            if (msg.length < 8)
                return false;
            if (!learn)
                return true;
            switch (msg[0])
            {
                case 0x11:      // query
                    mark_router_port(src_port, now);
                    break;
                case 0x12:      // v1 report
                case 0x16:      // v2 report
                    join(group_key_v4(msg[4 .. 8], domain), src_port, now);
                    break;
                case 0x22:      // v3 report
                    snoop_records!(4, 8)(msg, domain, src_port, now);
                    break;
                default:        // leave: expiry handles departure
                    break;
            }
            return true;
        }

        if (ether_type == EtherType.ip6 && protocol == 58)
        {
            if (msg.length < 8)
                return false;
            switch (msg[0])
            {
                case 130:       // query
                    if (learn)
                        mark_router_port(src_port, now);
                    return true;
                case 131:       // MLDv1 report
                    if (learn && msg.length >= 24)
                        join(group_key_v6(msg[8 .. 24], domain), src_port, now);
                    return true;
                case 132:       // done: expiry handles departure
                    return true;
                case 143:       // MLDv2 report
                    if (learn)
                        snoop_records!(16, 20)(msg, domain, src_port, now);
                    return true;
                default:
                    return false;
            }
        }

        return false;
    }

    // The registered group, or null to flood.
    const(Group)* lookup(ulong dst_address) const
    {
        foreach (ref g; _groups[])
        {
            if (g.address == dst_address)
                return &g;
        }
        return null;
    }

    bool forwards_to(ref const Group group, size_t port) const
    {
        foreach (ref m; group.members[])
            if (m.port == port)
                return true;
        foreach (ref r; _router_ports[])
            if (r.port == port)
                return true;
        return false;
    }

    // Bridge members reindex when one leaves: drop its entries and shift the ports above it down.
    void remove_port(size_t port)
    {
        drop_port(_router_ports, port);
        for (size_t i = _groups.length; i > 0; --i)
        {
            drop_port(_groups[i - 1].members, port);
            if (_groups[i - 1].members.length == 0)
                _groups.remove_swap_last(i - 1);
        }
    }

    int opApply(scope int delegate(ref const Group g) nothrow @nogc dg) const
    {
        foreach (ref g; _groups[])
        {
            if (int r = dg(g))
                return r;
        }
        return 0;
    }

    void clear()
    {
        _groups.clear();
        _router_ports.clear();
    }

private:

    Array!Group _groups;
    Array!PortEntry _router_ports;
    MonoTime _next_sweep;

    void join(ulong key, ubyte port, MonoTime now)
    {
        if (!key)
            return;
        foreach (ref g; _groups[])
        {
            if (g.address != key)
                continue;
            refresh(g.members, port, now + membership_timeout);
            return;
        }
        ref Group g = _groups.push_back();
        g.address = key;
        g.members ~= PortEntry(port, now + membership_timeout);
    }

    void mark_router_port(ubyte port, MonoTime now)
    {
        refresh(_router_ports, port, now + router_port_timeout);
    }

    // IGMPv3 and MLDv2 reports share a record layout and differ only in address size
    void snoop_records(size_t addr_len, size_t record_len)(const(ubyte)[] msg, ulong domain, ubyte port, MonoTime now)
    {
        size_t n = msg[6] << 8 | msg[7];
        size_t offset = 8;
        foreach (_; 0 .. n)
        {
            if (msg.length < offset + record_len)
                return;
            ubyte rec_type = msg[offset];
            size_t sources = msg[offset + 2] << 8 | msg[offset + 3];
            // exclude-mode and allow records are joins, and so is include with sources; include with no sources is
            // a leave, which expiry handles
            bool is_join = rec_type == 2 || rec_type == 4 || rec_type == 5 || ((rec_type == 1 || rec_type == 3) && sources > 0);
            if (is_join)
            {
                const(ubyte)[] group = msg[offset + 4 .. offset + 4 + addr_len];
                static if (addr_len == 4)
                    join(group_key_v4(group, domain), port, now);
                else
                    join(group_key_v6(group, domain), port, now);
            }
            offset += record_len + sources * addr_len + msg[offset + 1] * 4;
        }
    }

    void sweep(MonoTime now)
    {
        _next_sweep = now + 30.seconds;
        for (size_t i = _groups.length; i > 0; --i)
        {
            expire(_groups[i - 1].members, now);
            if (_groups[i - 1].members.length == 0)
                _groups.remove_swap_last(i - 1);
        }
        expire(_router_ports, now);
    }

    static void refresh(ref Array!PortEntry entries, ubyte port, MonoTime expiry)
    {
        foreach (ref e; entries[])
        {
            if (e.port == port)
            {
                e.expiry = expiry;
                return;
            }
        }
        entries ~= PortEntry(port, expiry);
    }

    static void expire(ref Array!PortEntry entries, MonoTime now)
    {
        for (size_t i = entries.length; i > 0; --i)
        {
            if (now >= entries[i - 1].expiry)
                entries.remove_swap_last(i - 1);
        }
    }

    static void drop_port(ref Array!PortEntry entries, size_t port)
    {
        for (size_t i = entries.length; i > 0; --i)
        {
            if (entries[i - 1].port == port)
                entries.remove_swap_last(i - 1);
            else if (entries[i - 1].port > port)
                --entries[i - 1].port;
        }
    }
}


private:

ulong group_key_v4(const(ubyte)[] group, ulong domain)
{
    // 224.0.0.0/24 is never snooped: local segment control groups always flood
    if (group[0] == 224 && group[1] == 0 && group[2] == 0)
        return 0;
    return MACAddress(0x01, 0x00, 0x5E, group[1] & 0x7F, group[2], group[3]).ul | domain;
}

ulong group_key_v6(const(ubyte)[] group, ulong domain)
    => MACAddress(0x33, 0x33, group[12], group[13], group[14], group[15]).ul | domain;


unittest
{
    enum ulong eth = ulong(PacketType.ethernet) << 60;
    static immutable ubyte[4] group_a = [239, 1, 2, 3];
    static immutable ubyte[4] group_local = [224, 0, 0, 251];
    static immutable ubyte[16] group_v6 = [0xFF, 0x05, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 3];
    MulticastSnoop snoop;

    ubyte[28] report;
    report[0] = 0x45;
    report[9] = 2;
    report[20] = 0x16;
    report[24 .. 28] = group_a[];
    StackPacket p;
    p.init!Ethernet(report[]).ether_type = EtherType.ip4;

    assert(snoop.snoop(&p.packet, 2, true, eth));
    auto g = snoop.lookup(MACAddress(0x01, 0x00, 0x5E, 1, 2, 3).ul | eth);
    assert(g && snoop.forwards_to(*g, 2) && !snoop.forwards_to(*g, 1));

    report[24 .. 28] = group_local[];
    assert(snoop.snoop(&p.packet, 2, true, eth));
    assert(snoop.lookup(MACAddress(0x01, 0x00, 0x5E, 0, 0, 251).ul | eth) is null);

    ubyte[28] query;
    query[0] = 0x45;
    query[9] = 2;
    query[20] = 0x11;
    p.init!Ethernet(query[]).ether_type = EtherType.ip4;
    assert(snoop.snoop(&p.packet, 1, true, eth));
    assert(snoop.forwards_to(*g, 1) && !snoop.forwards_to(*g, 0));

    // MLDv2 report behind a hop-by-hop header joins ff05::1:3 on port 3
    ubyte[76] mld;
    mld[0] = 0x60;
    mld[6] = 0;
    mld[40] = 58;
    mld[48] = 143;
    mld[55] = 1;
    mld[56] = 2;
    mld[60 .. 76] = group_v6[];
    p.init!Ethernet(mld[]).ether_type = EtherType.ip6;
    assert(snoop.snoop(&p.packet, 3, true, eth));
    auto g6 = snoop.lookup(MACAddress(0x33, 0x33, 0, 1, 0, 3).ul | eth);
    assert(g6 && snoop.forwards_to(*g6, 3));

    // port 2 leaving the bridge takes its membership with it and port 3 becomes port 2
    snoop.remove_port(2);
    assert(snoop.lookup(MACAddress(0x01, 0x00, 0x5E, 1, 2, 3).ul | eth) is null);
    g6 = snoop.lookup(MACAddress(0x33, 0x33, 0, 1, 0, 3).ul | eth);
    assert(g6 && snoop.forwards_to(*g6, 2) && !snoop.forwards_to(*g6, 3));
}
