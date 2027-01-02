module router.iface.bridge_snooping;

version (bridge_snooping):

import urt.array;
import urt.attribute : noinline, optStrategy;
import urt.endian : bigEndianToNative;
import urt.time;
import urt.util : log2;

import router.iface.mac;
import router.iface.packet;

nothrow @nogc:


struct MulticastSnoop
{
nothrow @nogc:

    enum max_entries = 512;

    struct Entry
    {
        uint group;         // the last four bytes of its MAC, or 0 for a multicast router
        uint expiry;
        ushort domain;      // VLAN, and bit 12 for IPv6
        ubyte port;
    }

    const(Entry)[] entries() const pure
        => _entries[];

    void clear()
    {
        _entries.clear();
    }

    // a bit for each port, which ports 32 apart share
    uint flood_ports(const(Packet)* packet, ubyte src_port, ushort vlan)
    {
        uint now = coarse(packet.creation_time);
        IPView ip = parse_ip(packet);
        uint group = packet.eth.dst.b[2 .. 6].bigEndianToNative!uint;
        ushort domain = cast(ushort)(vlan | ip.v6 << 12);

        uint routers, members;
        for (size_t i = _entries.length; i-- > 0;)
        {
            ref const Entry e = _entries[i];
            if (now >= e.expiry)
                _entries.remove_swap_last(i);
            else if (e.domain == domain)
            {
                uint port = 1u << (e.port & 31);
                if (!e.group)
                    routers |= port;
                else if (e.group == group)
                    members |= port;
            }
        }

        if (ip.payload.length && ip.protocol == (ip.v6 ? 58 : 2))
        {
            if (uint ports = learn(ip, domain, src_port, routers, now))
                return ports;
        }
        return routers && members && now >= _settled ? routers | members : uint.max;
    }

    // steps of half a second to a second, which don't wrap for decades
    static uint coarse(MonoTime time) pure
        => cast(uint)(time.ticks >> time_shift);

    static ulong seconds_left(ref const Entry e, uint now) pure
        => (ulong(e.expiry - now) << time_shift) / one_second;

private:
    enum ulong one_second = 1.seconds.ticks;
    enum uint time_shift = log2(one_second);
    enum uint timeout = cast(uint)(260.seconds.ticks >> time_shift) + 2;    // RFC 3376 8.4, rounded up

    enum ubyte igmp_query     = 0x11;
    enum ubyte igmp_v1_report = 0x12;
    enum ubyte igmp_v2_report = 0x16;
    enum ubyte igmp_leave     = 0x17;
    enum ubyte igmp_v3_report = 0x22;
    enum ubyte mld_query      = 130;
    enum ubyte mld_v1_report  = 131;
    enum ubyte mld_done       = 132;
    enum ubyte mld_v2_report  = 143;

    Array!Entry _entries;
    uint _settled;

@noinline @optStrategy("optsize"):

    // returns 0 if the message is not about membership
    uint learn(ref const IPView ip, ushort domain, ubyte port, uint routers, uint now)
    {
        const(ubyte)[] msg = ip.payload;
        size_t size = ip.v6 ? 16 : 4;
        uint count = 1;
        bool old;
        switch (msg[0])
        {
            case igmp_query, mld_query:
                // hosts only answer an MLD query from a link-local address
                if (!ip.v6 || ip.packet[8] == 0xFE)
                {
                    if (!routers)
                        _settled = now + timeout;
                    refresh(0, domain, port, now);
                }
                return uint.max;
            case igmp_v1_report, igmp_v2_report, mld_v1_report:
                // the one group is where a record would have it
                old = true;
                if (ip.v6)
                    msg = msg[4 .. $];
                break;
            case igmp_v3_report, mld_v2_report:
                count = msg[6 .. 8].bigEndianToNative!ushort;
                msg = msg[8 .. $];
                break;
            case igmp_leave, mld_done:
                count = 0;
                break;
            default:
                return 0;
        }
        while (count-- && msg.length >= 4 + size)
        {
            uint sources = msg[2 .. 4].bigEndianToNative!ushort;
            // odd types are include-mode, a leave when they name no source
            if (old || sources || !(msg[0] & 1))
            {
                // 224.0.0.0/24 and the all-nodes group must always flood, and so must whatever shares their MACs
                uint group = msg[size .. size + 4][0 .. 4].bigEndianToNative!uint;
                uint low = ip.v6 ? group : group & 0x7F_FFFF;
                if (low >= (ip.v6 ? 2 : 256))
                    refresh(ip.v6 ? group : low | 0x5E00_0000, domain, port, now);
            }
            size_t length = 4 + size + sources * size + msg[1] * 4;
            if (length > msg.length)
                break;
            msg = msg[length .. $];
        }
        // a host that hears another's report withholds its own, and its port would never be learned
        return routers ? routers : uint.max;
    }

