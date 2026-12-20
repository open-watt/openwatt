module router.iface.lowpan;

import router.iface.packet : PacketType;

nothrow @nogc:


// An IPv6 datagram and the link it crosses, between the radio and the layer that routes over it.
// Sent with no dst, the radio takes the link destination from the datagram's own.
struct LowpanFrame
{
    enum Type = PacketType._6lowpan;

    enum ubyte secured = 1 << 0;    // MAC security: asked for when sent, found when received
    enum ubyte meshed = 1 << 1;     // mesh_origin and mesh_final ride in a mesh header

    ubyte[8] dst;                   // link addresses in display order
    ubyte[8] src;
    ubyte[2] mesh_origin;
    ubyte[2] mesh_final;
    ubyte dst_length;
    ubyte src_length;
    ubyte flags;
    ubyte hops;
}
static assert(LowpanFrame.sizeof == 24);


enum ubyte lowpan_dispatch_ipv6 = 0x41;
enum size_t lowpan_ipv6_header = 40;
enum size_t lowpan_udp_header = 8;
enum size_t lowpan_max_compressed = 48;
enum size_t lowpan_max_expanded = lowpan_ipv6_header + lowpan_udp_header;
enum size_t lowpan_frag1_size = 4;
enum size_t lowpan_fragn_size = 5;
enum size_t lowpan_max_datagram = 2047;

enum LowpanDispatch : ubyte
{
    none,
    ipv6,
    iphc,
    fragment_first,
    fragment_next,
    mesh,
    broadcast,
}

LowpanDispatch lowpan_dispatch(ubyte b) pure
{
    if (b == lowpan_dispatch_ipv6)
        return LowpanDispatch.ipv6;
    if (b == 0x50)
        return LowpanDispatch.broadcast;
    if ((b & 0xE0) == 0x60)
        return LowpanDispatch.iphc;
    if ((b & 0xF8) == 0xC0)
        return LowpanDispatch.fragment_first;
    if ((b & 0xF8) == 0xE0)
        return LowpanDispatch.fragment_next;
    if ((b & 0xC0) == 0x80)
        return LowpanDispatch.mesh;
    return LowpanDispatch.none;
}

struct LowpanContext
{
    ubyte[16] prefix;
    ubyte bits;         // 0 = unused
}

// link addresses in display order: 2 bytes short, 8 bytes extended, empty where the frame carries none
struct LowpanLink
{
    const(ubyte)[] src;
    const(ubyte)[] dst;
}

struct LowpanFragment
{
    ushort size;        // the whole datagram, uncompressed
    ushort tag;
    ushort offset;      // bytes into the uncompressed datagram; a multiple of 8
    bool first;
}

struct LowpanMesh
{
    ubyte[8] origin;
    ubyte[8] final_;
    ubyte origin_length;
    ubyte final_length;
    ubyte hops;
}

bool lowpan_link_iid(const(ubyte)[] link, ubyte[] iid) pure
{
    if (link.length == 8)
    {
        iid[0 .. 8] = link[];
        iid[0] ^= 0x02;
        return true;
    }
    if (link.length == 2)
    {
        iid[0 .. 8] = 0;
        iid[3] = 0xFF;
        iid[4] = 0xFE;
        iid[6 .. 8] = link[];
        return true;
    }
    return false;
}

// the link address an on-link unicast address was formed from, or 0 where it was not formed from one
size_t lowpan_iid_link(const(ubyte)[] iid, ubyte[] link) pure
{
    if (iid[0 .. 6] == short_iid[])
    {
        link[0 .. 2] = iid[6 .. 8];
        return 2;
    }
    link[0 .. 8] = iid[0 .. 8];
    link[0] ^= 0x02;
    return 8;
}

