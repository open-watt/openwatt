module router.iface.bridge_snooping;

version (bridge_snooping):

import urt.array;
import urt.endian : bigEndianToNative;
import urt.hash : internet_checksum;
import urt.time;
import urt.util : max;

import router.iface.address_table : is_multicast_address;
import router.iface.mac;
import router.iface.packet;

nothrow @nogc:


struct MulticastSnoop
{
nothrow @nogc:

    enum max_ports = 64;
    enum max_groups = 256;

    struct PortEntry
    {
        ubyte port;
        MonoTime expiry;
    }

    // a VLAN's querier is kept as a group too, with its routers as members, under a unicast address
    struct Group
    {
        ulong address;
        MonoTime settled;
        Array!PortEntry members;
    }

    const(Group)[] groups() const pure
        => _groups[];

    void clear()
    {
        _groups.clear();
        _refusals_end = MonoTime();
    }

    void remove_port(ubyte port)
    {
        for (size_t i = _groups.length; i-- > 0;)
        {
            if (!drop_port(_groups[i].members, port))
                _groups.remove_swap_last(i);
        }
    }

    ulong flood_ports(const(Packet)* packet, ubyte src_port, ulong address)
    {
        MonoTime now = packet.creation_time;
        if (now >= _next_sweep)
            sweep(now);

        IPView ip;
        bool readable = parse_ip(packet, ip);
        bool v6 = ip.ether_type == EtherType.ip6;
        ulong domain = address & ~0xFFFF_FFFF_FFFF;
        ulong querier_address = domain | (v6 ? 2 : 0);
        Group* querier = find(querier_address);
        ulong routers = querier && querier.settled != unsettled ? port_mask(querier.members) : ulong.max;

        const(ubyte)[] msg = ip.payload;
        if (readable && msg.length >= 8 && ip.protocol == (v6 ? 58 : 2))
        {
            uint type = msg[0] | v6 << 8;
            switch (type)
            {
                case igmp_query:
                case mld_query:
                    Duration window;
                    if (is_intact(ip) && is_general_query(ip, window))
                    {
                        // a router refused for lack of room is unknown until it queries again
                        MonoTime settled = now < _refusals_end ? unsettled : now + window;
                        if (querier && querier.settled == unsettled)
                            querier.settled = settled;
                        refresh(querier_address, src_port, settled, now + router_timeout);
                    }
                    return ulong.max;
                case igmp_v1_report:
                case igmp_v2_report:
                case igmp_v3_report:
                case mld_v1_report:
                case mld_v2_report:
                    if (!is_intact(ip))
                        return ulong.max;
                    if (type == igmp_v3_report || type == mld_v2_report)
                        join_records(msg, v6 ? 16 : 4, domain, src_port, now);
                    else if (!v6)
                        join(msg[4 .. 8], domain, src_port, now);
                    else if (msg.length >= 24)
                        join(msg[8 .. 24], domain, src_port, now);
                    break;
                case igmp_leave:
                case mld_done:
                    break;
                default:
                    goto data;
            }
            // a host that hears another's report withholds its own, and its port would never be learned
            return routers;
        }

    data:
        if (querier && now >= querier.settled)
        {
            Group* group = find(address);
            if (group && now >= group.settled)
                return port_mask(group.members) | routers;
        }
        return ulong.max;
    }

private:
    enum Duration membership_timeout = 260.seconds;     // RFC 3376 8.4
    enum Duration router_timeout = 255.seconds;         // RFC 3376 8.5
    enum MonoTime unsettled = MonoTime(ulong.max);

    // MLD types are ICMPv6 types with bit 8 set
    enum uint igmp_query     = 0x11;
    enum uint igmp_v1_report = 0x12;
    enum uint igmp_v2_report = 0x16;
    enum uint igmp_leave     = 0x17;
    enum uint igmp_v3_report = 0x22;
    enum uint mld_query      = 0x100 | 130;
    enum uint mld_v1_report  = 0x100 | 131;
    enum uint mld_done       = 0x100 | 132;
    enum uint mld_v2_report  = 0x100 | 143;

    Array!Group _groups;
    MonoTime _next_sweep;
    MonoTime _refusals_end;

