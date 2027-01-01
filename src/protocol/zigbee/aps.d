module protocol.zigbee.aps;

version (zigbee):

import urt.endian;
version (pcap_cli)
    import urt.string.format : concat;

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
    extended_header = 0x1000,
    command_ack = 0x2000,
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
        ulong addr = (ulong(aps.pan_id) << 16) | aps.src;
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.zigbee_aps) << 60;
        return addr;
    }

    static ulong extract_dst(const(Packet)* p) pure nothrow @nogc
    {
        ref aps = p.hdr!APSFrame();
        ulong addr = (ulong(aps.pan_id) << 16) | aps.dst;
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.zigbee_aps) << 60;
        return addr;
    }

    static bool is_multicast(ulong address) pure nothrow @nogc
        => (address & 0xFFFF) >= 0xFFFB;

    version (pcap_cli)
    static ptrdiff_t format_text(const(Packet)* p, char[] buffer) nothrow @nogc
    {
        ref const f = p.hdr!APSFrame;
        char[] result = buffer.concat("zigbee-aps ", f.type, " ", f.delivery_mode, " src=", f.src, ":", f.src_endpoint, " dst=", f.dst, ":", f.dst_endpoint, " profile=", f.profile_id, " cluster=", f.cluster_id, " lqi=", f.last_hop_lqi, " rssi=", f.last_hop_rssi, "dBm");
        return !buffer.ptr || result.ptr ? cast(ptrdiff_t)result.length : -1;
    }
}

version (pcap_cli)
unittest
{
    StackPacket packet;
    ref frame = packet.init!APSFrame(null);
    frame.type = APSFrameType.command;
    frame.delivery_mode = APSDeliveryMode.group;
    frame.src = 1234;
    frame.src_endpoint = 1;
    frame.dst = 5678;
    frame.dst_endpoint = 2;
    frame.profile_id = 260;
    frame.cluster_id = 6;
    frame.last_hop_lqi = 150;
    frame.last_hop_rssi = -65;

    enum expected = "zigbee-aps APSFrameType.command APSDeliveryMode.group src=1234:1 dst=5678:2 profile=260 cluster=6 lqi=150 rssi=-65dBm";
    char[expected.length] text = void;
    assert(APSFrame.format_text(&packet.packet, null) == expected.length);
    assert(APSFrame.format_text(&packet.packet, text[]) == expected.length);
    assert(text[] == expected);
    assert(APSFrame.format_text(&packet.packet, text[0 .. $ - 1]) == -1);
}

// pan_id, src and a unicast or broadcast dst come from the NWK header
ptrdiff_t parse_aps_frame(const void[] packet, out APSFrame frame) pure
{
    auto p = cast(const(ubyte)[])packet;
    if (p.length < 2)
        return -1;

    ubyte control = p[0];
    auto type = cast(APSFrameType)(control & 3);
    auto mode = cast(APSDeliveryMode)((control >> 2) & 3);
    bool addressed = type == APSFrameType.data || (type == APSFrameType.ack && !(control & 0x10));
    if (!valid_aps_shape(type, mode, addressed, (control & 0x80) != 0))
        return -1;
    frame.type = type;
    frame.delivery_mode = mode;
    frame.security = (control & 0x20) != 0;
    frame.ack_request = (control & 0x40) != 0;
    if (type == APSFrameType.ack && !addressed)
        frame.flags |= APSFlags.command_ack;
    if (control & 0x80)
        frame.flags |= APSFlags.extended_header;

    size_t i = 1;
    if (addressed)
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
        if (frame.fragmentation == APSFragmentation.reserved)
            return -1;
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
    bool addressed = frame.type == APSFrameType.data || (frame.type == APSFrameType.ack && !(frame.flags & APSFlags.command_ack));
    bool extended = (frame.flags & APSFlags.extended_header) || frame.fragmentation != APSFragmentation.none;
    if (buffer.length < 2 || frame.fragmentation == APSFragmentation.reserved || !valid_aps_shape(frame.type, frame.delivery_mode, addressed, extended))
        return -1;

    auto p = cast(ubyte[])buffer;
    size_t i = 0;

    ubyte control = cast(ubyte)frame.type;
    control |= (cast(ubyte)frame.delivery_mode) << 2;
    control |= frame.security ? 0x20 : 0;
    control |= frame.ack_request ? 0x40 : 0;
    control |= extended ? 0x80 : 0;
    if (frame.type == APSFrameType.ack && !addressed)
        control |= 0x10;
    p[i++] = control;

    if (addressed)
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

    if (extended)
    {
        bool fragmented = frame.fragmentation != APSFragmentation.none;
        if (buffer.length < i + (!fragmented ? 1 : frame.type == APSFrameType.ack ? 3 : 2))
            return -1;
        p[i++] = cast(ubyte)frame.fragmentation;
        if (fragmented)
        {
            p[i++] = frame.block_number;
            if (frame.type == APSFrameType.ack)
                p[i++] = frame.ack_bitfield;
        }
    }

    return i;
}

