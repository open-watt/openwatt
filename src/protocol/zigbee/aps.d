module protocol.zigbee.aps;

version (zigbee):

import urt.endian;

import router.iface.packet;

nothrow @nogc:

//
// APS spec here: https://zigbeealliance.org/wp-content/uploads/2019/11/docs-05-3474-21-0csg-zigbee-specification.pdf
//

enum APSFrameType : ubyte
{
    data      = 0,
    command   = 1,
    ack       = 2,
    inter_pan = 3,
}

enum APSDeliveryMode : ubyte
{
    unicast   = 0,
    reserved  = 1,
    broadcast = 2,
    group     = 3,
}

enum APSFragmentation : ubyte
{
    none      = 0,
    first     = 1,
    fragment  = 2,
    reserved  = 3,
}

enum APSFlags : ushort
{
    none = 0x0000,
    zdo_response_required = 0x4000
}


struct APSFrame
{
    enum Type = PacketType.zigbee_aps;

    APSFrameType type;
    APSDeliveryMode delivery_mode;

    APSFlags flags; // we can trim this if we need more bytes

    ushort pan_id;

    ushort dst;
    ushort src;

    bool security;
    bool ack_request;

    ubyte dst_endpoint;
    ubyte src_endpoint;
    ushort cluster_id;
    ushort profile_id;
    ubyte counter;

    // extended header items
    APSFragmentation fragmentation;
    ubyte block_number;
    ubyte ack_bitfield;

    // TODO: should we keep these? it's not really APS data, but it's interesting incoming packet knowledge...
    ubyte last_hop_lqi;
    byte last_hop_rssi;

    static ulong extract_src(const(Packet)* p) pure nothrow @nogc
    {
        ref aps = p.hdr!APSFrame();
        ulong addr = (aps.pan_id << 16) | aps.src;
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.zigbee_aps) << 60;
        return addr;
    }

    static ulong extract_dst(const(Packet)* p) pure nothrow @nogc
    {
        ref aps = p.hdr!APSFrame();
        ulong addr = (aps.pan_id << 16) | aps.dst;
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.zigbee_aps) << 60;
        return addr;
    }

    static bool is_multicast(ulong address) pure nothrow @nogc
        => (address & 0xFFFF) >= 0xFFFB;
}

// the header length, or -1 for a malformed frame; pan_id, src and a unicast or broadcast dst come from the NWK header
ptrdiff_t parse_aps_frame(const void[] packet, out APSFrame frame) pure
{
    auto p = cast(const(ubyte)[])packet;
    if (p.length < 2)
        return -1;

    ubyte control = p[0];
    frame.type = cast(APSFrameType)(control & 3);
    frame.delivery_mode = cast(APSDeliveryMode)((control >> 2) & 3);
    frame.security = (control & 0x20) != 0;
    frame.ack_request = (control & 0x40) != 0;
    if (frame.type == APSFrameType.inter_pan)
        return -1;

    size_t i = 1;
    // an acknowledgement of a command frame sets the ack format bit and carries no addressing
    if (frame.type == APSFrameType.data || (frame.type == APSFrameType.ack && !(control & 0x10)))
    {
        bool group = frame.delivery_mode == APSDeliveryMode.group;
        if (p.length < (group ? 9 : 8))
            return -1;
        if (group)
        {
            frame.dst = littleEndianToNative!ushort(p[1 .. 3][0 .. 2]);
            i = 3;
        }
        else
            frame.dst_endpoint = p[i++];
        frame.cluster_id = littleEndianToNative!ushort(p[i .. i + 2][0 .. 2]);
        frame.profile_id = littleEndianToNative!ushort(p[i + 2 .. i + 4][0 .. 2]);
        frame.src_endpoint = p[i + 4];
        i += 5;
    }
    frame.counter = p[i++];

    if (control & 0x80)
    {
        if (p.length < i + 1)
            return -1;
        frame.fragmentation = cast(APSFragmentation)(p[i++] & 3);
        if (frame.fragmentation != APSFragmentation.none)
        {
            if (p.length < i + (frame.type == APSFrameType.ack ? 2 : 1))
                return -1;
            frame.block_number = p[i++];
            if (frame.type == APSFrameType.ack)
                frame.ack_bitfield = p[i++];
        }
    }

    return i;
}