    Group* find(ulong address)
    {
        foreach (ref g; _groups)
        {
            if (g.address == address)
                return &g;
        }
        return null;
    }

    void join(const(ubyte)[] group, ulong domain, ubyte port, MonoTime now)
    {
        if (ulong address = group_address(group))
            refresh(address | domain, port, now, now + membership_timeout);
    }

    void refresh(ulong address, ubyte port, MonoTime settled, MonoTime expiry)
    {
        if (port >= max_ports)
            return;
        Group* g = find(address);
        if (!g)
        {
            if (_groups.length == max_groups)
            {
                _refusals_end = max(_refusals_end, expiry);
                return;
            }
            g = &_groups.push_back();
            g.address = address;
            // a listener refused for lack of room is unknown until it reports again
            g.settled = max(settled, _refusals_end);
        }
        foreach (ref m; g.members)
        {
            if (m.port == port)
            {
                m.expiry = expiry;
                return;
            }
        }
        g.members ~= PortEntry(port, expiry);
    }

    void join_records(const(ubyte)[] msg, size_t address_len, ulong domain, ubyte port, MonoTime now)
    {
        foreach (learn; 0 .. 2)
        {
            uint count = msg[6 .. 8].bigEndianToNative!ushort;
            const(ubyte)[] records = msg[8 .. $];
            while (count--)
            {
                if (records.length < 4 + address_len)
                    return;
                uint sources = records[2 .. 4].bigEndianToNative!ushort;
                size_t length = 4 + address_len + sources * address_len + records[1] * 4;
                if (length > records.length)
                    return;
                // odd types are include-mode, a leave when they name no source; 6 blocks sources
                if (learn && records[0] && records[0] < 6 && (sources || !(records[0] & 1)))
                    join(records[4 .. 4 + address_len], domain, port, now);
                records = records[length .. $];
            }
        }
    }

    void sweep(MonoTime now)
    {
        _next_sweep = now + 30.seconds;
        for (size_t i = _groups.length; i-- > 0;)
        {
            expire(_groups[i].members, now);
            if (_groups[i].members.length == 0)
                _groups.remove_swap_last(i);
        }
    }

    static void expire(ref Array!PortEntry entries, MonoTime now)
    {
        for (size_t i = entries.length; i-- > 0;)
        {
            if (now >= entries[i].expiry)
                entries.remove_swap_last(i);
        }
    }

    static bool drop_port(ref Array!PortEntry entries, ubyte port)
    {
        for (size_t i = entries.length; i-- > 0;)
        {
            if (entries[i].port == port)
                entries.remove_swap_last(i);
            else if (entries[i].port > port)
                --entries[i].port;
        }
        return entries.length != 0;
    }

    static ulong port_mask(ref const Array!PortEntry entries)
    {
        ulong mask;
        foreach (ref e; entries)
            mask |= 1UL << e.port;
        return mask;
    }
}

bool may_be_dhcp_server(const(Packet)* packet)
{
    IPView ip;
    if (!parse_ip(packet, ip))
        return true;
    if (ip.protocol != 17)
        return false;
    return ip.payload.length < 8 || ip.payload[0 .. 2].bigEndianToNative!ushort == (ip.ether_type == EtherType.ip4 ? 67 : 547);
}


private:

struct IPView
{
    const(ubyte)[] header;      // the fixed part
    const(ubyte)[] payload;
    ushort ether_type;
    ubyte protocol;
}

enum ubyte no_protocol = 255;   // not IP, or a later fragment

