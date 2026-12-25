module protocol.ip.udp;

version (ip_stack):
version (UseInternalIPStack):

import urt.array;
import urt.endian;
import urt.hash;
import urt.inet;
import urt.mem;
import urt.time;

import manager.base : ObjectRef;
import manager.features : has;

import router.iface;
import router.iface.endpoint : UdpHeader;
import router.iface.packet;

import protocol.ip : IPv4Header, IPProtocol, pcp_dscp, parse_udp4, pseudo_header_checksum_v4;
import protocol.ip.address;
import protocol.ip.icmp;
import protocol.ip.igmp : igmp_join, igmp_leave;
import protocol.ip.stack;

static if (has!"inet6")
{
    import protocol.ip : IPv6Header, pseudo_header_checksum_v6;
    import protocol.ip.icmp6;
    import protocol.ip.mld : mld_forget_interface, mld_join, mld_leave;
}

nothrow @nogc:


// One datagram waiting in a UdpPcb's receive queue.
// `data` is owned; freed on dequeue or PCB destruction.
struct UdpDatagram
{
    InetAddress src;
    ubyte[] data;
}

static if (has!"inet6")
struct UdpGroup6
{
    IPv6Addr group;
    ObjectRef!BaseInterface iface;
}


struct UdpPcb
{
    AddressFamily family;
    bool    connected;
    ushort  local_port;     // 0 = unbound
    ushort  remote_port;    // 0 = unconnected
    IPAddr  local_addr;     // 0.0.0.0 = bound to any
    IPAddr  remote_addr;    // 0.0.0.0 = unconnected
    IPAddr  multicast_group;
    IPAddr  outbound_interface;

    Array!UdpDatagram recv_queue;
    Array!IPAddr multicast_interfaces;
    enum size_t max_queued = 16;

    static if (has!"inet6")
    {
        IPv6Addr local_addr6;
        IPv6Addr remote_addr6;
        uint local_scope6;      // zone of a link-scoped local_addr6, else 0
        uint remote_scope6;
        ObjectRef!BaseInterface outbound_iface6;
        bool outbound_pinned6;
        Array!UdpGroup6 groups6;
    }

    version (UseInternalIPStack)
    {
        import protocol.ip : IPUDPState;
        IPUDPState* owner;
    }

    int handle;
}


// Module-global PCB list. Walked on ingress for demux.
__gshared Array!(UdpPcb*) _pcbs;
__gshared ushort _next_udp_port = 49_152;


void udp_register(UdpPcb* pcb)
{
    _pcbs ~= pcb;
}

void udp_unregister(UdpPcb* pcb)
{
    foreach (i, p; _pcbs[])
    {
        if (p is pcb)
        {
            _pcbs.remove(i);
            return;
        }
    }
}

void udp_close(ref IPStack stack, UdpPcb* pcb)
{
    udp_leave_all(stack, pcb);
    udp_unregister(pcb);
    foreach (ref dgm; pcb.recv_queue[])
        udp_free_datagram_data(dgm);
    free(pcb);
}

// A zero port takes an ephemeral one. A zone must name an interface, and is kept only for a link-scoped address.
bool udp_bind(UdpPcb* pcb, ref const InetAddress local)
{
    if (local.family != pcb.family)
        return false;
    static if (has!"inet6")
    {
        if (pcb.family == AddressFamily.ipv6)
        {
            uint zone;
            if (!zone_of(local._a.ipv6, zone))
                return false;
            pcb.local_addr6 = local._a.ipv6.addr;
            pcb.local_scope6 = zone;
        }
        else
            pcb.local_addr = local._a.ipv4.addr;
    }
    else
        pcb.local_addr = local._a.ipv4.addr;

    ushort port = local.port;
    if (port == 0)
        port = udp_allocate_port(pcb);
    if (port == 0 || !udp_port_available(pcb, port))
        return false;
    pcb.local_port = port;
    return true;
}

bool udp_connect(UdpPcb* pcb, ref const InetAddress remote)
{
    if (remote.family != pcb.family)
        return false;
    static if (has!"inet6")
    {
        if (pcb.family == AddressFamily.ipv6)
        {
            uint zone;
            if (!zone_of(remote._a.ipv6, zone))
                return false;
            pcb.remote_addr6 = remote._a.ipv6.addr;
            pcb.remote_scope6 = zone;
        }
        else
            pcb.remote_addr = remote._a.ipv4.addr;
    }
    else
        pcb.remote_addr = remote._a.ipv4.addr;
    pcb.remote_port = remote.port;
    pcb.connected = true;
    return true;
}

InetAddress udp_local(const UdpPcb* pcb)
{
    static if (has!"inet6")
    {
        if (pcb.family == AddressFamily.ipv6)
            return InetAddress(pcb.local_addr6, pcb.local_port, 0, pcb.local_scope6);
    }
    return InetAddress(pcb.local_addr, pcb.local_port);
}

InetAddress udp_remote(const UdpPcb* pcb)
{
    static if (has!"inet6")
    {
        if (pcb.family == AddressFamily.ipv6)
            return InetAddress(pcb.remote_addr6, pcb.remote_port, 0, pcb.remote_scope6);
    }
    return InetAddress(pcb.remote_addr, pcb.remote_port);
}