    void refresh(uint group, ushort domain, ubyte port, uint now)
    {
        foreach (ref e; _entries)
        {
            if (e.group == group && e.domain == domain && e.port == port)
            {
                e.expiry = now + timeout;
                return;
            }
        }
        // what doesn't fit would be cut off, so flood until the next query and learn afresh
        if (_entries.length == max_entries)
            clear();
        ref Entry e = _entries.push_back();
        e.group = group;
        e.expiry = now + timeout;
        e.domain = domain;
        e.port = port;
    }
}

bool may_be_dhcp_server(const(Packet)* packet)
{
    IPView ip = parse_ip(packet);
    return ip.protocol == 17 && (!ip.payload.length || ip.payload[0 .. 2].bigEndianToNative!ushort == (ip.v6 ? 547 : 67));
}


private:

struct IPView
{
    const(ubyte)[] packet;
    const(ubyte)[] payload;     // empty if under 8 bytes
    ubyte protocol = 17;        // UDP without a payload when cut short, 0 when not IP or a later fragment
    bool v6;
}

IPView parse_ip(const(Packet)* packet)
{
    IPView view;
    if (packet.type != PacketType.ethernet)
    {
        view.protocol = 0;
        return view;
    }
    const(ubyte)[] ip = cast(const(ubyte)[])packet.data;
    ushort ether_type = packet.eth.ether_type;
    if (packet.has_inline_vlan_tag)
    {
        if (ip.length < 4)
            return view;
        ether_type = ip[2 .. 4].bigEndianToNative!ushort;
        ip = ip[4 .. $];
    }
    view.packet = ip;
    view.v6 = ether_type == EtherType.ip6;

    size_t offset = 40;
    ubyte next;
    if (view.v6)
    {
        if (ip.length < 40)
            return view;
        next = ip[6];
        while (next == 0 || next == 43 || next == 44 || next == 60)     // options, routing, fragment
        {
            if (ip.length < offset + 8)
                return view;
            size_t length = 8;
            if (next != 44)
                length += ip[offset + 1] * 8;
            else if (ip[offset + 2] | (ip[offset + 3] & 0xF8))
            {
                view.protocol = 0;
                return view;
            }
            next = ip[offset];
            offset += length;
        }
    }
    else if (ether_type == EtherType.ip4)
    {
        if (ip.length < 20)
            return view;
        offset = (ip[0] & 0x0F) * 4;
        if (!((ip[6] & 0x1F) | ip[7]))
            next = ip[9];
    }
    view.protocol = next;
    if (ip.length >= offset + 8)
        view.payload = ip[offset .. $];
    return view;
}


