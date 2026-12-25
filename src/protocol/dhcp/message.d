module protocol.dhcp.message;

version (dhcp_client) version = DHCP;
version (dhcp_server) version = DHCP;
version (DHCP):

import urt.endian;
import urt.hash;
import urt.inet;
import urt.time;

import protocol.ip : IPv4Header, IPProtocol, pseudo_header_checksum_v4, parse_udp4;
import router.iface.endpoint : UdpHeader;

import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet : EtherType;

nothrow @nogc:


enum size_t DhcpMagicCookie = 0x63825363;
enum ushort DhcpClientPort = 68;
enum ushort DhcpServerPort = 67;

enum ubyte BootpRequest = 1;
enum ubyte BootpReply   = 2;

enum ubyte HType_Ethernet = 1;

enum DhcpMessageType : ubyte
{
    discover = 1,
    offer    = 2,
    request  = 3,
    decline  = 4,
    ack      = 5,
    nak      = 6,
    release  = 7,
    inform   = 8,
}

enum DhcpOption : ubyte
{
    pad                = 0,
    subnet_mask        = 1,
    router             = 3,
    dns                = 6,
    hostname           = 12,
    domain             = 15,
    broadcast_address  = 28,
    requested_address  = 50,
    lease_time         = 51,
    message_type       = 53,
    server_id          = 54,
    parameter_list     = 55,
    message            = 56,
    renewal_time       = 58,
    rebinding_time     = 59,
    vendor_class_id    = 60,
    client_identifier  = 61,
    end                = 255,
}

struct DhcpHeader
{
align(1):
    ubyte op;
    ubyte htype;
    ubyte hlen;
    ubyte hops;
    ubyte[4] xid;
    ubyte[2] secs;
    ubyte[2] flags;     // 0x8000 = broadcast
    ubyte[4] ciaddr;
    ubyte[4] yiaddr;
    ubyte[4] siaddr;
    ubyte[4] giaddr;
    ubyte[16] chaddr;
    ubyte[64] sname;
    ubyte[128] file;
    ubyte[4] magic;
}
static assert(DhcpHeader.sizeof == 240);


// Build buffer big enough for the BOOTP minimum (300 byte payload) plus IP+UDP.
enum size_t DhcpBuildBufSize = 590;

struct DhcpBuild
{
nothrow @nogc:
    ubyte[DhcpBuildBufSize] buf = void;
    size_t opt_offset;
    size_t total_len;     // populated by finish()
    bool failed;          // an option did not fit; finish() and transmit() refuse the frame

    // Initialise a BOOTP frame (op = BootpRequest or BootpReply).
    void start(ubyte op, MACAddress chaddr, uint xid, ushort secs, bool broadcast_flag)
    {
        buf[] = 0;
        auto h = cast(DhcpHeader*)(buf.ptr + IPv4Header.sizeof + UdpHeader.sizeof);
        h.op = op;
        h.htype = HType_Ethernet;
        h.hlen = 6;
        h.xid[0] = cast(ubyte)(xid >> 24);
        h.xid[1] = cast(ubyte)(xid >> 16);
        h.xid[2] = cast(ubyte)(xid >> 8);
        h.xid[3] = cast(ubyte)xid;
        h.secs[0] = cast(ubyte)(secs >> 8);
        h.secs[1] = cast(ubyte)secs;
        if (broadcast_flag)
            h.flags[0] = 0x80;
        h.chaddr[0 .. 6] = chaddr.b[];
        h.magic = [0x63, 0x82, 0x53, 0x63];
        opt_offset = IPv4Header.sizeof + UdpHeader.sizeof + DhcpHeader.sizeof;
        total_len = 0;
        failed = false;
    }

    // Mirror BOOTP fields server-side from the request: copies xid, secs, flags, giaddr, chaddr.
    void start_reply_from(ref const DhcpHeader req)
    {
        buf[] = 0;
        auto h = cast(DhcpHeader*)(buf.ptr + IPv4Header.sizeof + UdpHeader.sizeof);
        h.op = BootpReply;
        h.htype = HType_Ethernet;
        h.hlen = 6;
        h.xid = req.xid;
        h.flags = req.flags;
        h.giaddr = req.giaddr;
        h.chaddr = req.chaddr;
        h.magic = [0x63, 0x82, 0x53, 0x63];
        opt_offset = IPv4Header.sizeof + UdpHeader.sizeof + DhcpHeader.sizeof;
        total_len = 0;
        failed = false;
    }