// Checks `port` against the local address already recorded in `self`.
bool udp_port_available(const UdpPcb* self, ushort port)
{
    foreach (pcb; _pcbs[])
    {
        if (pcb is self || pcb.family != self.family || pcb.local_port != port)
            continue;
        static if (has!"inet6")
        {
            if (self.family == AddressFamily.ipv6)
            {
                if (udp_bindings_overlap(pcb.local_addr6, pcb.local_scope6, self.local_addr6, self.local_scope6))
                    return false;
                continue;
            }
        }
        if (udp_bindings_overlap(pcb.local_addr, self.local_addr))
            return false;
    }
    return true;
}

ushort udp_allocate_port(const UdpPcb* pcb)
{
    foreach (_; 0 .. 16_384)
    {
        ushort p = _next_udp_port;
        _next_udp_port = _next_udp_port == 65_535 ? 49_152 : cast(ushort)(_next_udp_port + 1);
        if (udp_port_available(pcb, p))
            return p;
    }
    return 0;
}

bool udp_bindings_overlap(IPAddr a, IPAddr b) pure
    => a == IPAddr.any || b == IPAddr.any || a == b;

bool udp_join(ref IPStack stack, UdpPcb* pcb, IPAddr group, IPAddr local)
{
    if (!group.is_multicast)
        return false;
    if (local == IPAddr.any)
        local = pcb.local_addr != IPAddr.any ? pcb.local_addr : stack.select_source_v4(group);
    if (!local || !interface_for_address(local))
        return false;
    if (pcb.multicast_group && pcb.multicast_group != group)
        return false;
    foreach (joined; pcb.multicast_interfaces[])
    {
        if (joined == local)
        {
            pcb.outbound_interface = local;
            return true;
        }
    }
    if (!igmp_join(stack, group, local))
        return false;
    pcb.multicast_group = group;
    pcb.multicast_interfaces ~= local;
    pcb.outbound_interface = local;
    return true;
}

void udp_leave(ref IPStack stack, UdpPcb* pcb, IPAddr group, IPAddr local)
{
    if (pcb.multicast_group != group)
        return;
    foreach (i, joined; pcb.multicast_interfaces[])
    {
        if (joined != local)
            continue;
        igmp_leave(stack, group, local);
        pcb.multicast_interfaces.remove(i);
        break;
    }
    if (!pcb.multicast_interfaces.length)
        pcb.multicast_group = IPAddr.any;
    if (pcb.outbound_interface == local)
        pcb.outbound_interface = pcb.multicast_interfaces.length ? pcb.multicast_interfaces[0] : IPAddr.any;
}

void udp_leave_all(ref IPStack stack, UdpPcb* pcb)
{
    foreach (local; pcb.multicast_interfaces[])
        igmp_leave(stack, pcb.multicast_group, local);
    static if (has!"inet6")
    {
        foreach (ref membership; pcb.groups6[])
            if (BaseInterface iface = membership.iface.get)
                mld_leave(stack, membership.group, iface);
    }
}

bool udp_send(ref IPStack stack, UdpPcb* pcb, ref const InetAddress dst, const(ubyte)[] payload, PCP pcp = PCP.be)
{
    if (dst.family != pcb.family)
        return false;
    static if (has!"inet6")
    {
        if (pcb.family == AddressFamily.ipv6)
        {
            BaseInterface iface;
            if (!udp_send_link(pcb, dst._a.ipv6.scope_id, iface))
                return false;
            return udp_output6(stack, pcb.local_addr6, pcb.local_port, dst._a.ipv6.addr, dst.port, iface, payload, pcp);
        }
    }
    IPAddr remote = dst._a.ipv4.addr;
    IPAddr local = remote.is_multicast && pcb.outbound_interface ? pcb.outbound_interface : pcb.local_addr;
    return udp_output(stack, local, pcb.local_port, remote, dst.port, payload, pcp);
}

bool udp_send_on(ref IPStack stack, UdpPcb* pcb, ref const InetAddress dst, BaseInterface link, const(ubyte)[] payload, PCP pcp = PCP.be)
{
    if (!link || dst.family != pcb.family)
        return false;
    static if (has!"inet6")
    {
        if (pcb.family == AddressFamily.ipv6)
        {
            if (dst._a.ipv6.scope_id && dst._a.ipv6.scope_id != link.scope_id)
                return false;
            BaseInterface iface;
            if (!udp_send_link(pcb, link.scope_id, iface))
                return false;
            return udp_output6(stack, pcb.local_addr6, pcb.local_port, dst._a.ipv6.addr, dst.port, iface, payload, pcp, true);
        }
    }
    IPAddr remote = dst._a.ipv4.addr;
    IPAddr local = pcb.local_addr != IPAddr.any ? pcb.local_addr : source_on_interface(link, remote);
    if (!interface_has_address(link, local))
        return false;
    return udp_output(stack, local, pcb.local_port, remote, dst.port, payload, pcp, link);
}