ptrdiff_t format_aps_frame(ref const APSFrame frame, void[] buffer) pure
{
    if (buffer.length < 2 || frame.type == APSFrameType.inter_pan)
        return -1;

    auto p = cast(ubyte[])buffer;
    size_t i = 0;

    ubyte control = cast(ubyte)frame.type;
    control |= (cast(ubyte)frame.delivery_mode) << 2;
    control |= frame.security ? 0x20 : 0;
    control |= frame.ack_request ? 0x40 : 0;
    control |= frame.fragmentation != APSFragmentation.none ? 0x80 : 0;
    p[i++] = control;

    if (frame.type != APSFrameType.command)
    {
        bool group = frame.delivery_mode == APSDeliveryMode.group;
        if (buffer.length < (group ? 9 : 8))
            return -1;
        if (group)
        {
            p[1 .. 3] = frame.dst.nativeToLittleEndian;
            i = 3;
        }
        else
            p[i++] = frame.dst_endpoint;
        p[i .. i + 2][0 .. 2] = frame.cluster_id.nativeToLittleEndian;
        p[i + 2 .. i + 4][0 .. 2] = frame.profile_id.nativeToLittleEndian;
        p[i + 4] = frame.src_endpoint;
        i += 5;
    }
    p[i++] = frame.counter;

    if (control & 0x80)
    {
        if (buffer.length < i + (frame.type == APSFrameType.ack ? 3 : 2))
            return -1;
        p[i++] = cast(ubyte)frame.fragmentation;
        p[i++] = frame.block_number;
        if (frame.type == APSFrameType.ack)
            p[i++] = frame.ack_bitfield;
    }

    return i;
}

const(char)[] profile_name(ushort profile)
{
    import urt.mem.temp : tformat;

    switch (profile)
    {
        case 0x0000: return "zdo";
        case 0x0101: return "ipm";  // industrial plant monitoring
        case 0x0104: return "ha";   // home assistant
        case 0x0105: return "ba";   // building automation
        case 0x0107: return "ta";   // telco automation
        case 0x0108: return "hc";   // health care
        case 0x0109: return "se";   // smart energy
        case 0xA1E0: return "gp";   // green power
        case 0xC05E: return "zll";  // zigbee light link
        default:
            return tformat("{0, 04x}", profile);
    }
}


unittest
{
    ubyte[16] buffer = void;
    APSFrame f;

    static immutable ubyte[8] unicast = [0x40, 0x01, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2A];
    assert(parse_aps_frame(unicast[], f) == 8);
    assert(f.type == APSFrameType.data && f.delivery_mode == APSDeliveryMode.unicast && f.ack_request && !f.security);
    assert(f.dst_endpoint == 1 && f.cluster_id == 0x0006 && f.profile_id == 0x0104 && f.src_endpoint == 2 && f.counter == 0x2A);
    assert(format_aps_frame(f, buffer[]) == 8 && buffer[0 .. 8] == unicast);
    assert(parse_aps_frame(unicast[0 .. 7], f) == -1);
    assert(format_aps_frame(f, buffer[0 .. 7]) == -1);

    static immutable ubyte[9] group = [0x0C, 0x34, 0x12, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2B];
    assert(parse_aps_frame(group[], f) == 9);
    assert(f.delivery_mode == APSDeliveryMode.group && f.dst == 0x1234 && f.src_endpoint == 2 && f.counter == 0x2B && !f.ack_request);
    assert(format_aps_frame(f, buffer[]) == 9 && buffer[0 .. 9] == group);

    // a command frame carries no addressing fields
    static immutable ubyte[2] command = [0x21, 0x07];
    assert(parse_aps_frame(command[], f) == 2);
    assert(f.type == APSFrameType.command && f.security && !f.ack_request && f.counter == 7);
    assert(format_aps_frame(f, buffer[]) == 2 && buffer[0 .. 2] == command);

    static immutable ubyte[8] ack = [0x02, 0x02, 0x06, 0x00, 0x04, 0x01, 0x01, 0x2A];
    assert(parse_aps_frame(ack[], f) == 8);
    assert(f.type == APSFrameType.ack && f.dst_endpoint == 2 && f.src_endpoint == 1 && f.counter == 0x2A);
    assert(format_aps_frame(f, buffer[]) == 8 && buffer[0 .. 8] == ack);

    static immutable ubyte[2] command_ack = [0x12, 0x09];
    assert(parse_aps_frame(command_ack[], f) == 2 && f.type == APSFrameType.ack && f.counter == 9);

    static immutable ubyte[10] fragment = [0xC0, 0x01, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2C, 0x01, 0x03];
    assert(parse_aps_frame(fragment[], f) == 10);
    assert(f.fragmentation == APSFragmentation.first && f.block_number == 3 && f.ack_request);
    assert(format_aps_frame(f, buffer[]) == 10 && buffer[0 .. 10] == fragment);
    assert(parse_aps_frame(fragment[0 .. 9], f) == -1);

    static immutable ubyte[4] inter_pan = [0x03, 0x00, 0x00, 0x00];
    assert(parse_aps_frame(inter_pan[], f) == -1);
}