// header holds the compressed headers on return; consumed is how much of the datagram they replace
size_t lowpan_compress(const(ubyte)[] datagram, ref const LowpanLink link, const(LowpanContext)[] contexts,
                       ref ubyte[lowpan_max_compressed] header, out size_t consumed) pure
{
    if (datagram.length < lowpan_ipv6_header || (datagram[0] >> 4) != 6)
        return 0;

    ubyte traffic_class = cast(ubyte)((datagram[0] << 4) | (datagram[1] >> 4));
    uint flow = ((datagram[1] & 0x0F) << 16) | (datagram[2] << 8) | datagram[3];
    ubyte ecn_dscp = cast(ubyte)((traffic_class << 6) | (traffic_class >> 2));
    ubyte next_header = datagram[6];
    ubyte hop_limit = datagram[7];
    const(ubyte)[] src = datagram[8 .. 24];
    const(ubyte)[] dst = datagram[24 .. 40];

    bool udp = next_header == 17 && datagram.length >= lowpan_ipv6_header + lowpan_udp_header;

    ubyte b0 = 0x60, b1;
    size_t n = 2;

    ubyte sci, dci;
    const(LowpanContext)* src_context = match_context(src, contexts, sci);
    const(LowpanContext)* dst_context = dst[0] == 0xFF ? null : match_context(dst, contexts, dci);
    ubyte[16] src_inline = void, dst_inline = void;
    size_t src_length, dst_length;
    uint sam, dam;
    bool sac, dac;

    if (src == unspecified[])
        sac = true;
    else
    {
        if (src_context)
        {
            sam = compress_unicast(src, link.src, src_context, src_inline, src_length);
            sac = sam != 0;
        }
        if (!sac)
        {
            sci = 0;
            sam = compress_unicast(src, link.src, null, src_inline, src_length);
        }
    }

    if (dst[0] == 0xFF)
        dam = compress_multicast(dst, dst_inline, dst_length);
    else
    {
        if (dst_context)
        {
            dam = compress_unicast(dst, link.dst, dst_context, dst_inline, dst_length);
            dac = dam != 0;
        }
        if (!dac)
        {
            dci = 0;
            dam = compress_unicast(dst, link.dst, null, dst_inline, dst_length);
        }
    }

    if (sci | dci)
    {
        b1 |= 0x80;
        header[n++] = cast(ubyte)((sci << 4) | dci);
    }

    if (flow == 0 && traffic_class == 0)
        b0 |= 3 << 3;
    else if (flow == 0)
    {
        b0 |= 2 << 3;
        header[n++] = ecn_dscp;
    }
    else
    {
        if (traffic_class >> 2)
            header[n++] = ecn_dscp;
        else
            b0 |= 1 << 3;
        header[n] = cast(ubyte)(flow >> 16);
        if (!(traffic_class >> 2))
            header[n] |= ecn_dscp & 0xC0;
        header[n + 1] = cast(ubyte)(flow >> 8);
        header[n + 2] = cast(ubyte)flow;
        n += 3;
    }

    if (udp)
        b0 |= 1 << 2;
    else
        header[n++] = next_header;

    if (hop_limit == 1)
        b0 |= 1;
    else if (hop_limit == 64)
        b0 |= 2;
    else if (hop_limit == 255)
        b0 |= 3;
    else
        header[n++] = hop_limit;

    b1 |= (sac ? 0x40 : 0) | (sam << 4);
    header[n .. n + src_length] = src_inline[0 .. src_length];
    n += src_length;

    b1 |= (dst[0] == 0xFF ? 0x08 : 0) | (dac ? 0x04 : 0) | dam;
    header[n .. n + dst_length] = dst_inline[0 .. dst_length];
    n += dst_length;

    consumed = lowpan_ipv6_header;
    if (udp)
    {
        const(ubyte)[] u = datagram[lowpan_ipv6_header .. lowpan_ipv6_header + lowpan_udp_header];
        ushort sp = (u[0] << 8) | u[1], dp = (u[2] << 8) | u[3];
        if ((sp & 0xFFF0) == 0xF0B0 && (dp & 0xFFF0) == 0xF0B0)
        {
            header[n++] = 0xF3;
            header[n++] = cast(ubyte)((sp << 4) | (dp & 0x0F));
        }
        else if ((dp & 0xFF00) == 0xF000)
        {
            header[n++] = 0xF1;
            header[n .. n + 2] = u[0 .. 2];
            header[n + 2] = u[3];
            n += 3;
        }
        else if ((sp & 0xFF00) == 0xF000)
        {
            header[n++] = 0xF2;
            header[n] = u[1];
            header[n + 1 .. n + 3] = u[2 .. 4];
            n += 3;
        }
        else
        {
            header[n++] = 0xF0;
            header[n .. n + 4] = u[0 .. 4];
            n += 4;
        }
        header[n .. n + 2] = u[6 .. 8];
        n += 2;
        consumed += lowpan_udp_header;
    }

    header[0] = b0;
    header[1] = b1;
    return n;
}