    void set_ciaddr(IPAddr addr) { hdr().ciaddr = addr.b; }
    void set_yiaddr(IPAddr addr) { hdr().yiaddr = addr.b; }
    void set_siaddr(IPAddr addr) { hdr().siaddr = addr.b; }

    DhcpHeader* hdr()
        => cast(DhcpHeader*)(buf.ptr + IPv4Header.sizeof + UdpHeader.sizeof);

    // One byte is kept back for the END marker.
    bool fits(size_t length) const
        => !failed && length <= 255 && opt_offset + 2 + length <= DhcpBuildBufSize - 1;

    // Every option lands through here.
    bool add_raw_option(ubyte code, const(ubyte)[] data)
    {
        if (!fits(data.length))
        {
            failed = true;
            return false;
        }
        buf[opt_offset++] = code;
        buf[opt_offset++] = cast(ubyte)data.length;
        buf[opt_offset .. opt_offset + data.length] = data[];
        opt_offset += data.length;
        return true;
    }

    bool add_message_type(DhcpMessageType t)
    {
        ubyte[1] v = [t];
        return add_raw_option(DhcpOption.message_type, v[]);
    }

    bool add_addr_option(DhcpOption opt, IPAddr addr)
        => add_raw_option(opt, addr.b[]);

    bool add_uint_option(DhcpOption opt, uint value)
    {
        ubyte[4] v = [cast(ubyte)(value >> 24), cast(ubyte)(value >> 16), cast(ubyte)(value >> 8), cast(ubyte)value];
        return add_raw_option(opt, v[]);
    }

    bool add_client_identifier(MACAddress mac)
    {
        ubyte[7] v;
        v[0] = HType_Ethernet;
        v[1 .. 7] = mac.b[];
        return add_raw_option(DhcpOption.client_identifier, v[]);
    }

    bool add_parameter_request_list()
    {
        static immutable ubyte[4] params = [
            DhcpOption.subnet_mask,
            DhcpOption.router,
            DhcpOption.dns,
            DhcpOption.lease_time,
        ];
        return add_raw_option(DhcpOption.parameter_list, params[]);
    }

    bool add_string_option(DhcpOption opt, const(char)[] s)
    {
        size_t n = s.length > 255 ? 255 : s.length;
        return add_raw_option(opt, cast(const(ubyte)[])s[0 .. n]);
    }

    bool finish()
    {
        if (failed)
            return false;
        buf[opt_offset++] = DhcpOption.end;

        // pad BOOTP payload to legacy minimum (300 bytes) so picky clients/servers don't ignore us
        size_t dhcp_payload = opt_offset - (IPv4Header.sizeof + UdpHeader.sizeof);
        enum size_t min_dhcp_payload = 300;
        if (dhcp_payload < min_dhcp_payload)
        {
            size_t pad = min_dhcp_payload - dhcp_payload;
            buf[opt_offset .. opt_offset + pad] = 0;
            opt_offset += pad;
        }
        total_len = opt_offset;
        return true;
    }

    // Frame the IP+UDP+DHCP payload; src_port/dst_port choose the BOOTP direction (server -> client uses 67->68).
    ubyte[] frame(IPAddr src, IPAddr dst, ushort src_port, ushort dst_port)
    {
        if (failed || total_len == 0)
            return null;

        ubyte[] f = buf[0 .. total_len];
        ushort udp_len = cast(ushort)(total_len - IPv4Header.sizeof);

        auto ip = cast(IPv4Header*)f.ptr;
        ip.ver_ihl = 0x45;
        ip.tos = 0;
        ip.total_length = nativeToBigEndian(cast(ushort)total_len);
        ip.ident[] = 0;
        ip.flags_frag[] = 0;
        ip.ttl = 64;
        ip.protocol = IPProtocol.udp;
        ip.checksum[] = 0;
        ip.src = src.b;
        ip.dst = dst.b;
        ip.checksum = nativeToBigEndian(internet_checksum(f[0 .. IPv4Header.sizeof]));

        ubyte[] u = f[IPv4Header.sizeof .. IPv4Header.sizeof + UdpHeader.sizeof];
        u[0 .. 2] = nativeToBigEndian(src_port);
        u[2 .. 4] = nativeToBigEndian(dst_port);
        u[4 .. 6] = nativeToBigEndian(udp_len);
        u[6 .. 8] = 0;
        ushort cc = internet_checksum(f[IPv4Header.sizeof .. total_len],
            pseudo_header_checksum_v4(src, dst, IPProtocol.udp, udp_len));
        u[6 .. 8] = nativeToBigEndian(cc == 0 ? ushort(0xFFFF) : cc);
        return f;
    }

