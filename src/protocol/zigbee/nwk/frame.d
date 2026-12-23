module protocol.zigbee.nwk.frame;

version (zigbee_nwk):

import core.stdc.string : memcmp, memcpy;

import urt.time;

version (unittest)
{
    import urt.endian;
    import router.iface.mac;
}

nothrow @nogc:


enum NwkFrameType : ubyte
{
    data = 0,
    command = 1,
    reserved = 2,
    inter_pan = 3,
}

enum NwkCommand : ubyte
{
    route_request = 0x01,
    route_reply = 0x02,
    network_status = 0x03,
    leave = 0x04,
    route_record = 0x05,
    rejoin_request = 0x06,
    rejoin_response = 0x07,
    link_status = 0x08,
    network_report = 0x09,
    network_update = 0x0A,
    end_device_timeout_request = 0x0B,
    end_device_timeout_response = 0x0C,
    link_power_delta = 0x0D,
}

enum NwkStatus : ubyte
{
    no_route_available = 0x00,
    tree_link_failure = 0x01,
    non_tree_link_failure = 0x02,
    source_route_failure = 0x0B,
    many_to_one_route_failure = 0x0C,
    address_conflict = 0x0D,
}

enum NwkDiscoverRoute : ubyte
{
    suppress = 0,
    enable = 1,
}

enum ubyte nwk_protocol_version = 2;
enum ubyte nwk_max_radius = 30;

enum ushort nwk_broadcast_all = 0xFFFF;
enum ushort nwk_broadcast_rx_on = 0xFFFD;
enum ushort nwk_broadcast_routers = 0xFFFC;
enum ushort nwk_broadcast_low_power_routers = 0xFFFB;

bool is_nwk_broadcast(ushort address) pure
    => address >= 0xFFF8;


// Zigbee specification 3.3.1; a frame is read and edited where it lies, and only the fields up to the sequence are fixed
enum NwkControl : ushort
{
    version_ = nwk_protocol_version << 2,
    discover_route = 0x0040,
    multicast = 0x0100,
    security = 0x0200,
    source_route = 0x0400,
    dst_eui = 0x0800,
    src_eui = 0x1000,
}

enum NwkField : ubyte
{
    control = 0,
    dst = 2,
    src = 4,
    radius = 6,
    sequence = 7,
    end = 8,
}

// a millisecond clock that wraps; it is never 0, which stands for no time at all
pragma(inline, false) uint ticks()
    => cast(uint)(getTime() - MonoTime()).as!"msecs" | 1;

bool reached(uint now, uint at) pure
    => cast(int)(now - at) >= 0;

pragma(inline, false) ushort get16(const(ubyte)* p) pure
    => cast(ushort)(p[0] | (p[1] << 8));

pragma(inline, false) uint get32(const(ubyte)* p) pure
    => get16(p) | (get16(p + 2) << 16);

pragma(inline, false) ubyte* put16(ubyte* p, uint value) pure
{
    p[0] = cast(ubyte)value;
    p[1] = cast(ubyte)(value >> 8);
    return p + 2;
}

pragma(inline, false) ubyte* put32(ubyte* p, uint value) pure
    => put16(put16(p, value), value >> 16);

pragma(inline, false) ubyte* put(ubyte* p, const(ubyte)* data, size_t length) pure
{
    memcpy(p, data, length);
    return p + length;
}

// for extended addresses, which are held in on-air order
pragma(inline, false) bool same(const(ubyte)* a, const(ubyte)* b) pure
    => memcmp(a, b, 8) == 0;

// the length of a header from its fields, or 0 if the frame cannot hold it; route is where its source route starts, or 0
size_t nwk_header(const(ubyte)[] frame, out size_t route) pure
{
    if (frame.length < NwkField.end)
        return 0;
    uint control = get16(frame.ptr);
    size_t length = NwkField.end;
    if (control & NwkControl.dst_eui)
        length += 8;
    if (control & NwkControl.src_eui)
        length += 8;
    if (control & NwkControl.multicast)
        ++length;
    if (control & NwkControl.source_route)
    {
        if (frame.length < length + 2)
            return 0;
        route = length;
        length += 2 + frame[length] * 2;
    }
    return length <= frame.length ? length : 0;
}


// the header spelled out, to build and check frames in tests
version (unittest)
struct NwkHeader
{
nothrow @nogc:

    EUI64 dst_eui;
    EUI64 src_eui;
    const(ubyte)[] relays;      // 2 bytes per relay, borrowed from the parsed frame
    ushort frame_control = nwk_protocol_version << 2;
    ushort dst;
    ushort src;
    ubyte radius;
    ubyte sequence;
    ubyte multicast_control;
    ubyte relay_index;

    NwkFrameType type() const pure
        => cast(NwkFrameType)(frame_control & 3);
    void type(NwkFrameType value) pure
    {
        frame_control = cast(ushort)((frame_control & ~3) | value);
    }

    ubyte protocol_version() const pure
        => (frame_control >> 2) & 0xF;

    NwkDiscoverRoute discover_route() const pure
        => cast(NwkDiscoverRoute)((frame_control >> 6) & 3);
    void discover_route(NwkDiscoverRoute value) pure
    {
        frame_control = cast(ushort)((frame_control & ~0xC0) | (value << 6));
    }

    bool multicast() const pure
        => (frame_control & 0x0100) != 0;
    bool security() const pure
        => (frame_control & 0x0200) != 0;
    void security(bool value) pure
    {
        frame_control = cast(ushort)((frame_control & ~0x0200) | (value ? 0x0200 : 0));
    }
    bool source_route() const pure
        => (frame_control & 0x0400) != 0;
    bool has_dst_eui() const pure
        => (frame_control & 0x0800) != 0;
    bool has_src_eui() const pure
        => (frame_control & 0x1000) != 0;
    void set_src_eui(EUI64 value) pure
    {
        src_eui = value;
        frame_control |= 0x1000;
    }
    bool end_device_initiator() const pure
        => (frame_control & 0x2000) != 0;