// frame starts at the IPHC dispatch; datagram_size is the whole datagram where a fragment header gave it, else 0
size_t lowpan_decompress(const(ubyte)[] frame, ref const LowpanLink link, const(LowpanContext)[] contexts,
                         ref ubyte[lowpan_max_expanded] header, out size_t consumed, size_t datagram_size = 0) pure
{
    if (frame.length < 2 || (frame[0] & 0xE0) != 0x60)
        return 0;
    ubyte b0 = frame[0], b1 = frame[1];
    size_t n = 2;

    bool take(size_t count, ref const(ubyte)[] field)
    {
        if (frame.length < n + count)
            return false;
        field = frame[n .. n + count];
        n += count;
        return true;
    }

    const(ubyte)[] f;
    ubyte sci, dci;
    if (b1 & 0x80)
    {
        if (!take(1, f))
            return 0;
        sci = f[0] >> 4;
        dci = f[0] & 0x0F;
    }

    ubyte ecn_dscp;
    uint flow;
    switch ((b0 >> 3) & 3)
    {
        case 0:
            if (!take(4, f))
                return 0;
            ecn_dscp = f[0];
            flow = ((f[1] & 0x0F) << 16) | (f[2] << 8) | f[3];
            break;
        case 1:
            if (!take(3, f))
                return 0;
            ecn_dscp = f[0] & 0xC0;
            flow = ((f[0] & 0x0F) << 16) | (f[1] << 8) | f[2];
            break;
        case 2:
            if (!take(1, f))
                return 0;
            ecn_dscp = f[0];
            break;
        default:
            break;
    }
    ubyte traffic_class = cast(ubyte)((ecn_dscp << 2) | (ecn_dscp >> 6));
    header[0] = cast(ubyte)(0x60 | (traffic_class >> 4));
    header[1] = cast(ubyte)((traffic_class << 4) | (flow >> 16));
    header[2] = cast(ubyte)(flow >> 8);
    header[3] = cast(ubyte)flow;

    bool nhc = (b0 & 0x04) != 0;
    if (!nhc)
    {
        if (!take(1, f))
            return 0;
        header[6] = f[0];
    }

    static immutable ubyte[4] hop_limits = [0, 1, 64, 255];
    header[7] = hop_limits[b0 & 3];
    if ((b0 & 3) == 0)
    {
        if (!take(1, f))
            return 0;
        header[7] = f[0];
    }

    static immutable ubyte[4] unicast_inline = [16, 8, 2, 0];
    uint sam = (b1 >> 4) & 3;
    if (b1 & 0x40)
    {
        if (sam == 0)
            header[8 .. 24] = 0;
        else
        {
            const(LowpanContext)* c = context(contexts, sci);
            if (!c || !take(unicast_inline[sam], f) || !expand_unicast(sam, f, link.src, c, header[8 .. 24]))
                return 0;
        }
    }
    else if (!take(unicast_inline[sam], f) || !expand_unicast(sam, f, link.src, null, header[8 .. 24]))
        return 0;

    uint dam = b1 & 3;
    bool dac = (b1 & 0x04) != 0;
    if (b1 & 0x08)
    {
        ubyte[] dst = header[24 .. 40];
        dst[] = 0;
        dst[0] = 0xFF;
        if (dac)
        {
            const(LowpanContext)* c = context(contexts, dci);
            if (dam != 0 || !c || !take(6, f))
                return 0;
            dst[1] = f[0];
            dst[2] = f[1];
            dst[3] = c.bits;
            dst[4 .. 12] = c.prefix[0 .. 8];
            dst[12 .. 16] = f[2 .. 6];
        }
        else switch (dam)
        {
            case 0:
                if (!take(16, f))
                    return 0;
                dst[] = f[];
                break;
            case 1:
                if (!take(6, f))
                    return 0;
                dst[1] = f[0];
                dst[11 .. 16] = f[1 .. 6];
                break;
            case 2:
                if (!take(4, f))
                    return 0;
                dst[1] = f[0];
                dst[13 .. 16] = f[1 .. 4];
                break;
            default:
                if (!take(1, f))
                    return 0;
                dst[1] = 0x02;
                dst[15] = f[0];
                break;
        }
    }
    else
    {
        const(LowpanContext)* c = dac ? context(contexts, dci) : null;
        if (dac && (dam == 0 || !c))
            return 0;
        if (!take(unicast_inline[dam], f) || !expand_unicast(dam, f, link.dst, c, header[24 .. 40]))
            return 0;
    }

    size_t expanded = lowpan_ipv6_header;
    if (nhc)
    {
        // TODO: extension header NHC (RFC 6282 4.2); Thread's MPL tunnels arrive that way
        if (!take(1, f) || (f[0] & 0xF8) != 0xF0)
            return 0;
        ubyte udp = f[0];
        // TODO: elided UDP checksum (C=1) needs the upper layer's authorisation to recompute
        if (udp & 0x04)
            return 0;
        ubyte[] u = header[lowpan_ipv6_header .. lowpan_max_expanded];
        switch (udp & 3)
        {
            case 0:
                if (!take(4, f))
                    return 0;
                u[0 .. 4] = f[];
                break;
            case 1:
                if (!take(3, f))
                    return 0;
                u[0 .. 2] = f[0 .. 2];
                u[2] = 0xF0;
                u[3] = f[2];
                break;
            case 2:
                if (!take(3, f))
                    return 0;
                u[0] = 0xF0;
                u[1] = f[0];
                u[2 .. 4] = f[1 .. 3];
                break;
            default:
                if (!take(1, f))
                    return 0;
                u[0] = 0xF0;
                u[1] = 0xB0 | (f[0] >> 4);
                u[2] = 0xF0;
                u[3] = 0xB0 | (f[0] & 0x0F);
                break;
        }
        if (!take(2, f))
            return 0;
        u[6 .. 8] = f[];
        header[6] = 17;
        expanded += lowpan_udp_header;
    }

    size_t total = datagram_size ? datagram_size : expanded + frame.length - n;
    if (total < expanded || total > ushort.max)
        return 0;
    size_t payload = total - lowpan_ipv6_header;
    header[4] = cast(ubyte)(payload >> 8);
    header[5] = cast(ubyte)payload;
    if (nhc)
    {
        header[lowpan_ipv6_header + 4] = cast(ubyte)(payload >> 8);
        header[lowpan_ipv6_header + 5] = cast(ubyte)payload;
    }

    consumed = n;
    return expanded;
}