unittest
{
    enum ubyte v2_report = 0x16, v3_report = 0x22, query = 0x11, mld_report = 143, mld_query = 130;
    static immutable ubyte[4] none;
    MulticastSnoop snoop;
    StackPacket p;
    MonoTime now = MonoTime(1_000_000_000_000);
    ushort vlan;

    uint flood(const(ubyte)[] ip, ubyte port, MACAddress dst = MACAddress.init)
    {
        ref frame = p.init!Ethernet(ip, now);
        frame.dst = dst;
        frame.ether_type = ip[0] == 0x60 ? EtherType.ip6 : EtherType.ip4;
        return snoop.flood_ports(&p.packet, port, vlan);
    }

    uint send4(ubyte port, ubyte type, ubyte[4] group)
    {
        ubyte[28] ip;
        ip[0] = 0x45;
        ip[3] = ip.length;
        ip[9] = type ? 2 : 17;
        ip[20] = type;
        ip[24 .. 28] = group[];
        return flood(ip[], port, MACAddress(0x01, 0x00, 0x5E, group[1] & 0x7F, group[2], group[3]));
    }

    // MLD sits behind a hop-by-hop header
    uint send6(ubyte port, ubyte type, ubyte[4] low, ubyte source = 0xFE)
    {
        ubyte[76] ip;
        ip[0] = 0x60;
        ip[5] = ip.length - 40;
        ip[7] = 1;
        ip[8] = source;
        ip[40] = type ? 58 : 17;
        ip[48] = type;
        if (type == mld_report)
        {
            ip[55] = 1;
            ip[56] = 4;
            ip[60] = 0xFF;
            ip[72 .. 76] = low[];
        }
        return flood(ip[], port, MACAddress(0x33, 0x33, low[0], low[1], low[2], low[3]));
    }

    static immutable ubyte[4] group = [239, 1, 2, 3];
    static immutable ubyte[4] group6 = [0, 1, 0, 3];

    // everything floods until a querier has been heard and its listeners have had time to answer
    assert(send4(2, v2_report, group) == uint.max && send4(0, 0, group) == uint.max);
    assert(send4(1, query, none) == uint.max);
    assert(send4(2, v2_report, group) == 0b10);
    now = now + 130.seconds;
    send4(1, query, none);
    send4(2, v2_report, group);
    now = now + 129.seconds;
    assert(send4(0, 0, group) == uint.max);
    now = now + 3.seconds;
    assert(send4(0, 0, group) == 0b110);
    assert(send4(0, 0, [239, 9, 9, 9]) == uint.max);

    send4(1, query, none);
    send4(2, v2_report, group);

    // groups that share a MAC with the local control block are never masked
    assert(send4(3, v2_report, [239, 128, 0, 251]) == 0b10 && send4(0, 0, [224, 0, 0, 251]) == uint.max);

    // an IPv4 querier says nothing about MLD listeners, nor does a query no host would answer
    assert(send6(3, mld_report, group6) == uint.max && send6(0, 0, group6) == uint.max);
    send6(6, mld_query, none, 0);
    assert(send6(3, mld_report, group6) == uint.max);
    send6(4, mld_query, none);
    assert(send6(3, mld_report, group6) == 0b10000 && send6(3, mld_report, [0, 0, 0, 1]) == 0b10000);

    // nor does a querier speak for another VLAN
    vlan = 7;
    assert(send4(5, v2_report, group) == uint.max);
    send4(6, query, none);
    assert(send4(5, v2_report, group) == 0b1000000);
    vlan = 0;

    void keep_alive()
    {
        now = now + 132.seconds;
        send4(1, query, none);
        send4(2, v2_report, group);
        send6(4, mld_query, none);
        send6(3, mld_report, group6);
        vlan = 7;
        send4(6, query, none);
        send4(5, v2_report, group);
        vlan = 0;
    }
    keep_alive();
    keep_alive();
    assert(send4(0, 0, group) == 0b110);
    assert(send6(0, 0, group6) == 0b11000 && send6(0, 0, [0, 0, 0, 1]) == uint.max);
    vlan = 7;
    assert(send4(0, 0, group) == 0b1100000);
    vlan = 0;

    // ports 32 apart share a bit
    assert(send4(38, v2_report, group) == 0b10 && send4(0, 0, group) == 0b1000110);

    // a silent listener's port expires, and everything floods once the querier is silent too
    keep_alive();
    keep_alive();
    assert(send4(0, 0, group) == 0b110);
    now = now + 262.seconds;
    assert(send4(0, 0, group) == uint.max && snoop.entries.length == 0);

    // a full table starts again, and floods until a query has been answered
    send4(1, query, none);
    foreach (i; 1 .. MulticastSnoop.max_entries)
    {
        ubyte[4] filler = [239, 2, cast(ubyte)(i >> 8), cast(ubyte)i];
        send4(3, v2_report, filler);
    }
    assert(snoop.entries.length == MulticastSnoop.max_entries);
    now = now + 200.seconds;
    send4(3, v2_report, group);
    assert(snoop.entries.length == 1 && send4(2, v2_report, group) == uint.max);
    send4(1, query, none);
    now = now + 100.seconds;
    send4(1, query, none);
    send4(2, v2_report, group);
    assert(send4(0, 0, group) == uint.max);
    now = now + 162.seconds;
    assert(send4(0, 0, group) == 0b110);
    snoop.clear();

    // an MLDv1 report
    ubyte[64] old6;
    old6[0] = 0x60;
    old6[5] = 24;
    old6[6] = 58;
    old6[8] = 0xFE;
    old6[40] = 131;
    old6[48] = 0xFF;
    old6[61 .. 64] = group6[1 .. 4];
    flood(old6[], 2);
    assert(snoop.entries.length == 1 && snoop.entries[0].group == 0x10003);
    snoop.clear();

    // a leave, then a record claiming more sources than the report holds
    ubyte[52] report;
    report[0] = 0x45;
    report[3] = report.length;
    report[9] = 2;
    report[20] = v3_report;
    report[27] = 3;
    report[28] = 3;
    report[32 .. 36] = group[];
    report[36] = 4;
    report[39] = 9;
    report[40 .. 44] = 239;
    report[44] = 4;
    report[48 .. 52] = 238;
    flood(report[], 1);
    assert(snoop.entries.length == 1);
    report[39] = 0;
    flood(report[], 1);
    assert(snoop.entries.length == 2);
    foreach (n; 1 .. report.length)
        flood(report[0 .. n], 1);
    assert(snoop.entries.length == 2);
}

