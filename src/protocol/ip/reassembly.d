module protocol.ip.reassembly;

version (ip_stack):
version (inet6):
version (UseInternalIPStack):

import urt.endian;
import urt.mem : alloc, free;
import urt.time;
import urt.util : max, min;

import router.iface;
import router.iface.packet;

import protocol.ip : IPProtocol, IPv6Header;
import protocol.ip.icmp6;
import protocol.ip.stack;
import protocol.ip.tcp : TcpHeader;

nothrow @nogc:


struct Reassembly
{
nothrow @nogc:

    enum uint max_held = 8;
    enum Duration timeout = 60.seconds;

    // `header` is the offset of the fragment header, `named_by` of the byte that announced it.
    Packet* add(ref IPStack stack, const(Packet)* packet, size_t header, size_t named_by, BaseInterface iface)
    {
        const(ubyte)* data = cast(const(ubyte)*)packet.data.ptr;
        ushort position = loadBigEndian(cast(const(ushort)*)(data + header + 2));
        Fragment piece;
        piece.packet = packet;
        piece.header = cast(ushort)header;
        piece.named_by = cast(ushort)named_by;
        piece.last = !(position & 1);
        piece.start = position & 0xFFF8;
        uint received = cast(uint)(packet.data.length - header - 8);
        piece.end = piece.start + received;
        piece.key[0] = iface ? iface.scope_id : 0;
        ubyte* key = cast(ubyte*)(piece.key.ptr + 1);
        key[0 .. 32] = data[IPv6Header.src.offsetof .. IPv6Header.sizeof];
        key[32 .. 36] = data[header + 4 .. header + 8];

        bool ragged = !piece.last && (received == 0 || received % 8);
        if (ragged || header + piece.end > ushort.max)
        {
            icmp6_send_error(stack, Icmp6Type.parameter_problem, 0, packet, iface, ragged ? cast(uint)IPv6Header.payload_length.offsetof : cast(uint)header + 2);
            return null;
        }
        if (piece.start == 0)
        {
            size_t upper, upper_named_by;
            IPProtocol protocol;
            if (!stack.upper_protocol_v6(packet.data, upper, upper_named_by, protocol) || protocol == IPProtocol.ipv6_frag)
                return null;
            if (packet.data.length - upper < upper_header_length(protocol, data[upper .. packet.data.length]))
            {
                icmp6_send_error(stack, Icmp6Type.parameter_problem, 3, packet, iface);
                return null;
            }
            if (piece.last)
                return assemble(null, piece, piece, received);
        }

        const(Fragment)* first = &piece;
        uint furthest = piece.end, total = piece.last ? piece.end : uint.max;
        bool overlap;
        for (const(Fragment)* held = _held; held; held = held.next)
        {
            if (!held.matches(piece.key))
                continue;
            if (held.start == piece.start && held.last == piece.last && held.content == piece.content)
                return null;
            overlap |= held.start < piece.end && piece.start < held.end;
            received += held.end - held.start;
            furthest = max(furthest, held.end);
            if (held.last)
                total = min(total, held.end);
            if (held.start == 0)
                first = held;
        }

        Packet* whole;
        if (!overlap && furthest <= total)
        {
            if (received != total)
            {
                hold(piece);
                return null;
            }
            whole = assemble(_held, piece, *first, total);
        }
        forget(piece.key);
        return whole;
    }

    void tick(ref IPStack stack, MonoTime now)
    {
        while (_held && now - _held.packet.creation_time >= timeout)
        {
            uint[10] key = _held.key;
            for (const(Fragment)* held = _held; held; held = held.next)
                if (held.start == 0 && held.matches(key))
                    icmp6_send_error(stack, Icmp6Type.time_exceeded, 1, held.packet, interface_for_scope(key[0]));
            forget(key);
        }
    }

    void forget_interface(BaseInterface iface)
    {
        uint[1] link = iface.scope_id;
        forget(link);
    }

private:
    Fragment* _held;    // in order of arrival
    uint _count;

    void hold(ref Fragment piece)
    {
        piece.packet = packet_retain(piece.packet);
        if (!piece.packet)
            return;
        if (_count == max_held)
        {
            uint[10] key = _held.key;
            forget(key);
        }
        Fragment** tail = &_held;
        while (*tail)
            tail = &(*tail).next;
        *tail = alloc!Fragment(piece);
        ++_count;
    }

    void forget(const(uint)[] key)
    {
        for (Fragment** link = &_held; *link; )
        {
            Fragment* held = *link;
            if (!held.matches(key))
            {
                link = &held.next;
                continue;
            }
            *link = held.next;
            packet_free(cast(Packet*)held.packet);
            free(held);
            --_count;
        }
    }
}


private:

struct Fragment
{
nothrow @nogc:

    Fragment* next;
    const(Packet)* packet;
    uint start;
    uint end;
    ushort header;
    ushort named_by;
    bool last;
    uint[10] key;   // link, source, destination, identification

    // a prefix of the key matches everything that shares it
    pragma(inline, false)
    bool matches(const(uint)[] prefix) const pure
        => key[0 .. prefix.length] == prefix;

    const(ubyte)[] content() const
        => cast(const(ubyte)[])packet.data[header + 8 .. $];
}

size_t upper_header_length(IPProtocol protocol, const(ubyte)[] data) pure
{
    switch (protocol)
    {
        case IPProtocol.tcp:   return data.length < TcpHeader.sizeof ? TcpHeader.sizeof : (cast(const TcpHeader*)data.ptr).data_offset * 4;
        case IPProtocol.udp:   return 8;
        case IPProtocol.icmp6: return Icmp6Header.sizeof;
        default:               return 0;
    }
}