    size_t length() const pure
        => 8 + (has_dst_eui ? 8 : 0) + (has_src_eui ? 8 : 0) + (multicast ? 1 : 0) + (source_route ? 2 + relays.length : 0);

    size_t parse(const(ubyte)[] frame) pure
    {
        if (frame.length < 8)
            return 0;
        frame_control = frame[0 .. 2][0 .. 2].littleEndianToNative!ushort;
        dst = frame[2 .. 4][0 .. 2].littleEndianToNative!ushort;
        src = frame[4 .. 6][0 .. 2].littleEndianToNative!ushort;
        radius = frame[6];
        sequence = frame[7];
        size_t offset = 8;
        if (has_dst_eui)
        {
            if (frame.length < offset + 8)
                return 0;
            dst_eui.b = frame[offset .. offset + 8];
            offset += 8;
        }
        if (has_src_eui)
        {
            if (frame.length < offset + 8)
                return 0;
            src_eui.b = frame[offset .. offset + 8];
            offset += 8;
        }
        if (multicast)
        {
            if (frame.length < offset + 1)
                return 0;
            multicast_control = frame[offset++];
        }
        relays = null;
        if (source_route)
        {
            if (frame.length < offset + 2)
                return 0;
            size_t count = frame[offset];
            relay_index = frame[offset + 1];
            offset += 2;
            if (frame.length < offset + count * 2)
                return 0;
            relays = frame[offset .. offset + count * 2];
            offset += count * 2;
        }
        return offset;
    }

    size_t format(ubyte[] buffer) const pure
    {
        if (buffer.length < length)
            return 0;
        buffer[0 .. 2] = frame_control.nativeToLittleEndian;
        buffer[2 .. 4] = dst.nativeToLittleEndian;
        buffer[4 .. 6] = src.nativeToLittleEndian;
        buffer[6] = radius;
        buffer[7] = sequence;
        size_t offset = 8;
        if (has_dst_eui)
        {
            buffer[offset .. offset + 8] = dst_eui.b;
            offset += 8;
        }
        if (has_src_eui)
        {
            buffer[offset .. offset + 8] = src_eui.b;
            offset += 8;
        }
        if (multicast)
            buffer[offset++] = multicast_control;
        if (source_route)
        {
            buffer[offset] = cast(ubyte)(relays.length / 2);
            buffer[offset + 1] = relay_index;
            buffer[offset + 2 .. offset + 2 + relays.length] = relays[];
            offset += 2 + relays.length;
        }
        return offset;
    }
}


unittest
{
    // a secured unicast data frame header as an end device sends it
    static immutable ubyte[8] plain = [0x48, 0x02, 0x00, 0x00, 0x34, 0x12, 0x1E, 0x2A];
    NwkHeader h;
    assert(h.parse(plain[]) == 8);
    assert(h.type == NwkFrameType.data && h.protocol_version == 2 && h.discover_route == NwkDiscoverRoute.enable);
    assert(h.security && !h.multicast && !h.source_route && !h.has_dst_eui && !h.has_src_eui);
    assert(h.dst == 0x0000 && h.src == 0x1234 && h.radius == 30 && h.sequence == 0x2A);
    ubyte[40] buffer = void;
    assert(h.format(buffer[]) == 8 && buffer[0 .. 8] == plain);
    assert(h.parse(plain[0 .. 7]) == 0);

    NwkHeader built;
    built.type = NwkFrameType.data;
    built.discover_route = NwkDiscoverRoute.enable;
    built.security = true;
    built.dst = 0x0000;
    built.src = 0x1234;
    built.radius = nwk_max_radius;
    built.sequence = 0x2A;
    assert(built.format(buffer[]) == 8 && buffer[0 .. 8] == plain);

    // a command frame carrying both extended addresses, a multicast control field and a source route
    static immutable ubyte[31] full = [0x09, 0x1D, 0xFD, 0xFF, 0x01, 0x00, 0x01, 0x07,
                                       0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
                                       0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11,
                                       0x5A,
                                       0x02, 0x01, 0x22, 0x11, 0x44, 0x33];
    assert(h.parse(full[]) == 31);
    assert(h.type == NwkFrameType.command && h.multicast && h.source_route && h.has_dst_eui && h.has_src_eui && !h.security);
    assert(h.dst == nwk_broadcast_rx_on && is_nwk_broadcast(h.dst) && h.src == 0x0001);
    assert(h.dst_eui == EUI64(0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01));
    assert(h.src_eui == EUI64(0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11));
    assert(h.multicast_control == 0x5A && h.relay_index == 1 && h.relays.length == 4 && h.relays[0] == 0x22);
    assert(h.length == 31 && h.format(buffer[]) == 31 && buffer[0 .. 31] == full);
    size_t route;
    assert(nwk_header(full[], route) == 31 && route == 25);
    assert(nwk_header(plain[], route) == 8 && route == 0 && nwk_header(plain[0 .. 7], route) == 0);
    assert(h.format(buffer[0 .. 30]) == 0);
    foreach (n; 8 .. 31)
        assert(h.parse(full[0 .. n]) == 0 && nwk_header(full[0 .. n], route) == 0);
    assert(!is_nwk_broadcast(0xFFF7));
    assert(reached(5, 5) && reached(3, 0xFFFF_FFF0) && !reached(0xFFFF_FFF0, 3));
}