size_t lowpan_parse_fragment(const(ubyte)[] frame, out LowpanFragment fragment) pure
{
    if (frame.length < lowpan_frag1_size)
        return 0;
    fragment.first = (frame[0] & 0xF8) == 0xC0;
    if (!fragment.first && ((frame[0] & 0xF8) != 0xE0 || frame.length < lowpan_fragn_size))
        return 0;
    fragment.size = ((frame[0] & 0x07) << 8) | frame[1];
    fragment.tag = (frame[2] << 8) | frame[3];
    if (fragment.first)
        return lowpan_frag1_size;
    fragment.offset = frame[4] * 8;
    return lowpan_fragn_size;
}

size_t lowpan_write_fragment(ubyte[] buffer, ref const LowpanFragment fragment) pure
{
    debug assert(fragment.size <= lowpan_max_datagram && (fragment.offset & 7) == 0);
    buffer[0] = cast(ubyte)((fragment.first ? 0xC0 : 0xE0) | (fragment.size >> 8));
    buffer[1] = cast(ubyte)fragment.size;
    buffer[2] = cast(ubyte)(fragment.tag >> 8);
    buffer[3] = cast(ubyte)fragment.tag;
    if (fragment.first)
        return lowpan_frag1_size;
    buffer[4] = cast(ubyte)(fragment.offset / 8);
    return lowpan_fragn_size;
}