static if (has!"inet6")
{
    bool udp_bindings_overlap(IPv6Addr a, uint zone_a, IPv6Addr b, uint zone_b) pure
        => a == IPv6Addr.any || b == IPv6Addr.any || (a == b && (!zone_a || !zone_b || zone_a == zone_b));

    bool udp_join6(ref IPStack stack, UdpPcb* pcb, IPv6Addr group, BaseInterface iface)
    {
        if (!group.is_multicast || !iface)
            return false;
        if (udp_joined(pcb, group, iface))
            return true;
        if (!mld_join(stack, group, iface))
            return false;
        pcb.groups6 ~= UdpGroup6(group, ObjectRef!BaseInterface(iface));
        if (!pcb.outbound_iface6 && !pcb.outbound_pinned6 && !pcb.local_scope6)
            pcb.outbound_iface6 = iface;
        return true;
    }

    void udp_leave6(ref IPStack stack, UdpPcb* pcb, IPv6Addr group, BaseInterface iface)
    {
        foreach (i, ref membership; pcb.groups6[])
        {
            if (membership.group != group || membership.iface.get !is iface)
                continue;
            mld_leave(stack, group, iface);
            pcb.groups6.remove(i);
            break;
        }
        if (pcb.outbound_pinned6 || pcb.outbound_iface6.get !is iface || udp_joined_on(pcb, iface))
            return;
        pcb.outbound_iface6 = pcb.groups6.length ? pcb.groups6[0].iface.get : null;
    }

    void udp_forget_interface(BaseInterface iface)
    {
        foreach (pcb; _pcbs[])
        {
            for (size_t i = 0; i < pcb.groups6.length; )
            {
                if (pcb.groups6[i].iface.get is iface)
                    pcb.groups6.remove(i);
                else
                    ++i;
            }
            if (pcb.outbound_iface6.get is iface)
                pcb.outbound_iface6 = pcb.groups6.length && !pcb.outbound_pinned6 ? pcb.groups6[0].iface.get : null;
        }
        mld_forget_interface(iface);
    }

    bool udp_pin6(UdpPcb* pcb, BaseInterface iface)
    {
        if (!iface || (pcb.local_scope6 && iface.scope_id != pcb.local_scope6))
            return false;
        pcb.outbound_iface6 = iface;
        pcb.outbound_pinned6 = true;
        return true;
    }

    bool udp_send_link(const UdpPcb* pcb, uint zone, out BaseInterface iface)
    {
        BaseInterface named = interface_for_scope(zone);
        if (zone && !named)
            return false;
        if (pcb.local_scope6)
        {
            iface = interface_for_scope(pcb.local_scope6);
            return iface && (!named || named is iface);
        }
        iface = cast(BaseInterface)pcb.outbound_iface6.get;
        if (!named)
            return true;
        if (named !is iface && (pcb.outbound_pinned6 || (iface && !udp_joined_on(pcb, named))))
            return false;
        iface = named;
        return true;
    }

    bool udp_joined_on(const UdpPcb* pcb, BaseInterface iface)
    {
        foreach (ref membership; pcb.groups6[])
            if (membership.iface.get is iface)
                return true;
        return false;
    }

    bool udp_joined(const UdpPcb* pcb, IPv6Addr group, BaseInterface iface)
    {
        foreach (ref membership; pcb.groups6[])
            if (membership.group == group && membership.iface.get is iface)
                return true;
        return false;
    }
}


// Demux a locally-delivered v4 UDP datagram to a matching PCB.
// pkt.data is the entire IP datagram.
void udp_input(ref IPStack stack, const(Packet)* pkt, BaseInterface iface, bool group_destination)
{
    const(IPv4Header)* ip;
    ushort src_port, dst_port;
    const(ubyte)[] body;
    if (!parse_udp4(cast(const(ubyte)[])pkt.data, ip, src_port, dst_port, body, pkt.checksum_verified, true))
        return;

    IPAddr dst = IPAddr(ip.dst);
    bool multicast = dst.is_multicast;
    bool broadcast = is_broadcast_for_interface(iface, dst);
    bool delivered;

    foreach (pcb; _pcbs[])
    {
        if (pcb.family != AddressFamily.ipv4 || pcb.local_port != dst_port)
            continue;
        if (multicast)
        {
            if (pcb.multicast_group != dst)
                continue;
            bool joined;
            foreach (local; pcb.multicast_interfaces[])
            {
                if (interface_has_address(iface, local))
                {
                    joined = true;
                    break;
                }
            }
            if (!joined)
                continue;
        }
        else if (broadcast)
        {
            if (pcb.local_addr != IPAddr.any || pcb.connected)
                continue;
        }
        else if (pcb.local_addr != IPAddr.any && pcb.local_addr != dst)
            continue;
        if (pcb.connected)
        {
            if (pcb.remote_addr != IPAddr(ip.src) || pcb.remote_port != src_port)
                continue;
        }

        InetAddress src = InetAddress(IPAddr(ip.src), src_port);
        InetAddress dst_address = InetAddress(dst, dst_port);
        deliver_to_pcb(pcb, src, dst_address, iface, body, pkt.creation_time);
        delivered = true;
        if (!multicast && !broadcast)
            return;
    }

    if (!delivered && !group_destination)
        icmp_send_error(stack, IcmpType.dest_unreachable, IcmpDestUnreachableCode.port, pkt);
}