unittest
{
    bool suspect(const(ubyte)[] ip, EtherType type)
    {
        StackPacket p;
        p.init!Ethernet(ip).ether_type = type;
        return may_be_dhcp_server(&p.packet);
    }

    ubyte[28] v4;
    v4[0] = 0x45;
    v4[3] = v4.length;
    v4[9] = 17;
    v4[21] = 67;
    assert(suspect(v4[], EtherType.ip4));
    v4[21] = 68;
    assert(!suspect(v4[], EtherType.ip4));

    // cut short
    foreach (n; 0 .. v4.length)
        assert(suspect(v4[0 .. n], EtherType.ip4));

    // a later fragment is no use without the first
    v4[7] = 1;
    v4[21] = 67;
    assert(!suspect(v4[], EtherType.ip4));
    assert(!suspect(v4[], EtherType.arp));

    // UDP behind each extension header a host would accept
    static immutable ubyte[4] extensions = [0, 43, 60, 44];
    foreach (extension; extensions)
    {
        ubyte[56] v6;
        v6[0] = 0x60;
        v6[5] = 16;
        v6[6] = extension;
        v6[40] = 17;
        v6[48] = 2;
        v6[49] = 35;
        assert(suspect(v6[], EtherType.ip6));
        v6[49] = 34;
        assert(!suspect(v6[], EtherType.ip6));
        foreach (n; 0 .. v6.length)
            assert(suspect(v6[0 .. n], EtherType.ip6));
        if (extension == 44)
        {
            // a host ignores the reserved byte where the others keep their length
            v6[41] = 9;
            v6[49] = 35;
            assert(suspect(v6[], EtherType.ip6));
            v6[43] = 8;
            assert(!suspect(v6[], EtherType.ip6));
        }
        else
        {
            v6[41] = 9;
            assert(suspect(v6[], EtherType.ip6));
        }
    }
}