    pragma(inline, false)
    bool transmit(EthernetStation iface, IPAddr src, IPAddr dst, MACAddress eth_dst, ushort src_port, ushort dst_port)
    {
        ubyte[] f = frame(src, dst, src_port, dst_port);
        return f.length > 0 && iface.send(eth_dst, f, EtherType.ip4) >= 0;
    }
}


struct DhcpParse
{
nothrow @nogc:
    const(ubyte)[] options;

    bool find(ubyte code, out const(ubyte)[] value)
    {
        size_t i = 0;
        while (i < options.length)
        {
            ubyte c = options[i++];
            if (c == DhcpOption.end)
                return false;
            if (c == DhcpOption.pad)
                continue;
            if (i >= options.length)
                return false;
            ubyte len = options[i++];
            if (i + len > options.length)
                return false;
            if (c == code)
            {
                value = options[i .. i + len];
                return true;
            }
            i += len;
        }
        return false;
    }

    bool message_type(out DhcpMessageType t)
    {
        const(ubyte)[] v;
        if (!find(DhcpOption.message_type, v) || v.length != 1)
            return false;
        t = cast(DhcpMessageType)v[0];
        return true;
    }

    bool addr_option(DhcpOption opt, out IPAddr addr)
    {
        const(ubyte)[] v;
        if (!find(opt, v) || v.length < 4)
            return false;
        addr.b = v[0 .. 4];
        return true;
    }

    bool server_id(out IPAddr a) { return addr_option(DhcpOption.server_id, a); }
    bool subnet_mask(out IPAddr a) { return addr_option(DhcpOption.subnet_mask, a); }
    bool router(out IPAddr a) { return addr_option(DhcpOption.router, a); }
    bool requested_address(out IPAddr a) { return addr_option(DhcpOption.requested_address, a); }

    ubyte dns_servers(ref IPAddr[2] servers)
    {
        const(ubyte)[] v;
        ubyte n;
        if (find(DhcpOption.dns, v))
            for (; n < servers.length && v.length >= 4; v = v[4 .. $])
                servers[n++].b = v[0 .. 4];
        return n;
    }

    bool uint_option(DhcpOption opt, out uint value)
    {
        const(ubyte)[] v;
        if (!find(opt, v) || v.length != 4)
            return false;
        value = (uint(v[0]) << 24) | (uint(v[1]) << 16) | (uint(v[2]) << 8) | v[3];
        return true;
    }

    bool lease_time(out Duration d)
    {
        uint s;
        if (!uint_option(DhcpOption.lease_time, s))
            return false;
        d = s.seconds;
        return true;
    }

    bool renewal_time(out Duration d)
    {
        uint s;
        if (!uint_option(DhcpOption.renewal_time, s))
            return false;
        d = s.seconds;
        return true;
    }

    bool rebinding_time(out Duration d)
    {
        uint s;
        if (!uint_option(DhcpOption.rebinding_time, s))
            return false;
        d = s.seconds;
        return true;
    }

    const(char)[] hostname()
    {
        const(ubyte)[] v;
        if (!find(DhcpOption.hostname, v))
            return null;
        return cast(const(char)[])v;
    }

    const(ubyte)[] client_identifier()
    {
        const(ubyte)[] v;
        find(DhcpOption.client_identifier, v);
        return v;
    }
}

ubyte subnet_prefix_len(IPAddr mask) pure
{
    uint m = (uint(mask.b[0]) << 24) | (uint(mask.b[1]) << 16) | (uint(mask.b[2]) << 8) | mask.b[3];
    ubyte n = 0;
    while ((m & 0x80000000) && n < 32)
    {
        ++n;
        m <<= 1;
    }
    return n;
}

IPAddr prefix_to_mask(ubyte prefix_len) pure
{
    IPAddr r;
    if (prefix_len == 0)
        return r;
    if (prefix_len > 32)
        prefix_len = 32;
    uint m = 0xFFFFFFFFU << (32 - prefix_len);
    r.b[0] = cast(ubyte)(m >> 24);
    r.b[1] = cast(ubyte)(m >> 16);
    r.b[2] = cast(ubyte)(m >> 8);
    r.b[3] = cast(ubyte)m;
    return r;
}