static if (has!"inet6")
{
    // Demux a locally-delivered v6 UDP datagram; l4_offset is past any extension headers.
    void udp_input6(ref IPStack stack, const(Packet)* pkt, size_t l4_offset, BaseInterface iface)
    {
        const(ubyte)[] datagram = cast(const(ubyte)[])pkt.data;
        ushort src_port, dst_port;
        const(ubyte)[] body_;
        if (!parse_udp6(datagram, l4_offset, src_port, dst_port, body_, pkt.checksum_pending, pkt.checksum_verified))
            return;

        const ip = cast(const IPv6Header*)datagram.ptr;
        IPv6Addr src_addr = ip.src_addr;
        IPv6Addr dst_addr = ip.dst_addr;
        bool multicast = dst_addr.is_multicast;
        bool delivered;
        uint zone = iface ? iface.scope_id : 0;
        InetAddress src = InetAddress(src_addr, src_port, 0, src_addr.is_link_scoped ? zone : 0);
        InetAddress dst = InetAddress(dst_addr, dst_port, 0, dst_addr.is_link_scoped ? zone : 0);

        foreach (pcb; _pcbs[])
        {
            if (pcb.family != AddressFamily.ipv6 || pcb.local_port != dst_port)
                continue;
            if (multicast)
            {
                if (!udp_joined(pcb, dst_addr, iface))
                    continue;
            }
            else if (pcb.local_addr6 != IPv6Addr.any && (pcb.local_addr6 != dst_addr || !zone_admits(pcb.local_scope6, zone)))
                continue;
            if (pcb.connected && (pcb.remote_addr6 != src_addr || pcb.remote_port != src_port || !zone_admits(pcb.remote_scope6, zone)))
                continue;

            deliver_to_pcb(pcb, src, dst, iface, body_, pkt.creation_time);
            delivered = true;
            if (!multicast)
                return;
        }

        if (!delivered && !multicast)
            icmp6_send_error(stack, Icmp6Type.dest_unreachable, Icmp6DestUnreachableCode.port, pkt, iface);
    }
}


// Build and emit a UDP datagram with IP header.
// Caller supplies destination, source (typically 0.0.0.0 -> stack picks egress IP),
// and the payload bytes. Returns true on success; false if no route, no source, etc.
bool udp_output(ref IPStack stack, IPAddr src_addr, ushort src_port, IPAddr dst_addr, ushort dst_port, const(ubyte)[] payload, PCP pcp = PCP.be, BaseInterface link = null)
{
    enum size_t max_size = 1500;
    size_t total = IPv4Header.sizeof + UdpHeader.sizeof + payload.length;
    if (total > max_size)
        return false;
    if (src_addr == IPAddr.any)
    {
        IPAddr selected = stack.select_source_v4(dst_addr);
        if (selected != IPAddr.any)
            src_addr = selected;
    }
    BaseInterface iface = link ? link : src_addr != IPAddr.any ? interface_for_address(src_addr) : null;
    if (dst_addr.is_multicast && src_addr != IPAddr.any && !iface)
        return false;

    Packet* pkt = alloc_datagram(total);
    if (!pkt)
        return false;
    ubyte[] buf = cast(ubyte[])pkt.payload;

    auto ip = cast(IPv4Header*)buf.ptr;
    ip.ver_ihl  = 0x45;
    ip.tos      = cast(ubyte)(pcp_dscp[pcp] << 2);
    storeBigEndian(cast(ushort*)&ip.total_length, cast(ushort)total);
    ushort ip_id = next_ip_id();
    storeBigEndian(cast(ushort*)&ip.ident, ip_id);
    storeBigEndian(cast(ushort*)&ip.flags_frag, ushort(0));
    ip.ttl      = 64;
    ip.protocol = IPProtocol.udp;
    storeBigEndian(cast(ushort*)&ip.checksum, ushort(0));
    ip.src      = src_addr.b;
    ip.dst      = dst_addr.b;
    ushort ihc = internet_checksum(buf[0 .. IPv4Header.sizeof]);
    storeBigEndian(cast(ushort*)&ip.checksum, ihc);

    auto u = cast(UdpHeader*)(buf.ptr + IPv4Header.sizeof);
    storeBigEndian(&u.src_port, src_port);
    storeBigEndian(&u.dst_port, dst_port);
    ushort udp_len = cast(ushort)(UdpHeader.sizeof + payload.length);
    storeBigEndian(&u.length, udp_len);
    storeBigEndian(&u.checksum, ushort(0));

    if (payload.length > 0)
        buf[IPv4Header.sizeof + UdpHeader.sizeof .. total] = payload[];

    pkt.pcp = pcp;
    pkt.checksum_pending = true;
    if (link || iface && (dst_addr.is_multicast || is_broadcast_for_interface(iface, dst_addr)))
        stack.output_v4_routed(pkt, iface, dst_addr);
    else
        stack.output_v4(pkt);
    return true;
}