size_t lowpan_parse_mesh(const(ubyte)[] frame, out LowpanMesh mesh) pure
{
    if (frame.length < 1 || (frame[0] & 0xC0) != 0x80)
        return 0;
    mesh.origin_length = frame[0] & 0x20 ? 2 : 8;
    mesh.final_length = frame[0] & 0x10 ? 2 : 8;
    mesh.hops = frame[0] & 0x0F;
    size_t n = 1;
    if (mesh.hops == 0x0F)
    {
        if (frame.length < 2)
            return 0;
        mesh.hops = frame[n++];
    }
    if (frame.length < n + mesh.origin_length + mesh.final_length)
        return 0;
    mesh.origin[0 .. mesh.origin_length] = frame[n .. n + mesh.origin_length];
    n += mesh.origin_length;
    mesh.final_[0 .. mesh.final_length] = frame[n .. n + mesh.final_length];
    return n + mesh.final_length;
}

size_t lowpan_write_mesh(ubyte[] buffer, ref const LowpanMesh mesh) pure
{
    debug assert((mesh.origin_length == 2 || mesh.origin_length == 8) && (mesh.final_length == 2 || mesh.final_length == 8));
    buffer[0] = 0x80 | (mesh.origin_length == 2 ? 0x20 : 0) | (mesh.final_length == 2 ? 0x10 : 0);
    size_t n = 1;
    if (mesh.hops < 0x0F)
        buffer[0] |= mesh.hops;
    else
    {
        buffer[0] |= 0x0F;
        buffer[n++] = mesh.hops;
    }
    buffer[n .. n + mesh.origin_length] = mesh.origin[0 .. mesh.origin_length];
    n += mesh.origin_length;
    buffer[n .. n + mesh.final_length] = mesh.final_[0 .. mesh.final_length];
    return n + mesh.final_length;
}