bool parse_ip(const(Packet)* packet, out IPView view)
{
    view.protocol = no_protocol;
    if (packet.type != PacketType.ethernet)
        return true;
    const(ubyte)[] ip = cast(const(ubyte)[])packet.data;
    view.ether_type = packet.eth.ether_type;
    if (packet.has_inline_vlan_tag)
    {
        if (ip.length < 4)
            return false;
        view.ether_type = ip[2 .. 4].bigEndianToNative!ushort;
        ip = ip[4 .. $];
    }

    if (view.ether_type == EtherType.ip4)
    {
        if (ip.length < 20 || ip[0] >> 4 != 4)
            return false;
        size_t offset = (ip[0] & 0x0F) * 4;
        size_t length = ip[2 .. 4].bigEndianToNative!ushort;
        if (offset < 20 || length < offset || length > ip.length)
            return false;
        if ((ip[6] & 0x1F) | ip[7])
            return true;
        view.protocol = ip[9];
        view.header = ip[0 .. 20];
        view.payload = ip[offset .. length];
        return true;
    }
    if (view.ether_type != EtherType.ip6)
        return true;

    if (ip.length < 40 || ip[0] >> 4 != 6)
        return false;
    size_t length = 40 + ip[4 .. 6].bigEndianToNative!ushort;
    if (length > ip.length)
        return false;
    size_t offset = 40;
    ubyte next = ip[6];
    while (true)
    {
        size_t extension;
        switch (next)
        {
            case 0, 43, 60, 135, 139, 140:      // options, routing, mobility, HIP, shim6
            case 44:                            // fragment
            case 51:                            // authentication, counted in fours
                if (length < offset + 8)
                    return false;
                if (next == 44 && ((ip[offset + 2] | ip[offset + 3] & 0xF8)))
                    return true;
                extension = next == 44 ? 8 : next == 51 ? (ip[offset + 1] + 2) * 4 : (ip[offset + 1] + 1) * 8;
                break;
            default:
                view.protocol = next;
                view.header = ip[0 .. 40];
                view.payload = ip[offset .. length];
                return true;
        }
        next = ip[offset];
        offset += extension;
        if (offset > length)
            return false;
    }
}

bool is_intact(ref const IPView ip) pure
{
    const(ubyte)[] msg = ip.payload;
    if (ip.ether_type == EtherType.ip4)
        return internet_checksum(msg) == 0;
    // RFC 3810 5: anything else has crossed a router; a host still checking its address has none to send from
    if (ip.header[7] != 1 || !(is_link_local(ip) || is_zero(ip.header[8 .. 24])))
        return false;
    ubyte[4] tail = [cast(ubyte)(msg.length >> 8), cast(ubyte)msg.length, 0, 58];
    return internet_checksum(msg, internet_checksum(tail[], internet_checksum(ip.header[8 .. 40]))) == 0;
}

bool is_general_query(ref const IPView ip, out Duration window) pure
{
    const(ubyte)[] msg = ip.payload;
    if (ip.ether_type == EtherType.ip4)
    {
        // IGMPv1 leaves the response time out
        window = (msg.length == 8 ? (msg[1] ? msg[1] * 100 : 10_000) : float_code(msg[1], 4) * 100).msecs;
        return (msg.length == 8 || (msg.length >= 12 && is_zero(msg[10 .. 12]))) && is_zero(msg[4 .. 8]);
    }
    if (!(msg.length == 24 || (msg.length >= 28 && is_zero(msg[26 .. 28]))) || !is_link_local(ip))
        return false;
    uint code = msg[4 .. 6].bigEndianToNative!ushort;
    window = (msg.length == 24 ? code : float_code(code, 12)).msecs;
    return is_zero(msg[8 .. 24]);
}

uint float_code(uint code, uint mantissa_bits) pure
{
    if (code < 8u << mantissa_bits)
        return code;
    // RFC 3376 4.1.1 and RFC 3810 5.1.3: with the top bit set, three bits of exponent and a mantissa
    uint implied = 1u << mantissa_bits;
    return (code & (implied - 1) | implied) << ((code >> mantissa_bits & 7) + 3);
}

bool is_link_local(ref const IPView ip) pure
    => ip.header[8] == 0xFE && (ip.header[9] & 0xC0) == 0x80;

bool is_zero(const(ubyte)[] bytes) pure
{
    foreach (b; bytes)
    {
        if (b)
            return false;
    }
    return true;
}

ulong group_address(const(ubyte)[] group)
{
    // 224.0.0.0/24 and the all-nodes group must always flood, and so must whatever shares their MACs
    const(ubyte)[] low = group[$ - 4 .. $];
    if (group.length == 4 ? group[0] >> 4 != 0xE : group[0] != 0xFF)
        return 0;
    if (group.length == 4)
        return (low[1] & 0x7F) | low[2] ? MACAddress(0x01, 0x00, 0x5E, low[1] & 0x7F, low[2], low[3]).ul : 0;
    return low[0] | low[1] | low[2] | (low[3] ^ 1) ? MACAddress(0x33, 0x33, low[0], low[1], low[2], low[3]).ul : 0;
}