static if (has!"inet6")
{
    bool udp_output6(ref IPStack stack, IPv6Addr src_addr, ushort src_port, IPv6Addr dst_addr, ushort dst_port, BaseInterface iface, const(ubyte)[] payload, PCP pcp = PCP.be, bool on_link = false)
    {
        enum size_t max_size = 1500;
        if (IPv6Header.sizeof + UdpHeader.sizeof + payload.length > max_size || dst_addr == IPv6Addr.any)
            return false;

        if (!iface && src_addr != IPv6Addr.any)
            iface = interface_for_address6(src_addr);
        bool scoped = dst_addr.is_link_local || dst_addr.is_multicast;
        bool direct = scoped || (on_link && !stack.owns_address_v6(dst_addr));
        if (direct && !iface)
            return false;
        if (src_addr == IPv6Addr.any)
            src_addr = direct && !scoped ? stack.select_source_v6_on_iface(dst_addr, iface) : stack.select_source_v6(dst_addr, iface);
        if (src_addr == IPv6Addr.any)
            return false;

        Packet* pkt = alloc_datagram(IPv6Header.sizeof + UdpHeader.sizeof + payload.length);
        if (!pkt)
            return false;
        write_udp6(cast(ubyte[])pkt.payload, src_addr, src_port, dst_addr, dst_port, payload, 64, false, cast(ubyte)(pcp_dscp[pcp] << 2));

        pkt.pcp = pcp;
        pkt.checksum_pending = true;
        if (direct)
            stack.output_v6_routed(pkt, iface, dst_addr);
        else
            stack.output_v6(pkt);
        return true;
    }

    size_t write_udp6(ubyte[] buffer, IPv6Addr src_addr, ushort src_port, IPv6Addr dst_addr, ushort dst_port, const(ubyte)[] payload, ubyte hop_limit = 64, bool checksum = true, ubyte traffic_class = 0)
    {
        size_t udp_len = UdpHeader.sizeof + payload.length;
        size_t total = IPv6Header.sizeof + udp_len;
        if (udp_len > ushort.max || buffer.length < total)
            return 0;

        auto ip = cast(IPv6Header*)buffer.ptr;
        ip.ver_tc_flow[] = 0;
        ip.ver_tc_flow[0] = cast(ubyte)(0x60 | traffic_class >> 4);
        ip.ver_tc_flow[1] = cast(ubyte)(traffic_class << 4);
        storeBigEndian(cast(ushort*)ip.payload_length.ptr, cast(ushort)udp_len);
        ip.next_header = IPProtocol.udp;
        ip.hop_limit = hop_limit;
        ip.src_addr = src_addr;
        ip.dst_addr = dst_addr;

        auto u = cast(UdpHeader*)(buffer.ptr + IPv6Header.sizeof);
        storeBigEndian(&u.src_port, src_port);
        storeBigEndian(&u.dst_port, dst_port);
        storeBigEndian(&u.length, cast(ushort)udp_len);
        storeBigEndian(&u.checksum, ushort(0));
        if (payload.length > 0)
            buffer[IPv6Header.sizeof + UdpHeader.sizeof .. total] = payload[];
        if (!checksum)
            return total;

        ushort pseudo = pseudo_header_checksum_v6(ip.src, ip.dst, cast(uint)udp_len, IPProtocol.udp);
        ushort cc = internet_checksum(buffer[IPv6Header.sizeof .. total], pseudo);
        if (cc == 0)
            cc = 0xFFFF;
        storeBigEndian(&u.checksum, cc);
        return total;
    }

    // RFC 8200: the checksum is mandatory over v6, so a zero checksum is a discard.
    bool parse_udp6(const(ubyte)[] datagram, size_t l4_offset, out ushort src_port, out ushort dst_port, out const(ubyte)[] payload, bool pending = false, bool verified = false)
    {
        if (datagram.length < IPv6Header.sizeof || l4_offset < IPv6Header.sizeof || l4_offset + UdpHeader.sizeof > datagram.length)
            return false;

        const ip = cast(const IPv6Header*)datagram.ptr;
        size_t end = IPv6Header.sizeof + loadBigEndian(cast(const(ushort)*)ip.payload_length.ptr);
        if (end > datagram.length || end < l4_offset + UdpHeader.sizeof)
            return false;

        const(ubyte)[] segment = datagram[l4_offset .. end];
        const u = cast(const UdpHeader*)segment.ptr;
        ushort udp_len = loadBigEndian(&u.length);
        if (udp_len < UdpHeader.sizeof || udp_len > segment.length)
            return false;

        if (!pending)
        {
            if (loadBigEndian(&u.checksum) == 0)
                return false;
            if (!verified && internet_checksum(segment[0 .. udp_len], pseudo_header_checksum_v6(ip.src, ip.dst, udp_len, IPProtocol.udp)) != 0)
                return false;
        }

        src_port = loadBigEndian(&u.src_port);
        dst_port = loadBigEndian(&u.dst_port);
        payload = segment[UdpHeader.sizeof .. udp_len];
        return true;
    }
}


bool udp_recv(UdpPcb* pcb, out UdpDatagram d)
{
    if (pcb.recv_queue.length == 0)
        return false;
    d = pcb.recv_queue[0];
    pcb.recv_queue.remove(0);
    return true;
}

void udp_free_datagram_data(ref UdpDatagram d)
{
    if (d.data.length > 0)
    {
        free(cast(void[])d.data);
        d.data = null;
    }
}


private:

void deliver_to_pcb(UdpPcb* pcb, ref InetAddress src, ref InetAddress dst, BaseInterface iface, const(ubyte)[] body_, MonoTime rx_time)
{
    version (UseInternalIPStack)
    {
        if (pcb.owner)
        {
            pcb.owner.deliver(src, dst, iface, body_, rx_time);
            return;
        }
    }

    if (pcb.recv_queue.length >= UdpPcb.max_queued)
        return;

    UdpDatagram dgm;
    dgm.src = src;
    if (body_.length > 0)
    {
        dgm.data = cast(ubyte[])alloc(body_.length);
        dgm.data[] = body_[];
    }
    pcb.recv_queue ~= dgm;
}

static if (has!"inet6")
{
    bool zone_of(ref const InetAddress.IPv6 a, out uint zone)
    {
        if (!a.scope_id)
            return true;
        if (!interface_for_scope(a.scope_id))
            return false;
        if (a.addr.is_link_scoped)
            zone = a.scope_id;
        return true;
    }

    bool zone_admits(uint bound, uint zone) pure
        => bound == 0 || bound == zone;
}