private bool valid_aps_shape(APSFrameType type, APSDeliveryMode mode, bool addressed, bool extended) pure
{
    if (type == APSFrameType.inter_pan || mode == APSDeliveryMode.reserved)
        return false;
    if (type == APSFrameType.ack && mode == APSDeliveryMode.group)
        return false;
    return addressed || (mode != APSDeliveryMode.group && !extended);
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
    assert(format_aps_frame(f, buffer[0 .. 8]) == -1);

    static immutable ubyte[2] command = [0x21, 0x07];
    assert(parse_aps_frame(command[], f) == 2);
    assert(f.type == APSFrameType.command && f.security && !f.ack_request && f.counter == 7);
    assert(format_aps_frame(f, buffer[]) == 2 && buffer[0 .. 2] == command);
    assert(parse_aps_frame(command[0 .. 1], f) == -1 && parse_aps_frame(null, f) == -1);
    assert(format_aps_frame(f, buffer[0 .. 1]) == -1);

    static immutable ubyte[8] ack = [0x02, 0x02, 0x06, 0x00, 0x04, 0x01, 0x01, 0x2A];
    assert(parse_aps_frame(ack[], f) == 8);
    assert(f.type == APSFrameType.ack && f.dst_endpoint == 2 && f.src_endpoint == 1 && f.counter == 0x2A);
    assert(format_aps_frame(f, buffer[]) == 8 && buffer[0 .. 8] == ack);

    static immutable ubyte[2] command_ack = [0x12, 0x09];
    assert(parse_aps_frame(command_ack[], f) == 2 && f.type == APSFrameType.ack && f.counter == 9);
    assert(format_aps_frame(f, buffer[]) == 2 && buffer[0 .. 2] == command_ack);

    static immutable ubyte[8] broadcast = [0x08, 0x01, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2D];
    assert(parse_aps_frame(broadcast[], f) == 8 && f.delivery_mode == APSDeliveryMode.broadcast && f.dst_endpoint == 1);
    assert(format_aps_frame(f, buffer[]) == 8 && buffer[0 .. 8] == broadcast);

    static immutable ubyte[8] reserved_mode = [0x04, 0x01, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2D];
    assert(parse_aps_frame(reserved_mode[], f) == -1);
    assert(parse_aps_frame(group[0 .. 8], f) == -1);

    static immutable ubyte[10] fragment = [0xC0, 0x01, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2C, 0x01, 0x03];
    assert(parse_aps_frame(fragment[], f) == 10);
    assert(f.fragmentation == APSFragmentation.first && f.block_number == 3 && f.ack_request);
    assert(format_aps_frame(f, buffer[]) == 10 && buffer[0 .. 10] == fragment);
    assert(parse_aps_frame(fragment[0 .. 9], f) == -1);
    assert(parse_aps_frame(fragment[0 .. 8], f) == -1);

    static immutable ubyte[9] unfragmented = [0x80, 0x01, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2C, 0x00];
    assert(parse_aps_frame(unfragmented[], f) == 9 && f.fragmentation == APSFragmentation.none && (f.flags & APSFlags.extended_header));
    assert(format_aps_frame(f, buffer[]) == 9 && buffer[0 .. 9] == unfragmented);
    assert(format_aps_frame(f, buffer[0 .. 8]) == -1);

    static immutable ubyte[9] unfragmented_ack = [0x82, 0x02, 0x06, 0x00, 0x04, 0x01, 0x01, 0x2C, 0x00];
    assert(parse_aps_frame(unfragmented_ack[], f) == 9 && f.type == APSFrameType.ack && (f.flags & APSFlags.extended_header));
    assert(format_aps_frame(f, buffer[]) == 9 && buffer[0 .. 9] == unfragmented_ack);

    static immutable ubyte[2] group_command = [0x0D, 0x07];
    static immutable ubyte[3] extended_command = [0x81, 0x07, 0x00];
    static immutable ubyte[3] extended_command_ack = [0x92, 0x09, 0x00];
    assert(parse_aps_frame(group_command[], f) == -1);
    assert(parse_aps_frame(extended_command[], f) == -1);
    assert(parse_aps_frame(extended_command_ack[], f) == -1);
    assert(parse_aps_frame(command[], f) == 2);
    f.delivery_mode = APSDeliveryMode.group;
    assert(format_aps_frame(f, buffer[]) == -1);
    f.delivery_mode = APSDeliveryMode.unicast;
    f.flags |= APSFlags.extended_header;
    assert(format_aps_frame(f, buffer[]) == -1);
    assert(parse_aps_frame(command_ack[], f) == 2);
    f.flags |= APSFlags.extended_header;
    assert(format_aps_frame(f, buffer[]) == -1);

    static immutable ubyte[11] fragment_ack = [0x82, 0x02, 0x06, 0x00, 0x04, 0x01, 0x01, 0x2C, 0x01, 0x00, 0x07];
    assert(parse_aps_frame(fragment_ack[], f) == 11 && f.block_number == 0 && f.ack_bitfield == 0x07);
    assert(format_aps_frame(f, buffer[]) == 11 && buffer[0 .. 11] == fragment_ack);
    assert(parse_aps_frame(fragment_ack[0 .. 10], f) == -1);
    assert(format_aps_frame(f, buffer[0 .. 10]) == -1);

    static immutable ubyte[4] inter_pan = [0x03, 0x00, 0x00, 0x00];
    assert(parse_aps_frame(inter_pan[], f) == -1);
    f.type = APSFrameType.inter_pan;
    assert(format_aps_frame(f, buffer[]) == -1);

    static immutable ubyte[9] group_ack = [0x0E, 0x34, 0x12, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2B];
    assert(parse_aps_frame(group_ack[], f) == -1);
    assert(parse_aps_frame(group[], f) == 9);
    f.type = APSFrameType.ack;
    assert(format_aps_frame(f, buffer[]) == -1);

    static immutable ubyte[10] reserved_fragmentation = [0x80, 0x01, 0x06, 0x00, 0x04, 0x01, 0x02, 0x2C, 0x03, 0x00];
    assert(parse_aps_frame(reserved_fragmentation[], f) == -1);
}

unittest
{
    StackPacket packet;
    ref frame = packet.init!APSFrame(null);
    packet.packet.vlan = 0xB123;
    frame.src = 0x4567;
    frame.dst = 0xFFFD;

    static immutable ushort[3] pans = [ 0x7FFF, 0x8000, 0xFFFE ];
    static immutable ulong[3] prefixes = [ 0x612300007FFF0000UL, 0x6123000080000000UL, 0x61230000FFFE0000UL ];
    foreach (i, pan; pans)
    {
        frame.pan_id = pan;
        const prefix = prefixes[i];
        assert(APSFrame.extract_src(&packet.packet) == (prefix | 0x4567));
        assert(APSFrame.extract_dst(&packet.packet) == (prefix | 0xFFFD));
    }
}