unittest
{
    static immutable ubyte[8] ext_a = [0x02, 0x11, 0x22, 0xFF, 0xFE, 0x33, 0x44, 0x55];
    static immutable ubyte[8] ext_b = [0x02, 0x11, 0x22, 0xFF, 0xFE, 0x33, 0x44, 0x66];
    static immutable ubyte[2] short_a = [0x04, 0x00], short_b = [0x04, 0x01];

    static void put(ubyte[] to, scope const(ubyte)[] bytes...)
    {
        to[] = bytes[];
    }

    static void address(ubyte[] to, const(ubyte)[] prefix, const(ubyte)[] link)
    {
        to[0 .. 8] = prefix[0 .. 8];
        lowpan_link_iid(link, to[8 .. 16]);
    }

    static immutable ubyte[8] link_local = [0xFE, 0x80, 0, 0, 0, 0, 0, 0];
    LowpanContext[1] contexts;
    put(contexts[0].prefix[0 .. 8], 0xFD, 0x00, 0x0D, 0xB8, 0x00, 0x00, 0x00, 0x00);
    contexts[0].bits = 64;

    ubyte[128] joined;
    const(ubyte)[] join(const(ubyte)[] head, const(ubyte)[] tail)
    {
        joined[0 .. head.length] = head[];
        joined[head.length .. head.length + tail.length] = tail[];
        return joined[0 .. head.length + tail.length];
    }

    ubyte[64] datagram;
    datagram[0] = 0x60;
    datagram[5] = 24;
    datagram[6] = 58;
    datagram[7] = 64;
    address(datagram[8 .. 24], link_local[], ext_a[]);
    address(datagram[24 .. 40], link_local[], ext_b[]);
    foreach (i; 40 .. 64)
        datagram[i] = cast(ubyte)i;

    ubyte[lowpan_max_compressed] header;
    ubyte[lowpan_max_expanded] expanded;
    size_t consumed, used;
    LowpanLink link = LowpanLink(ext_a[], ext_b[]);

    // link-local echo between two extended addresses: everything but the next header is elided
    size_t n = lowpan_compress(datagram[], link, contexts[], header, consumed);
    static immutable ubyte[3] echo_header = [0x7A, 0x33, 0x3A];
    assert(n == 3 && consumed == 40 && header[0 .. 3] == echo_header[]);
    assert(lowpan_decompress(join(header[0 .. n], datagram[40 .. 64]), link, contexts[], expanded, used) == 40 && used == 3);
    assert(expanded[0 .. 40] == datagram[0 .. 40]);

    // the same addresses over a link that does not carry them go inline as 64-bit IIDs
    LowpanLink other = LowpanLink(short_a[], short_b[]);
    n = lowpan_compress(datagram[], other, contexts[], header, consumed);
    assert(n == 19 && header[1] == 0x11);
    assert(lowpan_decompress(join(header[0 .. n], datagram[40 .. 64]), other, contexts[], expanded, used) == 40);
    assert(expanded[0 .. 40] == datagram[0 .. 40]);

    // context addresses formed from short link addresses, UDP between compressible ports
    address(datagram[8 .. 24], contexts[0].prefix[], short_a[]);
    address(datagram[24 .. 40], contexts[0].prefix[], short_b[]);
    datagram[6] = 17;
    put(datagram[40 .. 48], 0xF0, 0xB1, 0xF0, 0xB2, 0x00, 0x18, 0xAB, 0xCD);
    n = lowpan_compress(datagram[], other, contexts[], header, consumed);
    assert(n == 6 && consumed == 48);
    static immutable ubyte[6] udp_header = [0x7E, 0x77, 0xF3, 0x12, 0xAB, 0xCD];
    assert(header[0 .. 6] == udp_header[]);
    assert(lowpan_decompress(join(header[0 .. n], datagram[48 .. 64]), other, contexts[], expanded, used) == 48 && used == 6);
    assert(expanded[] == datagram[0 .. 48]);
    // a fragment's header carries the datagram size the lengths are rebuilt from
    assert(lowpan_decompress(header[0 .. n], other, contexts[], expanded, used, 64) == 48);
    assert(expanded[] == datagram[0 .. 48]);

    // context addresses with a short IID that the link does not carry, ordinary ports
    LowpanLink none;
    put(datagram[40 .. 44], 0x4D, 0x4C, 0x4D, 0x4C);
    n = lowpan_compress(datagram[], none, contexts[], header, consumed);
    assert(header[1] == 0x66 && n == 2 + 2 + 2 + 1 + 4 + 2);
    assert(lowpan_decompress(join(header[0 .. n], datagram[48 .. 64]), none, contexts[], expanded, used) == 48);
    assert(expanded[] == datagram[0 .. 48]);

    // multicast forms, an unspecified source, traffic class and flow label, an uncommon hop limit
    static immutable ubyte[16][4] groups = [
        [0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01],
        [0xFF, 0x03, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x12, 0x34, 0x56],
        [0xFF, 0x05, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01, 0x02, 0x03, 0x04, 0x05],
        [0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01, 0xFF, 0x33, 0x44, 0x55],
    ];
    static immutable ubyte[4] group_inline = [1, 4, 6, 6];
    foreach (i, ref group; groups)
    {
        put(datagram[0 .. 4], 0x6A, 0xB1, 0x23, 0x45);
        datagram[6] = 58;
        datagram[7] = 17;
        datagram[8 .. 24] = 0;
        datagram[24 .. 40] = group[];
        n = lowpan_compress(datagram[], none, contexts[], header, consumed);
        assert(n == 2 + 4 + 1 + 1 + group_inline[i] && (header[1] & 0xF8) == 0x48);
        assert(lowpan_decompress(join(header[0 .. n], datagram[40 .. 64]), none, contexts[], expanded, used) == 40);
        assert(expanded[0 .. 40] == datagram[0 .. 40]);
    }

    // a flow label without a DSCP, and a DSCP without a flow label
    put(datagram[0 .. 4], 0x60, 0x11, 0x23, 0x45);
    n = lowpan_compress(datagram[], none, contexts[], header, consumed);
    assert(((header[0] >> 3) & 3) == 1);
    assert(lowpan_decompress(join(header[0 .. n], datagram[40 .. 64]), none, contexts[], expanded, used) == 40);
    assert(expanded[0 .. 40] == datagram[0 .. 40]);
    put(datagram[0 .. 4], 0x6B, 0x80, 0, 0);
    n = lowpan_compress(datagram[], none, contexts[], header, consumed);
    assert(((header[0] >> 3) & 3) == 2);
    assert(lowpan_decompress(join(header[0 .. n], datagram[40 .. 64]), none, contexts[], expanded, used) == 40);
    assert(expanded[0 .. 40] == datagram[0 .. 40]);

    // truncated headers are refused at every length
    foreach (cut; 0 .. n)
        assert(lowpan_decompress(header[0 .. cut], none, contexts[], expanded, used, 64) == 0);

    ubyte[8] wire;
    LowpanFragment fragment = LowpanFragment(1280, 0xBEEF, 96, false), parsed;
    static immutable ubyte[5] fragn = [0xE5, 0x00, 0xBE, 0xEF, 12];
    assert(lowpan_write_fragment(wire[], fragment) == 5 && wire[0 .. 5] == fragn[]);
    assert(lowpan_parse_fragment(wire[0 .. 5], parsed) == 5 && parsed == fragment);
    fragment.first = true;
    fragment.offset = 0;
    assert(lowpan_write_fragment(wire[], fragment) == 4 && wire[0] == 0xC5);
    assert(lowpan_parse_fragment(wire[0 .. 4], parsed) == 4 && parsed == fragment);
    assert(lowpan_parse_fragment(wire[0 .. 3], parsed) == 0);

    LowpanMesh mesh, got;
    mesh.origin[0 .. 2] = short_a[];
    mesh.final_[0 .. 2] = short_b[];
    mesh.origin_length = mesh.final_length = 2;
    mesh.hops = 14;
    assert(lowpan_write_mesh(wire[], mesh) == 5 && wire[0] == 0xBE);
    assert(lowpan_parse_mesh(wire[0 .. 5], got) == 5 && got == mesh);
    mesh.hops = 40;
    assert(lowpan_write_mesh(wire[], mesh) == 6 && wire[0] == 0xBF && wire[1] == 40);
    assert(lowpan_parse_mesh(wire[0 .. 6], got) == 6 && got == mesh);

    assert(lowpan_dispatch(0x7A) == LowpanDispatch.iphc && lowpan_dispatch(0xC5) == LowpanDispatch.fragment_first);
    assert(lowpan_dispatch(0xE5) == LowpanDispatch.fragment_next && lowpan_dispatch(0xBE) == LowpanDispatch.mesh);
    assert(lowpan_dispatch(0x41) == LowpanDispatch.ipv6 && lowpan_dispatch(0x08) == LowpanDispatch.none);

    ubyte[8] back;
    ubyte[8] iid;
    assert(lowpan_link_iid(short_a[], iid[]) && lowpan_iid_link(iid[], back[]) == 2 && back[0 .. 2] == short_a[]);
    assert(lowpan_link_iid(ext_a[], iid[]) && lowpan_iid_link(iid[], back[]) == 8 && back[] == ext_a[]);
}