unittest
{
    IPAddr a = IPAddr(192, 168, 0, 10);
    IPAddr b = IPAddr(192, 168, 0, 11);
    assert(udp_bindings_overlap(IPAddr.any, a));
    assert(udp_bindings_overlap(a, IPAddr.any));
    assert(udp_bindings_overlap(a, a));
    assert(!udp_bindings_overlap(a, b));

    static if (has!"inet6")
    {
        IPv6Addr src = IPv6AddrLit!"fe80::1";
        IPv6Addr dst = IPv6AddrLit!"ff02::fb";
        assert(udp_bindings_overlap(IPv6Addr.any, 0, src, 7));
        assert(udp_bindings_overlap(src, 0, src, 7) && udp_bindings_overlap(src, 7, src, 7));
        assert(!udp_bindings_overlap(src, 7, src, 8) && !udp_bindings_overlap(src, 0, dst, 0));

        static immutable ubyte[4] payload = [ 1, 2, 3, 4 ];
        align(size_t.sizeof) ubyte[64] buffer;
        size_t total = write_udp6(buffer[], src, 5353, dst, 5353, payload[]);
        assert(total == IPv6Header.sizeof + UdpHeader.sizeof + payload.length);
        assert(buffer[0] == 0x60 && buffer[6] == IPProtocol.udp && buffer[7] == 64);
        assert(loadBigEndian(cast(const(ushort)*)(buffer.ptr + 4)) == UdpHeader.sizeof + payload.length);
        // hand-computed over the RFC 8200 pseudo-header for this exact datagram
        assert(loadBigEndian(cast(const(ushort)*)(buffer.ptr + IPv6Header.sizeof + 6)) == 0xD37E);

        ushort src_port, dst_port;
        const(ubyte)[] body_;
        assert(parse_udp6(buffer[0 .. total], IPv6Header.sizeof, src_port, dst_port, body_));
        assert(src_port == 5353 && dst_port == 5353 && body_ == payload[]);

        assert(!parse_udp6(buffer[0 .. total - 1], IPv6Header.sizeof, src_port, dst_port, body_));
        buffer[IPv6Header.sizeof + UdpHeader.sizeof] ^= 0xFF;
        assert(!parse_udp6(buffer[0 .. total], IPv6Header.sizeof, src_port, dst_port, body_));
        buffer[IPv6Header.sizeof + UdpHeader.sizeof] ^= 0xFF;
        buffer[IPv6Header.sizeof + 6] = 0;
        buffer[IPv6Header.sizeof + 7] = 0;
        assert(!parse_udp6(buffer[0 .. total], IPv6Header.sizeof, src_port, dst_port, body_));
        assert(!parse_udp6(buffer[0 .. total], IPv6Header.sizeof, src_port, dst_port, body_, false, true));
        assert(parse_udp6(buffer[0 .. total], IPv6Header.sizeof, src_port, dst_port, body_, true));

        assert(write_udp6(buffer[0 .. 8], src, 1, dst, 2, payload[]) == 0);

        assert(write_udp6(buffer[], src, 5353, dst, 5353, payload[], 64, true, cast(ubyte)(pcp_dscp[PCP.vo] << 2)) == total);
        assert(buffer[0] == 0x6B && buffer[1] == 0x80, "voice carries EF in the traffic class");

        import manager.base : CID, ObjectFlags;
        import manager.collection : Collection, collection_type_info, register_object_lifecycle_handler, unregister_object_lifecycle_handler;
        import manager.expression : NamedArgument;
        import protocol.ip : IPModule;
        import protocol.ip.mld : mld_accepts;
        import protocol.ip.route : IPv6Route;
        import router.iface.ethernet : EthernetStation;

        static class Link : EthernetStation
        {
            enum type_name = "udp6-test-link";
        nothrow @nogc:

            uint frames;
            Array!ubyte frame;

            ~this() {}
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!Link, id, flags);
                _state = State.running;
            }
            override void medium_tx(Packet* packet)
            {
                ++frames;
                frame = cast(const(ubyte)[])packet.data;
                packet_free(packet);
            }
        }

        Link link_a = Collection!Link().create("udp6-test-a");
        Link link_b = Collection!Link().create("udp6-test-b");
        Link link_c = Collection!Link().create("udp6-test-c");
        scope(exit)
        {
            link_a.destroy();
            link_b.destroy();
            link_c.destroy();
        }
        uint zone_a = link_a.scope_id, zone_b = link_b.scope_id;

        IPStack stack;
        IPv6Addr local = IPv6AddrLit!"fe80::2";

        // the same link-local on two links binds twice; a wildcard on the port conflicts with both
        UdpPcb on_a, on_b, probe;
        on_a.family = on_b.family = probe.family = AddressFamily.ipv6;
        assert(udp_bind(&on_a, InetAddress(local, 5540, 0, zone_a)));
        udp_register(&on_a);
        assert(udp_bind(&on_b, InetAddress(local, 5540, 0, zone_b)));
        udp_register(&on_b);
        assert(on_a.local_scope6 == zone_a && udp_local(&on_a) == InetAddress(local, 5540, 0, zone_a));
        assert(!udp_bind(&probe, InetAddress(IPv6Addr.any, 5540)));
        assert(!udp_bind(&probe, InetAddress(local, 5540)));
        assert(!udp_bind(&probe, InetAddress(local, 5541, 0, foreign_scope | 1)));
        assert(!udp_bind(&probe, InetAddress(IPAddr.any, 5541)));
        assert(udp_bind(&probe, InetAddress(IPv6Addr.any, 0)) && probe.local_port >= 49_152);
        udp_register(&probe);

        // a global address keeps no zone, but the zone must still name an interface
        assert(udp_connect(&probe, InetAddress(IPv6AddrLit!"2001:db8::1", 53, 0, zone_a)) && probe.remote_scope6 == 0);
        assert(!udp_connect(&probe, InetAddress(IPv6AddrLit!"2001:db8::1", 53, 0, foreign_scope | 1)));
        assert(udp_connect(&probe, InetAddress(src, 4000, 0, zone_a)) && probe.remote_scope6 == zone_a);
        assert(udp_remote(&probe) == InetAddress(src, 4000, 0, zone_a));
        // a rejected reconnect leaves the existing peer untouched
        assert(!udp_connect(&probe, InetAddress(src, 4001, 0, foreign_scope | 1)));
        assert(udp_remote(&probe) == InetAddress(src, 4000, 0, zone_a));
        assert(!udp_bind(&probe, InetAddress(local, 5543, 0, foreign_scope | 1)) && probe.local_scope6 == 0);

        // ingress zone selects the receiver and stamps the addresses it hands up
        StackPacket pkt;
        total = write_udp6(buffer[], src, 4000, local, 5540, payload[]);
        pkt.init!RawFrame(buffer[0 .. total]);
        udp_input6(stack, &pkt.packet, IPv6Header.sizeof, link_a);
        assert(on_a.recv_queue.length == 1 && on_b.recv_queue.length == 0);
        assert(on_a.recv_queue[0].src == InetAddress(src, 4000, 0, zone_a) && on_a.recv_queue[0].data == payload[]);
        pkt.init!RawFrame(buffer[0 .. total]);
        udp_input6(stack, &pkt.packet, IPv6Header.sizeof, link_b);
        assert(on_a.recv_queue.length == 1 && on_b.recv_queue.length == 1);
        assert(on_b.recv_queue[0].src == InetAddress(src, 4000, 0, zone_b));

        // a connected wildcard receiver admits its peer only on the connected zone
        total = write_udp6(buffer[], src, 4000, local, probe.local_port, payload[]);
        pkt.init!RawFrame(buffer[0 .. total]);
        udp_input6(stack, &pkt.packet, IPv6Header.sizeof, link_b);
        assert(probe.recv_queue.length == 0);
        pkt.init!RawFrame(buffer[0 .. total]);
        udp_input6(stack, &pkt.packet, IPv6Header.sizeof, link_a);
        assert(probe.recv_queue.length == 1);

        // no receiver on the port, and a multicast group nobody joined
        total = write_udp6(buffer[], src, 4000, local, 5541, payload[]);
        pkt.init!RawFrame(buffer[0 .. total]);
        udp_input6(stack, &pkt.packet, IPv6Header.sizeof, link_a);
        total = write_udp6(buffer[], src, 4000, dst, 5540, payload[]);
        pkt.init!RawFrame(buffer[0 .. total]);
        udp_input6(stack, &pkt.packet, IPv6Header.sizeof, link_a);
        assert(on_a.recv_queue.length == 1 && on_b.recv_queue.length == 1);

        // a saturated receiver drops silently and stays bound
        total = write_udp6(buffer[], src, 4000, local, 5540, payload[]);
        foreach (_; 0 .. UdpPcb.max_queued + 1)
        {
            pkt.init!RawFrame(buffer[0 .. total]);
            udp_input6(stack, &pkt.packet, IPv6Header.sizeof, link_a);
        }
        assert(on_a.recv_queue.length == UdpPcb.max_queued);

        Link[4] links = [ link_a, link_b, link_c, null ];
        void clear_frames()
        {
            foreach (l; links)
                if (l)
                    l.frames = 0;
        }
        Link transmitted(bool sent)
        {
            Link seen;
            foreach (l; links)
            {
                if (!l || !l.frames)
                    continue;
                assert(sent && !seen && l.frames == 1);
                assert(l.frame[l.frame.length - payload.length .. l.frame.length] == payload[]);
                seen = l;
            }
            assert(sent == (seen !is null));
            return seen;
        }
        Link sent_on(UdpPcb* pcb, uint zone)
        {
            clear_frames();
            return transmitted(udp_send(stack, pcb, InetAddress(dst, 5353, 0, zone), payload[]));
        }

        UdpPcb bound;
        bound.family = AddressFamily.ipv6;
        assert(udp_bind(&bound, InetAddress(local, 5560, 0, zone_a)));
        assert(udp_join6(stack, &bound, dst, link_b));
        assert(sent_on(&bound, 0) is link_a && sent_on(&bound, zone_a) is link_a);
        assert(sent_on(&bound, zone_b) is null);
        assert(!udp_pin6(&bound, link_b) && udp_pin6(&bound, link_a));
        assert(sent_on(&bound, 0) is link_a && sent_on(&bound, zone_b) is null);
        udp_leave_all(stack, &bound);

        UdpPcb multi;
        multi.family = AddressFamily.ipv6;
        assert(udp_bind(&multi, InetAddress(IPv6AddrLit!"2001:db8::2", 5561)));
        assert(udp_join6(stack, &multi, dst, link_a) && udp_join6(stack, &multi, dst, link_b));
        assert(sent_on(&multi, 0) is link_a && sent_on(&multi, zone_b) is link_b);
        assert(sent_on(&multi, link_c.scope_id) is null);
        udp_leave6(stack, &multi, dst, link_a);
        assert(sent_on(&multi, 0) is link_b && sent_on(&multi, zone_a) is null);
        assert(udp_join6(stack, &multi, dst, link_a) && udp_pin6(&multi, link_b));
        assert(sent_on(&multi, 0) is link_b && sent_on(&multi, zone_a) is null);
        udp_leave_all(stack, &multi);

        IPv6Addr peer = IPv6AddrLit!"2001:db8:9::99";
        IPv6Addr[2] own = [ IPv6AddrLit!"2001:db8:9::1", IPv6AddrLit!"2001:db8:9::2" ];
        IPv6Address[2] addresses;
        IPv6Route[2] routes;
        ubyte[6] mac = [ 2, 0, 0, 0, 0, 0x99 ];
        foreach (i; 0 .. 2)
        {
            BaseInterface link = links[i];
            addresses[i] = Collection!IPv6Address().create(i ? "udp6-test-b" : "udp6-test-a", ObjectFlags.none, NamedArgument("address", IPv6NetworkAddress(own[i], 64)), NamedArgument("interface", link));
            routes[i] = Collection!IPv6Route().create(i ? "udp6-test-b" : "udp6-test-a", ObjectFlags.none, NamedArgument("destination", IPv6NetworkAddress(IPv6AddrLit!"2001:db8:9::", 64)), NamedArgument("out-interface", link));
            assert(addresses[i] && routes[i]);
            stack.neighbour_v6_cache.learn(peer, link, mac[]);
        }
        {
            IPAddr peer4 = IPAddrLit!"192.0.2.99";
            IPAddr[2] own4 = [ IPAddrLit!"192.0.2.1", IPAddrLit!"192.0.2.2" ];
            IPAddress[2] addresses4;
            foreach (i; 0 .. 2)
            {
                addresses4[i] = Collection!IPAddress().create(i ? "udp4-test-b" : "udp4-test-a", ObjectFlags.none, NamedArgument("address", IPNetworkAddress(own4[i], 24)), NamedArgument("interface", cast(BaseInterface)links[i]));
                stack.neighbour_v4_cache.learn(peer4, links[i], mac[]);
            }
            UdpPcb reply4;
            reply4.family = AddressFamily.ipv4;
            assert(udp_bind(&reply4, InetAddress(IPAddr.any, 5564)));
            foreach (i; [ 0, 1, 0, 1 ])
            {
                clear_frames();
                assert(transmitted(udp_send_on(stack, &reply4, InetAddress(peer4, 5353), links[i], payload[])) is links[i]);
                assert(IPAddr((cast(const(IPv4Header)*)links[i].frame.ptr).src) == own4[i]);
            }
            clear_frames();
            assert(transmitted(udp_send_on(stack, &reply4, InetAddress(peer4, 5353), link_c, payload[])) is null, "no address to send from");
            foreach (address; addresses4)
                address.destroy();
        }
        UdpPcb reply;
        reply.family = AddressFamily.ipv6;
        assert(udp_bind(&reply, InetAddress(IPv6Addr.any, 5562)));
        assert(udp_join6(stack, &reply, dst, link_a) && udp_join6(stack, &reply, dst, link_b));
        foreach (i; [ 0, 1, 0, 1 ])
        {
            clear_frames();
            assert(transmitted(udp_send_on(stack, &reply, InetAddress(peer, 5353), links[i], payload[])) is links[i]);
            assert((cast(const(IPv6Header)*)links[i].frame.ptr).src_addr == own[i]);
        }
        clear_frames();
        assert(transmitted(udp_send_on(stack, &reply, InetAddress(peer, 5353), link_c, payload[])) is null);
        assert(udp_pin6(&reply, link_b));
        clear_frames();
        assert(transmitted(udp_send_on(stack, &reply, InetAddress(peer, 5353), link_a, payload[])) is null);
        udp_leave_all(stack, &reply);
        foreach (i; 0 .. 2)
        {
            routes[i].destroy();
            addresses[i].destroy();
        }

        register_object_lifecycle_handler(&IPModule.module_state.object_lifecycle);
        scope(exit)
            unregister_object_lifecycle_handler(&IPModule.module_state.object_lifecycle);
        UdpPcb moving;
        moving.family = AddressFamily.ipv6;
        assert(udp_bind(&moving, InetAddress(IPv6AddrLit!"2001:db8::2", 5563)));
        udp_register(&moving);
        links[3] = Collection!Link().create("udp6-test-d");
        uint zone_d = links[3].scope_id;
        assert(udp_join6(stack, &moving, dst, links[3]) && udp_join6(stack, &moving, dst, link_b));
        assert(sent_on(&moving, 0) is links[3]);
        links[3].destroy();
        links[3] = null;
        assert(moving.groups6.length == 1 && sent_on(&moving, 0) is link_b && sent_on(&moving, zone_d) is null);
        links[3] = Collection!Link().create("udp6-test-d");
        assert(links[3].scope_id == zone_d && !mld_accepts(dst, links[3]) && sent_on(&moving, zone_d) is null);
        assert(udp_join6(stack, &moving, dst, links[3]) && mld_accepts(dst, links[3]));
        assert(sent_on(&moving, zone_d) is links[3] && sent_on(&moving, 0) is link_b);
        assert(udp_pin6(&moving, links[3]));
        links[3].destroy();
        links[3] = null;
        assert(sent_on(&moving, 0) is null && sent_on(&moving, zone_b) is null);
        assert(udp_join6(stack, &moving, IPv6AddrLit!"ff02::4f58", link_b));
        assert(sent_on(&moving, 0) is null && sent_on(&moving, zone_b) is null, "a join does not replace a pin");
        assert(udp_pin6(&moving, link_b) && sent_on(&moving, 0) is link_b);
        udp_leave_all(stack, &moving);
        udp_unregister(&moving);

        foreach (pcb; [&on_a, &on_b, &probe])
        {
            udp_unregister(pcb);
            foreach (ref dgm; pcb.recv_queue[])
                udp_free_datagram_data(dgm);
        }
    }
}