Packet* assemble(const(Fragment)* held, ref const Fragment piece, ref const Fragment first, uint length)
{
    size_t total = first.header + length;
    Packet* whole = total <= ushort.max ? alloc_packet!RawFrame(total) : null;
    if (!whole)
        return null;
    ubyte* bytes = cast(ubyte*)whole.payload.ptr;
    const(ubyte)* source = cast(const(ubyte)*)first.packet.data.ptr;
    bytes[0 .. first.header] = source[0 .. first.header];
    bytes[first.named_by] = source[first.header];
    storeBigEndian(cast(ushort*)(bytes + IPv6Header.payload_length.offsetof), cast(ushort)(total - IPv6Header.sizeof));
    bytes += first.header;
    bytes[piece.start .. piece.end] = piece.content;
    for (; held; held = held.next)
        if (held.matches(piece.key))
            bytes[held.start .. held.end] = held.content;
    return whole;
}


unittest
{
    IPStack stack;
    Reassembly reassembly;
    ubyte[64] content;
    foreach (i, ref b; content)
        b = cast(ubyte)(i * 7);
    MonoTime start = getTime();

    static uint identification(ubyte id)
    {
        align(uint.sizeof) ubyte[4] bytes = [0, 0, 0, id];
        return *cast(uint*)bytes.ptr;
    }

    Packet* arrive(size_t from, size_t to, bool more, ubyte id = 1, MonoTime when = MonoTime(), ubyte protocol = IPProtocol.udp)
    {
        ubyte[IPv6Header.sizeof + 8 + 8 + 64] data = 0;
        auto ip = cast(IPv6Header*)data.ptr;
        ip.ver_tc_flow[0] = 0x60;
        ip.payload_length = nativeToBigEndian(cast(ushort)(16 + to - from));
        ip.next_header = IPProtocol.ipv6_opts;
        data[40] = IPProtocol.ipv6_frag;
        data[48] = protocol;
        data[50 .. 52] = nativeToBigEndian(cast(ushort)(from | more));
        data[55] = id;
        data[56 .. 56 + to - from] = content[from .. to];
        StackPacket packet;
        packet.init!RawFrame(data[0 .. 56 + to - from], when);
        return reassembly.add(stack, &packet.packet, 48, 40, null);
    }

    void check(Packet* whole, size_t length)
    {
        assert(whole);
        const(ubyte)[] bytes = cast(const(ubyte)[])whole.data;
        assert(bytes.length == 48 + length && bytes[40] == IPProtocol.udp && bytes[48 .. $] == content[0 .. length]);
        assert(bytes[4 .. 6] == nativeToBigEndian(cast(ushort)(8 + length)));
        packet_free(whole);
    }

    check(arrive(0, 30, false), 30);

    assert(!arrive(32, 61, false) && !arrive(0, 16, true) && !arrive(0, 16, true));
    assert(!arrive(16, 32, true, 2), "another datagram's piece does not fill the hole");
    check(arrive(16, 32, true), 61);
    assert(reassembly._count == 1);
    reassembly.tick(stack, start + 3600.seconds);

    assert(!arrive(8, 16, true));
    content[9] ^= 1;
    assert(!arrive(8, 16, true) && reassembly._count == 0, "different data for the same range is an overlap");
    assert(!arrive(0, 24, true) && !arrive(16, 40, false) && reassembly._count == 0, "an overlap discards everything");
    assert(!arrive(40, 64, true) && !arrive(8, 40, false) && reassembly._count == 0, "nothing follows the last piece");
    assert(!arrive(0, 12, true) && !arrive(0, 0, true) && reassembly._count == 0);

    content[0] = IPProtocol.udp;
    content[1] = 1;
    assert(!arrive(0, 16, true, 1, start, IPProtocol.tcp) && !arrive(0, 16, true, 1, start, IPProtocol.ipv6_opts) && !arrive(0, 8, true, 1, start, IPProtocol.ipv6_opts));
    assert(reassembly._count == 0, "the first piece carries every header");
    content[12] = 8 << 4;
    assert(!arrive(0, 24, true, 1, start, IPProtocol.tcp) && reassembly._count == 0, "TCP options are part of the header");
    assert(!arrive(0, 32, true, 1, start, IPProtocol.tcp) && !arrive(0, 24, true, 2, start, IPProtocol.ipv6_opts) && reassembly._count == 2);
    reassembly.tick(stack, start + 3600.seconds);

    foreach (id; 0 .. Reassembly.max_held + 3)
        assert(!arrive(0, 8, true, cast(ubyte)id));
    assert(reassembly._count == Reassembly.max_held && reassembly._held.key[9] == identification(3), "the oldest make room");
    assert(!arrive(0, 8, true, 5) && !arrive(0, 16, true, 6) && reassembly._count == Reassembly.max_held - 1);
    assert(!arrive(0, 8, true, 6) && reassembly._held.key[9] == identification(3), "a repeat or an overlap needs no room");
    check(arrive(8, 20, false, 3), 20);
    assert(reassembly._count == Reassembly.max_held - 1, "completing a datagram needs no room");
    reassembly.tick(stack, start + 3600.seconds);

    assert(!arrive(0, 8, true, 1, start) && !arrive(0, 8, true, 2, start + 10.seconds) && !arrive(8, 16, true, 1, start + 50.seconds));
    reassembly.tick(stack, start + 59.seconds);
    assert(reassembly._count == 3);
    reassembly.tick(stack, start + 60.seconds);
    assert(reassembly._count == 1 && reassembly._held.key[9] == identification(2), "time runs from the first piece to arrive");
    reassembly.tick(stack, start + 3600.seconds);
}