private:

immutable ubyte[16] unspecified = 0;
immutable ubyte[6] short_iid = [0, 0, 0, 0xFF, 0xFE, 0];

const(LowpanContext)* context(const(LowpanContext)[] contexts, ubyte id) pure
    => id < contexts.length && contexts[id].bits != 0 ? &contexts[id] : null;

bool prefix_matches(const(ubyte)[] address, ref const LowpanContext c) pure
{
    size_t whole = c.bits / 8;
    if (address[0 .. whole] != c.prefix[0 .. whole])
        return false;
    ubyte mask = cast(ubyte)(0xFF00 >> (c.bits & 7));
    return whole == 16 || ((address[whole] ^ c.prefix[whole]) & mask) == 0;
}

const(LowpanContext)* match_context(const(ubyte)[] address, const(LowpanContext)[] contexts, out ubyte id) pure
{
    const(LowpanContext)* best;
    foreach (i, ref c; contexts[0 .. contexts.length < 16 ? contexts.length : 16])
    {
        if (c.bits == 0 || !prefix_matches(address, c) || (best && best.bits >= c.bits))
            continue;
        best = &c;
        id = cast(ubyte)i;
    }
    return best;
}

// mode is the IPHC SAM/DAM: 0 carries the address whole, 1 the IID, 2 a short IID, 3 nothing
bool expand_unicast(uint mode, const(ubyte)[] inline, const(ubyte)[] link, const(LowpanContext)* c, ubyte[] address) pure
{
    if (mode == 0)
    {
        address[0 .. 16] = inline[0 .. 16];
        return true;
    }
    address[0 .. 16] = 0;
    if (mode == 1)
        address[8 .. 16] = inline[0 .. 8];
    else if (mode == 2)
    {
        address[11] = 0xFF;
        address[12] = 0xFE;
        address[14 .. 16] = inline[0 .. 2];
    }
    else if (!lowpan_link_iid(link, address[8 .. 16]))
        return false;

    if (!c)
    {
        address[0] = 0xFE;
        address[1] = 0x80;
        return true;
    }
    size_t whole = c.bits / 8;
    address[0 .. whole] = c.prefix[0 .. whole];
    if (whole < 16)
    {
        ubyte mask = cast(ubyte)(0xFF00 >> (c.bits & 7));
        address[whole] = cast(ubyte)((address[whole] & ~mask) | (c.prefix[whole] & mask));
    }
    return true;
}