unittest
{
    enum ulong eth = ulong(PacketType.ethernet) << 60;
    enum ubyte v2_report = 0x16, v3_report = 0x22, query = 0x11, mld_report = 143, mld_query = 130;
    static immutable ubyte[4] none;
    MulticastSnoop snoop;
    StackPacket p;
    MonoTime now = MonoTime(1_000_000_000_000);
    ulong vlan;

    static void seal(ubyte[] msg, const(ubyte)[] addresses)
    {
        msg[2 .. 4] = 0;
        ushort sum;
        if (addresses.length)
        {
            ubyte[4] tail = [0, cast(ubyte)msg.length, 0, 58];
            sum = internet_checksum(tail[], internet_checksum(addresses));
        }
        sum = internet_checksum(msg, sum);
        msg[2] = cast(ubyte)(sum >> 8);
        msg[3] = cast(ubyte)sum;
    }

    ulong flood(const(ubyte)[] ip, ubyte port, ulong mac)
    {
        p.init!Ethernet(ip, now).ether_type = ip[0] == 0x60 ? EtherType.ip6 : EtherType.ip4;
        return snoop.flood_ports(&p.packet, port, mac | eth | vlan << 48);
    }

    ulong send4(ubyte port, ubyte type, ubyte[4] group, ubyte code = 0, bool broken = false)
    {
        ubyte[28] ip;
        ip[0] = 0x45;
        ip[3] = ip.length;
        ip[9] = type ? 2 : 17;
        ip[20] = type;
        ip[21] = code;
        ip[24 .. 28] = group[];
        if (type)
            seal(ip[20 .. $], null);
        ip[22] ^= broken;
        return flood(ip[], port, MACAddress(0x01, 0x00, 0x5E, group[1] & 0x7F, group[2], group[3]).ul);
    }

    ulong send(ubyte port, const(ubyte)[] msg, ubyte source = 0xFE)
    {
        ubyte[100] ip;
        size_t header = msg[0] >= 128 ? 40 : 20;
        size_t length = header + msg.length;
        ip[header .. length] = msg[];
        if (header == 40)
        {
            ip[0] = 0x60;
            ip[5] = cast(ubyte)msg.length;
            ip[6] = 58;
            ip[7] = 1;
            ip[8] = source;
            ip[9] = source ? 0x80 : 0;
        }
        else
        {
            ip[0] = 0x45;
            ip[3] = cast(ubyte)length;
            ip[9] = 2;
        }
        seal(ip[header .. length], header == 40 ? ip[8 .. 40] : null);
        return flood(ip[0 .. length], port, 0);
    }

    // MLD sits behind a hop-by-hop header
    ulong send6(ubyte port, ubyte type, ubyte[4] low, ubyte hop_limit = 1, ushort code = 1000)
    {
        ubyte[76] ip;
        ip[0] = 0x60;
        ip[5] = ip.length - 40;
        ip[7] = hop_limit;
        ip[8] = 0xFE;
        ip[9] = 0x80;
        ip[40] = type ? 58 : 17;
        ip[48] = type;
        if (type == mld_report)
        {
            ip[55] = 1;
            ip[56] = 4;
            ip[60] = 0xFF;
            ip[72 .. 76] = low[];
        }
        else if (type)
        {
            ip[52] = cast(ubyte)(code >> 8);
            ip[53] = cast(ubyte)code;
        }
        if (type)
            seal(ip[48 .. $], ip[8 .. 40]);
        return flood(ip[], port, MACAddress(0x33, 0x33, low[0], low[1], low[2], low[3]).ul);
    }

    static immutable ubyte[4] group = [239, 1, 2, 3];
    static immutable ubyte[4] group6 = [0, 1, 0, 3];

    // everything floods until a querier has been heard and its listeners have had time to answer
    assert(send4(2, v2_report, group) == ulong.max && send4(0, 0, group) == ulong.max);
    assert(send4(1, query, none) == ulong.max);
    assert(send4(2, v2_report, group) == 0b10);
    now = now + 9.seconds;
    assert(send4(0, 0, group) == ulong.max);
    now = now + 1.seconds;
    assert(send4(0, 0, group) == 0b110);
    assert(send4(0, 0, [239, 9, 9, 9]) == ulong.max);

    // groups that share a MAC with the local control block are never masked
    assert(send4(3, v2_report, [239, 128, 0, 251]) == 0b10 && send4(0, 0, [224, 0, 0, 251]) == ulong.max);

    // a damaged report, or a query that is damaged or for one group, teaches nothing
    assert(send4(3, v2_report, group, 0, true) == ulong.max);
    send4(3, query, none, 0, true);
    send4(3, query, group);
    assert(send4(0, 0, group) == 0b110);

    // an IPv4 querier says nothing about MLD listeners, and its router is not theirs
    assert(send6(3, mld_report, group6) == ulong.max && send6(0, 0, group6) == ulong.max);
    send6(6, mld_query, none, 2);
    assert(send6(3, mld_report, group6) == ulong.max);
    send6(4, mld_query, none);
    now = now + 1.seconds;
    assert(send6(0, 0, group6) == 0b11000);
    assert(send6(3, mld_report, [0, 0, 0, 1]) == 0b10000 && send6(0, 0, [0, 0, 0, 1]) == ulong.max);
    assert(send4(0, 0, group) == 0b110);

    // nor does a querier speak for another VLAN, whose own may ask for quicker answers
    vlan = 7;
    assert(send4(5, v2_report, group) == ulong.max && send4(0, 0, group) == ulong.max);
    send4(6, query, none, 20);
    now = now + 1900.msecs;
    assert(send4(0, 0, group) == ulong.max);
    now = now + 100.msecs;
    assert(send4(0, 0, group) == 0b1100000);
    vlan = 0;
    assert(send4(0, 0, group) == 0b110);

    // the ports above a removed one move down; a querier's own port takes its state with it
    snoop.remove_port(0);
    assert(send4(7, 0, group) == 0b11 && send6(7, 0, group6) == 0b1100);
    snoop.remove_port(0);
    assert(send4(7, 0, group) == ulong.max && send6(7, 0, group6) == 0b110);
    vlan = 7;
    assert(send4(7, 0, group) == 0b11000);
    vlan = 0;

    // a silent listener's port expires while a refreshed one stays
    snoop.clear();
    send4(1, query, none);
    send4(2, v2_report, group);
    now = now + 250.seconds;
    send4(1, query, none);
    send4(5, v2_report, group);
    now = now + 31.seconds;
    assert(send4(0, 0, group) == 0b100010);
    now = now + 300.seconds;
    assert(send4(0, 0, group) == ulong.max && snoop.groups.length == 0);

    // a group that finds no room floods, even once there is room, until the listeners refused have reported again
    static immutable ubyte[4] late = [239, 3, 0, 1];
    void fill()
    {
        foreach (i; 0 .. MulticastSnoop.max_groups)
        {
            ubyte[4] filler = [239, 2, cast(ubyte)(i >> 8), cast(ubyte)i];
            send4(3, v2_report, filler);
        }
        assert(snoop.groups.length == MulticastSnoop.max_groups);
    }
    send4(1, query, none);
    send4(2, v2_report, group);
    fill();
    now = now + 200.seconds;
    send4(1, query, none);
    assert(send4(4, v2_report, late) == 0b10 && send4(0, 0, late) == ulong.max);
    send4(5, v2_report, group);
    assert(send4(0, 0, group) == 0b100110 && snoop.groups.length == MulticastSnoop.max_groups);
    now = now + 65.seconds;
    send4(5, v2_report, late);
    assert(snoop.groups.length == 3 && send4(0, 0, late) == ulong.max);
    now = now + 100.seconds;
    send4(1, query, none);
    send4(4, v2_report, late);
    assert(send4(0, 0, late) == ulong.max);
    now = now + 95.seconds;
    assert(send4(0, 0, late) == 0b110010);
    snoop.clear();

    // a router refused like that gets every report until it has had time to query again, and a new query starts the learning
    fill();
    now = now + 200.seconds;
    send4(6, query, none);
    now = now + 65.seconds;
    send4(1, query, none);
    assert(snoop.groups.length == 1 && send4(2, v2_report, group) == ulong.max);
    now = now + 60.seconds;
    send4(6, query, none);
    now = now + 65.seconds;
    send4(1, query, none);
    assert(send4(2, v2_report, group) == ulong.max);
    now = now + 70.seconds;
    assert(send4(2, v2_report, group) == ulong.max);
    send4(1, query, none);
    assert(send4(2, v2_report, group) == 0b1000010 && send4(0, 0, group) == ulong.max);
    now = now + 10.seconds;
    assert(send4(0, 0, group) == 0b1000110);
    snoop.clear();

    // two records, the second claiming more sources than the report holds
    ubyte[44] report;
    report[0] = 0x45;
    report[3] = report.length;
    report[9] = 2;
    report[20] = v3_report;
    report[27] = 2;
    report[28] = 4;
    report[32 .. 36] = group[];
    report[36] = 4;
    report[39] = 9;
    report[40 .. 44] = 239;
    seal(report[20 .. $], null);
    flood(report[], 1, 0);
    assert(snoop.groups.length == 0);
    report[39] = 0;
    flood(report[], 1, 0);
    assert(snoop.groups.length == 0);
    seal(report[20 .. $], null);
    flood(report[], 1, 0);
    assert(snoop.groups.length == 2);

    // sealed properly, but not something a querier or listener may send
    snoop.clear();
    ubyte[12] query3 = [query, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
    ubyte[28] query6 = [mld_query, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
    assert(send(1, query3[]) == ulong.max && send(1, query6[]) == ulong.max && snoop.groups.length == 0);
    now = now + 60.seconds;
    assert(send4(2, v2_report, group) == ulong.max && send4(0, 0, group) == ulong.max);
    assert(send6(2, mld_report, group6) == ulong.max && send6(0, 0, group6) == ulong.max);
    snoop.clear();

    ubyte[16] report3 = [v3_report, 0, 0, 0, 0, 0, 0, 1, 4, 0, 0, 0, 10, 1, 2, 3];
    ubyte[28] report6 = [mld_report, 0, 0, 0, 0, 0, 0, 1, 4, 0, 0, 0, 0xFD, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 3];
    send(1, report3[]);
    send(1, report6[]);
    send4(1, v2_report, [10, 1, 2, 3]);
    report3[12] = 239;
    report6[12] = 0xFF;
    foreach (ubyte type; [0, 7])
    {
        report3[8] = type;
        report6[8] = type;
        send(1, report3[]);
        send(1, report6[]);
    }
    report3[8] = 4;
    report6[8] = 4;
    send(1, report6[], 0x20);
    assert(snoop.groups.length == 0);
    send(1, report3[]);
    send(1, report6[], 0);
    assert(snoop.groups.length == 2);
    query3[11] = 0;
    query6[27] = 0;
    send(1, query3[], 0);
    send(1, query6[], 0);
    assert(snoop.groups.length == 3);
    send(1, query6[]);
    assert(snoop.groups.length == 4);

    assert(float_code(127, 4) == 127 && float_code(0x80, 4) == 128 && float_code(0xFF, 4) == 31744);
    assert(float_code(0x7FFF, 12) == 0x7FFF && float_code(0x8000, 12) == 32768);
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

    // cut short, or lying about its length
    foreach (n; 0 .. v4.length)
        assert(suspect(v4[0 .. n], EtherType.ip4));
    v4[3] = 27;
    assert(suspect(v4[], EtherType.ip4));
    v4[3] = v4.length;
    v4[0] = 0x44;
    assert(suspect(v4[], EtherType.ip4));
    v4[0] = 0x45;

    // a later fragment is no use without the first
    v4[7] = 1;
    v4[21] = 67;
    assert(!suspect(v4[], EtherType.ip4));
    assert(!suspect(v4[], EtherType.arp));

    // UDP behind each kind of extension header
    static immutable ubyte[8] extensions = [0, 43, 60, 135, 139, 140, 44, 51];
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