unittest
{
    enum size_t header = IPv4Header.sizeof + UdpHeader.sizeof + DhcpHeader.sizeof;
    ubyte[255] big;
    ubyte[62] fit;
    ubyte[63] over;

    // options fill the buffer to the byte held back for END, and the frame still finishes
    DhcpBuild b;
    b.start(BootpRequest, MACAddress.init, 1, 0, false);
    assert(b.opt_offset == header);
    assert(b.add_raw_option(200, big[]) && b.add_raw_option(201, fit[]));
    assert(b.opt_offset == DhcpBuildBufSize - 1 && !b.failed);
    assert(b.finish() && b.total_len == DhcpBuildBufSize);

    // one byte more fails the option, sticks, and refuses finish() and transmit()
    b.start(BootpRequest, MACAddress.init, 1, 0, false);
    assert(b.add_raw_option(200, big[]) && !b.add_raw_option(201, over[]));
    assert(b.failed && !b.add_message_type(DhcpMessageType.discover));
    assert(!b.finish() && !b.transmit(null, IPAddr.any, IPAddr.broadcast, MACAddress.broadcast, DhcpClientPort, DhcpServerPort));

    // an option value longer than the length octet allows is refused outright
    ubyte[256] long_;
    b.start(BootpRequest, MACAddress.init, 1, 0, false);
    assert(!b.add_raw_option(200, long_[]) && b.failed);

    // a framed DISCOVER round-trips through the receive decoder
    b.start(BootpRequest, MACAddress(2, 0, 0, 0, 0, 1), 0x1234, 0, true);
    assert(b.add_message_type(DhcpMessageType.discover) && b.finish());
    ubyte[] f = b.frame(IPAddr.any, IPAddr.broadcast, DhcpClientPort, DhcpServerPort);
    assert(f.length == IPv4Header.sizeof + UdpHeader.sizeof + 300);

    const(IPv4Header)* ip;
    ushort src_port, dst_port;
    const(ubyte)[] dhcp;
    bool parse(bool verified = false)
        => parse_udp4(f, ip, src_port, dst_port, dhcp, verified);

    assert(parse() && src_port == DhcpClientPort && dst_port == DhcpServerPort && dhcp.length == 300 && IPAddr.broadcast == ip.dst);
    assert(dhcp[0] == BootpRequest && dhcp[DhcpHeader.sizeof] == DhcpOption.message_type);
    assert(parse_udp4(b.buf[0 .. f.length + 4], ip, src_port, dst_port, dhcp) && dhcp.length == 300);

    // a total_length shorter than the UDP length, even with the frame still holding the bytes
    f[2 .. 4] = nativeToBigEndian(cast(ushort)(f.length - 1));
    assert(!parse() && !parse(true));
    f[2 .. 4] = nativeToBigEndian(cast(ushort)f.length);

    // version 6, IHL 4, MF, a fragment offset: rejected even when the link vouches for the checksums
    static immutable ubyte[2][4] header_faults = [ [ 0, 0x65 ], [ 0, 0x44 ], [ 6, 0x20 ], [ 7, 0x01 ] ];
    foreach (fault; header_faults)
    {
        ubyte saved = f[fault[0]];
        f[fault[0]] = fault[1];
        assert(!parse() && !parse(true));
        f[fault[0]] = saved;
    }

    // DF is not a fragment; a flipped header checksum byte is rejected until the link vouches for it
    f[6] = 0x40;
    assert(!parse() && parse(true));
    f[6] = 0;
    f[10] ^= 0xFF;
    assert(!parse() && parse(true));
    f[10] ^= 0xFF;
    assert(parse());

    // a corrupted UDP checksum is rejected until the link vouches for it; a zero checksum is accepted
    f[IPv4Header.sizeof + 7] ^= 0xFF;
    assert(!parse() && parse(true));
    f[IPv4Header.sizeof + 6 .. IPv4Header.sizeof + 8] = 0;
    assert(parse() && dhcp.length == 300);
}

unittest
{
    static immutable ubyte[] options = [ 1, 4, 255, 255, 255, 0, 6, 12, 192, 0, 2, 1, 192, 0, 2, 2, 192, 0, 2, 3, 255 ];
    IPAddr[2] servers;
    assert(DhcpParse(options).dns_servers(servers) == 2 && servers == [ IPAddr(192, 0, 2, 1), IPAddr(192, 0, 2, 2) ]);
    assert(DhcpParse(options[0 .. 6]).dns_servers(servers) == 0);
    static immutable ubyte[] odd = [ 6, 5, 192, 0, 2, 9, 1, 255 ];
    assert(DhcpParse(odd).dns_servers(servers) == 1 && servers[0] == IPAddr(192, 0, 2, 9));
}