uint compress_unicast(const(ubyte)[] address, const(ubyte)[] link, const(LowpanContext)* c, ref ubyte[16] inline, out size_t length) pure
{
    ubyte[16] trial = void;
    if (expand_unicast(3, null, link, c, trial[]) && trial[] == address[])
        return 3;
    if (expand_unicast(2, address[14 .. 16], link, c, trial[]) && trial[] == address[])
    {
        inline[0 .. 2] = address[14 .. 16];
        length = 2;
        return 2;
    }
    if (expand_unicast(1, address[8 .. 16], link, c, trial[]) && trial[] == address[])
    {
        inline[0 .. 8] = address[8 .. 16];
        length = 8;
        return 1;
    }
    if (!c)
    {
        inline[] = address[0 .. 16];
        length = 16;
    }
    return 0;
}

uint compress_multicast(const(ubyte)[] address, ref ubyte[16] inline, out size_t length) pure
{
    static bool zero(const(ubyte)[] bytes) pure
    {
        foreach (b; bytes)
            if (b != 0)
                return false;
        return true;
    }

    if (address[1] == 0x02 && zero(address[2 .. 15]))
    {
        inline[0] = address[15];
        length = 1;
        return 3;
    }
    if (zero(address[2 .. 13]))
    {
        inline[0] = address[1];
        inline[1 .. 4] = address[13 .. 16];
        length = 4;
        return 2;
    }
    if (zero(address[2 .. 11]))
    {
        inline[0] = address[1];
        inline[1 .. 6] = address[11 .. 16];
        length = 6;
        return 1;
    }
    inline[] = address[0 .. 16];
    length = 16;
    return 0;
}
