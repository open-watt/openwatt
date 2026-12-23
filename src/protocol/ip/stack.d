module protocol.ip.stack;

version (ip_stack):
version (UseInternalIPStack):

import urt.array;
import urt.endian;
import urt.hash;
import urt.inet;
import urt.log;
import urt.time;

import manager.collection;
import manager.features : has;

import router.iface;
import router.iface.endpoint : ether_transport_input;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;

import protocol.ip : IPv4Header, IPv6Header, IPProtocol, ipv6_multicast_mac;
import protocol.ip.address;
import protocol.ip.arp;
import protocol.ip.firewall;
import protocol.ip.icmp;
import protocol.ip.icmp6;
import protocol.ip.igmp;
import protocol.ip.link6;
import protocol.ip.mld;
import protocol.ip.nd;
import protocol.ip.neighbour;
import protocol.ip.route;
import protocol.ip.tcp;
import protocol.ip.udp;

//version = DebugIP;            // bind / unbind, no-route, etc.
//version = DebugRawIngress;    // every packet entering on_packet
//version = DebugIPIngress;     // incoming ethernet packets
//version = DebugIPRoute;       // every route lookup result
//version = DebugIPEgress;      // every packet leaving via egress()
//version = DebugIPNeighbour;   // ARP / ND cache activity

nothrow @nogc:


__gshared uint _route_gen = 1;
__gshared ushort _ip_id;

void bump_route_generation()
{
    ++_route_gen;
}
uint route_generation()
    => _route_gen;

ushort next_ip_id()
    => ++_ip_id;

// an Ethernet header with two VLAN tags
enum ubyte ip_headroom = 22;

Packet* alloc_datagram(size_t length)
    => alloc_packet!RawFrame(length, ip_headroom);


struct RouteResultT(Addr)
{
    enum Kind : ubyte
    {
        none,           // no matching route -> ICMP unreachable
        local,          // destination is one of our IPAddresses -> deliver up
        forward,        // forward via out_iface, optionally through gateway
        blackhole,      // silently drop
    }

    Kind kind;
    BaseInterface out_iface;
    Addr next_hop;          // == destination if directly attached
}
alias RouteResult  = RouteResultT!IPAddr;
alias RouteResult6 = RouteResultT!IPv6Addr;


struct IPStack
{
nothrow @nogc:

    alias log = Log!"ip";

    void init_resolvers()
    {
        neighbour_v4.send_request = &v4_send_request;
        neighbour_v4.drain        = &v4_drain;
        static if (has!"inet6")
        {
            neighbour_v6.send_request = &v6_send_request;
            neighbour_v6.drain        = &v6_drain;
            neighbour_v6.unreachable  = &v6_unreachable;
            neighbour_v6.policy       = &v6_policy;
        }
    }

    void output_v4(Packet* pkt)
    {
        if (firewall_v4.run(HookPoint.output, pkt) == Verdict.drop)
            return packet_free(pkt);
        RouteResult r = route_lookup_v4(pkt);
        dispatch(pkt, r, firewall_v4);
    }

    void output_v4_routed(Packet* pkt, BaseInterface egress, IPAddr next_hop)
    {
        if (firewall_v4.run(HookPoint.output, pkt) == Verdict.drop)
            return packet_free(pkt);
        RouteResult r = RouteResult(RouteResult.Kind.forward, egress, next_hop);
        dispatch(pkt, r, firewall_v4);
    }

    static if (has!"inet6")
    {

    void output_v6(Packet* pkt, BaseInterface iface_hint = null)
    {
        if (firewall_v6.run(HookPoint.output, pkt) == Verdict.drop)
            return packet_free(pkt);
        RouteResult6 r = route_lookup_v6(pkt, iface_hint);
        dispatch_v6(pkt, r, null);
    }

    void output_v6_routed(Packet* pkt, BaseInterface egress, IPv6Addr next_hop)
    {
        if (firewall_v6.run(HookPoint.output, pkt) == Verdict.drop)
            return packet_free(pkt);
        RouteResult6 r = RouteResult6(RouteResult6.Kind.forward, egress, next_hop);
        dispatch_v6(pkt, r, null);
    }

    }

    void update()
    {
        MonoTime now = getTime();
        neighbour_v4.tick(now);
        version (UseInternalIPStack)
        {
            igmp_update(this, now);
            tcp_tick(this, now);
        }
        static if (has!"inet6")
        {
            nd_update(this, now);
            neighbour_v6.tick(now);
            mld_update(this, now);
            slaac_update(this, now);
        }
    }

    IPAddr select_source_v4(IPAddr dst)
    {
        RouteResult r = route_lookup_v4_dst(dst);
        if (r.kind == RouteResult.Kind.local)
            return dst;
        if (r.kind != RouteResult.Kind.forward || !r.out_iface)
            return IPAddr.any;
        foreach (a; Collection!IPAddress().values)
            if (a.iface is r.out_iface)
                return a.address.addr;
        return IPAddr.any;
    }

    RouteResult route_lookup_v4_dst(IPAddr dst)
    {
        if (dst.is_loopback())
        {
            version (DebugIPRoute)
                log.trace("route dst=", dst, " -> local (loopback)");
            return RouteResult(RouteResult.Kind.local, null, dst);
        }

        foreach (a; Collection!IPAddress().values)
        {
            if (a.address.addr == dst)
            {
                version (DebugIPRoute)
                    log.trace("route dst=", dst, " -> local on ", a.iface.name[]);
                return RouteResult(RouteResult.Kind.local, a.iface, dst);
            }
        }

        IPRoute best_rt = null;
        RouteResult best = RouteResult(RouteResult.Kind.none);
        foreach (rt; Collection!IPRoute().values)
        {
            if (!rt.destination.contains(dst))
                continue;
            if (best_rt && !route_preferred_v4(rt, best_rt))
                continue;
            if (rt.blackhole)
                best = RouteResult(RouteResult.Kind.blackhole);
            else
            {
                BaseInterface egress = rt.out_interface;
                if (!egress && rt.gateway != IPAddr.any)
                    egress = resolve_connected_iface(rt.gateway);
                if (!egress || (rt.connected && !egress.link_up))
                    continue;
                best = RouteResult(RouteResult.Kind.forward, egress, rt.gateway != IPAddr.any ? rt.gateway : dst);
            }
            best_rt = rt;
        }

        version (DebugIPRoute)
        {
            if (best.kind == RouteResult.Kind.none)
                log.trace("route dst=", dst, " -> none");
            else if (best.next_hop != IPAddr.any)
                log.trace("route dst=", dst, " -> kind=", best.kind, " via=", best.next_hop, " (", best.out_iface ? best.out_iface.name[] : "<none>", ')');
            else
                log.trace("route dst=", dst, " -> kind=", best.kind, " via=", best.out_iface ? best.out_iface.name[] : "<none>");
        }

        return best;
    }

    static if (has!"inet6")
    {

    IPv6Addr select_source_v6(IPv6Addr dst, BaseInterface iface_hint)
    {
        if (dst.is_link_local || dst.is_multicast)
        {
            if (iface_hint)
                return link_local_of(iface_hint);
            return IPv6Addr.any;
        }

        RouteResult6 r = route_lookup_v6_dst(dst, iface_hint);
        if (r.kind == RouteResult6.Kind.local)
            return dst;
        if (r.kind != RouteResult6.Kind.forward || !r.out_iface)
            return IPv6Addr.any;
        return preferred_source_v6(r.out_iface);
    }

    IPv6Addr select_source_v6_on_iface(IPv6Addr destination, BaseInterface iface)
    {
        if (!iface)
            return IPv6Addr.any;
        if (destination.is_link_local)
            return link_local_of(iface);
        return preferred_source_v6(iface);
    }

    bool owns_address_v6(IPv6Addr address)
    {
        foreach (candidate; Collection!IPv6Address().values)
            if (candidate.address.addr == address)
                return true;
        return address == IPv6Addr.loopback;
    }

    RouteResult6 route_lookup_v6_dst(IPv6Addr dst, BaseInterface iface_hint = null)
    {
        if (dst == IPv6Addr.loopback)
        {
            version (DebugIPRoute)
                log.trace("route6 dst=", dst, " -> local (loopback)");
            return RouteResult6(RouteResult6.Kind.local, null, dst);
        }

        foreach (a; Collection!IPv6Address().values)
        {
            if (a.address.addr == dst && (!dst.is_link_local || (iface_hint && a.iface is iface_hint)))
            {
                version (DebugIPRoute)
                    log.trace("route6 dst=", dst, " -> local on ", a.iface.name[]);
                return RouteResult6(RouteResult6.Kind.local, a.iface, dst);
            }
        }

        if (dst.is_link_local || dst.is_multicast)
        {
            if (iface_hint)
                return RouteResult6(RouteResult6.Kind.forward, iface_hint, dst);
            return RouteResult6(RouteResult6.Kind.none);
        }

        IPv6Route best_rt = null;
        ubyte best_prefix = 0;
        foreach (rt; Collection!IPv6Route().values)
        {
            if (!rt.destination.contains(dst))
                continue;
            ubyte plen = rt.destination.prefix_len;
            if (!route_preferred(plen, rt.distance, best_rt !is null, best_prefix, best_rt ? best_rt.distance : 0))
                continue;
            best_rt = rt;
            best_prefix = plen;
        }

        RouteResult6 best = RouteResult6(RouteResult6.Kind.none);
        if (best_rt)
        {
            if (best_rt.blackhole)
                best = RouteResult6(RouteResult6.Kind.blackhole);
            else
            {
                IPv6Addr next = best_rt.gateway != IPv6Addr.any ? best_rt.gateway : dst;
                BaseInterface egress = best_rt.out_interface;
                if (!egress && best_rt.gateway != IPv6Addr.any && !best_rt.gateway.is_link_local)
                    egress = resolve_connected_iface_v6(best_rt.gateway);
                if (egress)
                    best = RouteResult6(RouteResult6.Kind.forward, egress, next);
            }
        }

        // Same implicit-connected fallback HACK as v4; resolve both together.
        if (best.kind == RouteResult6.Kind.none)
        {
            if (BaseInterface egress = resolve_connected_iface_v6(dst))
                best = RouteResult6(RouteResult6.Kind.forward, egress, dst);
        }

        version (DebugIPRoute)
        {
            if (best.kind == RouteResult6.Kind.none)
                log.trace("route6 dst=", dst, " -> none");
            else
                log.trace("route6 dst=", dst, " -> kind=", best.kind, " via=", best.next_hop, " (", best.out_iface ? best.out_iface.name[] : "<none>", ')');
        }

        return best;
    }

    bool upper_protocol_v6(const(void)[] data, out size_t offset, out size_t next_header_offset, out IPProtocol protocol)
        => walk_ext_headers_v6(data, offset, next_header_offset, protocol);

    }

    // Frame handler registered for PacketType.ethernet by the IP module at init.
    // Ethernet-shaped frames (real Ethernet, VLAN sub-interfaces, Ethernet-bridge,
    // and protocols normalised to Ethernet framing) all funnel here.
    void on_packet(Packet* pkt, BaseInterface iface)
    {
        version (DebugRawIngress)
            log.trace("ingress if=", iface.name, " type=", pkt.type, " (", pkt.length, ") [ ", pkt.data[0 .. 24 < pkt.length ? 24 : pkt.length], 24 < pkt.length ? " ... ]" : " ]");

        if (pkt.type == PacketType.ethernet)
        {
            EthernetStation station = dyn_cast!EthernetStation(iface);
            debug assert(station !is null);
            if (station)
                return ethernet_ingress(pkt, station);
        }
        static if (has!"inet6")
        {
            if (pkt.type == PacketType._6lowpan)
                return ingress_v6(pkt, iface);
        }
        // TODO: ppp handler -> register for an appropriate PacketType
        // TODO: raw_ip tunnel handler -> register for PacketType.raw (peek IP version byte)
        packet_free(pkt);
    }

    void forget_interface(BaseInterface iface)
    {
        neighbour_v4.forget_interface(iface);
        static if (has!"inet6")
            neighbour_v6.forget_interface(iface);
    }

    ref inout(NeighbourCache!IPAddr) neighbour_v4_cache() inout pure return
        => neighbour_v4;
    static if (has!"inet6")
    ref inout(NeighbourCache!IPv6Addr) neighbour_v6_cache() inout pure return
        => neighbour_v6;

private:

    void ethernet_ingress(Packet* pkt, EthernetStation iface)
    {
        const Ethernet eth = pkt.hdr!Ethernet();
        if (eth.dst != iface.mac && !eth.dst.is_multicast())
            return packet_free(pkt); // promiscuous capture; not addressed to us
        version (DebugIPIngress)
            log.trace("ingress if=", iface.name, ' ', pkt.hdr!Ethernet().src, " --> ", pkt.hdr!Ethernet().dst, " (", pkt.length, ") [ ", pkt.data[0 .. 24 < pkt.length ? 24 : pkt.length], 24 < pkt.length ? " ... ]" : " ]");
        switch (eth.ether_type)
        {
            case EtherType.arp:
                on_arp(pkt, iface, neighbour_v4);
                break;
            case EtherType.ip4:
                return ingress_v4(pkt, iface);
            static if (has!"inet6")
            {
            case EtherType.ip6:
                return ingress_v6(pkt, iface);
            }
            case EtherType.ow:
                return ether_transport_input(pkt, iface);
            default:
                break;  // not an L3 frame we care about; another subscriber may handle it
        }
        packet_free(pkt);
    }

    void ingress_v4(Packet* pkt, BaseInterface iface)
    {
        if (pkt.data.length < IPv4Header.sizeof)
            return packet_free(pkt);

        const ip = cast(const IPv4Header*)pkt.data.ptr;
        if (ip.version_ != 4)
            return packet_free(pkt);
        if (ip.ihl < 5)
            return packet_free(pkt);
        size_t hdr_len = ip.ihl * 4;
        if (pkt.data.length < hdr_len)
            return packet_free(pkt);
        ushort total = ip.total_length.bigEndianToNative!ushort;
        if (total < hdr_len || total > pkt.data.length)
            return packet_free(pkt);
        pkt.truncate(total);
        if (internet_checksum(pkt.data.ptr[0 .. hdr_len]) != 0)
            return packet_free(pkt);

        // Learn (src_ip, l2_src_mac) from any unicast IPv4 frame.
        if (pkt.type == PacketType.ethernet)
        {
            const Ethernet eth = pkt.hdr!Ethernet();
            bool src_mcast = eth.src.is_multicast();
            bool onlink = is_connected_on_iface(IPAddr(ip.src), iface);
            if (!src_mcast && onlink)
                neighbour_v4.learn(IPAddr(ip.src), iface, eth.src.b[]);
        }

        // TODO: reassembly via ident/flags/frag_offset
        // TODO: conntrack lookup for stateful firewall

        if (firewall_v4.run(HookPoint.prerouting, pkt) == Verdict.drop)
            return packet_free(pkt);

        bool group_destination = is_multicast_or_broadcast_v4(IPAddr(ip.dst), iface);
        RouteResult r;
        if (group_destination)
            r = RouteResult(RouteResult.Kind.local, iface, IPAddr(ip.dst));
        else
            r = route_lookup_v4(pkt);
        dispatch(pkt, r, firewall_v4, true);
    }

    static if (has!"inet6")
    void ingress_v6(Packet* pkt, BaseInterface iface)
    {
        if (pkt.data.length < IPv6Header.sizeof)
            return packet_free(pkt);

        const ip = cast(const IPv6Header*)pkt.data.ptr;
        if (ip.version_ != 6)
            return packet_free(pkt);
        size_t total = IPv6Header.sizeof + loadBigEndian(cast(const(ushort)*)ip.payload_length.ptr);
        if (total > pkt.data.length)
            return packet_free(pkt);
        pkt.truncate(total);

        // TODO: reassembly via fragment extension header
        // TODO: conntrack lookup for stateful firewall

        if (firewall_v6.run(HookPoint.prerouting, pkt) == Verdict.drop)
            return packet_free(pkt);

        IPv6Addr dst = ip.dst_addr;
        IPv6Addr src = ip.src_addr;

        if (src.is_multicast)
            return packet_free(pkt);

        if (dst.is_multicast)
        {
            if (!mld_accepts(dst, iface))
                return packet_free(pkt);
            if (firewall_v6.run(HookPoint.input, pkt) == Verdict.drop)
                return packet_free(pkt);
            deliver_local_v6(pkt, iface);
            return;
        }

        if (is_our_ip_v6(dst, iface))
        {
            if (firewall_v6.run(HookPoint.input, pkt) == Verdict.drop)
                return packet_free(pkt);
            deliver_local_v6(pkt, iface);
            return;
        }

        // Link-local scope never crosses the link, in either address.
        if (dst.is_link_local || src.is_link_local)
            return packet_free(pkt);

        RouteResult6 r = route_lookup_v6_dst(dst);
        dispatch_v6(pkt, r, iface);
    }

    void dispatch(Packet* pkt, ref RouteResult r, ref FirewallChains fw, bool transit = false)
    {
        final switch (r.kind)
        {
            case RouteResult.Kind.none:
                version (DebugIP)
                    log.trace("no route for packet");
                icmp_send_error(this, IcmpType.dest_unreachable, IcmpDestUnreachableCode.net, pkt);
                return packet_free(pkt);
            case RouteResult.Kind.blackhole:
                return packet_free(pkt);
            case RouteResult.Kind.local:
                if (fw.run(HookPoint.input, pkt) == Verdict.drop)
                    return packet_free(pkt);
                deliver_local(pkt, r.out_iface);
                return;
            case RouteResult.Kind.forward:
            {
                static if (!has!"ip_forward")
                    if (transit)
                        return packet_free(pkt);
                if (pkt.data.length < IPv4Header.sizeof)
                    return packet_free(pkt);
                auto ip = cast(IPv4Header*)pkt.data.ptr;
                if (transit && ip.ttl <= 1)
                {
                    icmp_send_error(this, IcmpType.time_exceeded, 0, pkt);
                    return packet_free(pkt);
                }
                if (transit)
                {
                    --ip.ttl;
                    // Incremental checksum update (RFC 1624): TTL sits in the
                    // high byte of a 16-bit word, so reducing TTL by one
                    // raises the 1's-complement checksum by 256.
                    uint c = ip.checksum.bigEndianToNative!ushort;
                    c += 1 << 8;
                    c = (c & 0xFFFF) + (c >> 16);
                    ip.checksum = nativeToBigEndian(cast(ushort)c);
                }
                // TODO: if pkt.length > out_iface.actual_mtu, fragment (v4) or send PTB (v6)
                if (fw.run(HookPoint.forward, pkt) == Verdict.drop)
                    return packet_free(pkt);
                egress(pkt, r.out_iface, r.next_hop, fw);
                return;
            }
        }
    }

    static if (has!"inet6")
    {

    void dispatch_v6(Packet* pkt, ref RouteResult6 r, BaseInterface in_iface)
    {
        final switch (r.kind)
        {
            case RouteResult6.Kind.none:
                version (DebugIP)
                    log.trace("no route for v6 packet");
                static if (has!"ip_forward")
                    if (in_iface)
                        icmp6_send_error(this, Icmp6Type.dest_unreachable, Icmp6DestUnreachableCode.no_route, pkt, in_iface);
                return packet_free(pkt);
            case RouteResult6.Kind.blackhole:
                return packet_free(pkt);
            case RouteResult6.Kind.local:
                if (firewall_v6.run(HookPoint.input, pkt) == Verdict.drop)
                    return packet_free(pkt);
                deliver_local_v6(pkt, in_iface ? in_iface : r.out_iface);
                return;
            case RouteResult6.Kind.forward:
            {
                static if (!has!"ip_forward")
                    if (in_iface)
                        return packet_free(pkt);
                if (pkt.data.length < IPv6Header.sizeof)
                    return packet_free(pkt);
                auto ip = cast(IPv6Header*)pkt.data.ptr;
                if (in_iface)
                {
                    if (ip.hop_limit <= 1)
                    {
                        icmp6_send_error(this, Icmp6Type.time_exceeded, 0, pkt, in_iface);
                        return packet_free(pkt);
                    }
                }
                if (firewall_v6.run(HookPoint.forward, pkt) == Verdict.drop)
                    return packet_free(pkt);
                if (!r.out_iface)
                    return packet_free(pkt);
                uint mtu = r.out_iface.actual_mtu;
                if (mtu && pkt.data.length > mtu)
                {
                    if (in_iface)
                        icmp6_send_error(this, Icmp6Type.packet_too_big, 0, pkt, in_iface, mtu);
                    return packet_free(pkt);
                }
                if (in_iface)
                    --ip.hop_limit;
                egress_v6(pkt, r.out_iface, r.next_hop, in_iface);
                return;
            }
        }
    }

    void egress_v6(Packet* pkt, BaseInterface out_iface, IPv6Addr next_hop, BaseInterface in_iface = null)
    {
        if (firewall_v6.run(HookPoint.postrouting, pkt) == Verdict.drop)
            return packet_free(pkt);

        if (!out_iface)
            return packet_free(pkt);

        version (DebugIPEgress)
            log.trace("egress6 if=", out_iface.name, " next_hop=", next_hop, " (", pkt.length, ")");

        const(IPv6LinkOps)* link = ipv6_link_for(out_iface);
        if (!link)
            return packet_free(pkt);
        if (next_hop.is_multicast)
            return link.transmit(pkt, out_iface, next_hop, null);

        ubyte[16] scratch = void;
        const(ubyte)[] link_addr = link.derive ? link.derive(out_iface, next_hop, scratch[]) : null;
        if (out_iface.destroyed)
            return packet_free(pkt);
        if (link_addr is null)
        {
            const(ubyte)[] cached = neighbour_v6.resolve(next_hop, out_iface);
            if (cached is null)
            {
                version (DebugIPEgress)
                    log.trace("egress6 defer: no neighbour for ", next_hop, " (queued, awaiting resolution)");
                return neighbour_v6.pend(next_hop, out_iface, pkt, in_iface);
            }
            // copied out: transmitting may move the cache's entries
            scratch[0 .. cached.length] = cached[];
            link_addr = scratch[0 .. cached.length];
        }

        link.transmit(pkt, out_iface, next_hop, link_addr);
    }

    void deliver_local_v6(Packet* pkt, BaseInterface iface)
    {
        scope (exit) packet_free(pkt);
        size_t l4_offset, nh_offset;
        IPProtocol proto;
        if (!walk_ext_headers_v6(pkt.data, l4_offset, nh_offset, proto))
            return;

        switch (proto)
        {
            case IPProtocol.icmp6:
                .icmp6_input(this, pkt, l4_offset, iface);
                break;
            case IPProtocol.tcp:
                // TODO: v6 TCP delivery into the transport engine
                break;
            case IPProtocol.udp:
                .udp_input6(this, pkt, l4_offset, iface);
                break;
            case IPProtocol.no_next:
                break;
            default:
                icmp6_send_error(this, Icmp6Type.parameter_problem, 1, pkt, iface, cast(uint)nh_offset);
                break;
        }
    }

    // Walk v6 extension headers to the upper-layer protocol. Returns false for
    // malformed chains and fragments (no reassembly yet). nh_offset is the
    // offset of the field that named the resulting protocol.
    bool walk_ext_headers_v6(const(void)[] data, out size_t l4_offset, out size_t nh_offset, out IPProtocol proto)
    {
        if (data.length < IPv6Header.sizeof)
            return false;
        const ip = cast(const IPv6Header*)data.ptr;
        const bytes = cast(const(ubyte)*)data.ptr;

        IPProtocol next = ip.next_header;
        nh_offset = IPv6Header.next_header.offsetof;
        size_t offset = IPv6Header.sizeof;
        for (int depth = 0; depth < 8; ++depth)
        {
            switch (next)
            {
                case IPProtocol.hopopt:
                case IPProtocol.ipv6_opts:
                    if (data.length < offset + 8)
                        return false;
                    if (next == IPProtocol.hopopt && offset != IPv6Header.sizeof)
                        return false;
                    next = cast(IPProtocol)bytes[offset];
                    nh_offset = offset;
                    offset += (bytes[offset + 1] + 1) * 8;
                    if (offset > data.length)
                        return false;
                    break;
                case IPProtocol.ipv6_route:
                    if (data.length < offset + 8 || bytes[offset + 3] != 0)
                        return false;
                    next = cast(IPProtocol)bytes[offset];
                    nh_offset = offset;
                    offset += (bytes[offset + 1] + 1) * 8;
                    if (offset > data.length)
                        return false;
                    break;
                case IPProtocol.ipv6_frag:
                    return false;   // TODO: reassembly
                default:
                    l4_offset = offset;
                    proto = next;
                    return true;
            }
        }
        return false;
    }

    }

    BaseInterface resolve_connected_iface(IPAddr ip)
    {
        IPRoute best;
        foreach (route; Collection!IPRoute().values)
        {
            BaseInterface iface = route.out_interface;
            if (!route.connected || !iface || !iface.link_up || !route.destination.contains(ip))
                continue;
            if (!best || route_preferred_v4(route, best))
                best = route;
        }
        return best ? best.out_interface : null;
    }

    static if (has!"inet6")
    BaseInterface resolve_connected_iface_v6(IPv6Addr ip)
    {
        foreach (a; Collection!IPv6Address().values)
            if (a.address.contains(ip))
                return a.iface;
        return null;
    }

    bool is_connected_on_iface(IPAddr ip, BaseInterface iface)
    {
        foreach (a; Collection!IPAddress().values)
            if (a.iface is iface && a.address.contains(ip))
                return true;
        return false;
    }

    bool is_multicast_or_broadcast_v4(IPAddr dst, BaseInterface iface)
    {
        if (dst.is_multicast() || is_broadcast_for_interface(iface, dst))
            return true;
        return false;
    }

    RouteResult route_lookup_v4(const(Packet)* pkt)
    {
        if (pkt.length < IPv4Header.sizeof)
            return RouteResult(RouteResult.Kind.none);
        const IPv4Header* h = cast(const(IPv4Header)*)pkt.data.ptr;
        return route_lookup_v4_dst(IPAddr(h.dst));
    }

    static if (has!"inet6")
    RouteResult6 route_lookup_v6(const(Packet)* pkt, BaseInterface iface_hint = null)
    {
        if (pkt.length < IPv6Header.sizeof)
            return RouteResult6(RouteResult6.Kind.none);
        const IPv6Header* h = cast(const(IPv6Header)*)pkt.data.ptr;
        return route_lookup_v6_dst(h.dst_addr, iface_hint);
    }

    void egress(Packet* pkt, BaseInterface out_iface, IPAddr next_hop, ref FirewallChains fw)
    {
        if (fw.run(HookPoint.postrouting, pkt) == Verdict.drop)
            return packet_free(pkt);

        if (!out_iface)
            return packet_free(pkt);

        version (DebugIPEgress)
            log.trace("egress if=", out_iface.name, " next_hop=", next_hop, " (", pkt.length, ") [ ", pkt.data[0 .. 24 < pkt.length ? 24 : pkt.length], 24 < pkt.length ? " ... ]" : " ]");

        if (next_hop.is_multicast())
        {
            MACAddress destination;
            destination.b[0] = 0x01;
            destination.b[1] = 0x00;
            destination.b[2] = 0x5E;
            destination.b[3] = next_hop.b[1] & 0x7F;
            destination.b[4] = next_hop.b[2];
            destination.b[5] = next_hop.b[3];
            frame_and_send(pkt, out_iface, destination.b[]);
            return;
        }
        if (is_broadcast_for_interface(out_iface, next_hop))
        {
            MACAddress destination;
            destination.b[] = 0xFF;
            frame_and_send(pkt, out_iface, destination.b[]);
            return;
        }

        const(ubyte)[] link_addr = neighbour_v4.resolve(next_hop, out_iface);
        if (link_addr is null)
        {
            version (DebugIPEgress)
                log.trace("egress defer: no neighbour for ", next_hop, " (queued, awaiting resolution)");
            return neighbour_v4.pend(next_hop, out_iface, pkt);
        }

        frame_and_send(pkt, out_iface, link_addr);
    }

    void deliver_local(Packet* pkt, BaseInterface iface = null)
    {
        scope (exit) packet_free(pkt);
        if (pkt.data.length < IPv4Header.sizeof)
            return;
        const ip = cast(const IPv4Header*)pkt.data.ptr;
        if (ip.version_ != 4)
            return;     // v6 path not yet wired

        bool group_destination = iface && is_multicast_or_broadcast_v4(IPAddr(ip.dst), iface);
        if (group_destination && ip.protocol != IPProtocol.igmp && ip.protocol != IPProtocol.udp)
            return;

        switch (ip.protocol)
        {
            case IPProtocol.icmp:
                .icmp_input(this, pkt, iface);
                break;
            case IPProtocol.igmp:
                .igmp_input(pkt, iface);
                break;
            case IPProtocol.tcp:
                .tcp_input(this, pkt);
                break;
            case IPProtocol.udp:
                .udp_input(this, pkt, iface, group_destination);
                break;
            default:
                icmp_send_error(this, IcmpType.dest_unreachable, IcmpDestUnreachableCode.protocol, pkt);
                break;
        }
    }


    void v4_send_request(IPAddr target, BaseInterface iface)
    {
        if (EthernetStation station = dyn_cast!EthernetStation(iface))
            send_arp_request(target, station);
    }

    void v4_drain(Packet* pkt, BaseInterface iface, IPAddr, const(ubyte)[] link_addr)
    {
        frame_and_send(pkt, iface, link_addr);
    }

    static if (has!"inet6")
    {
        bool v6_send_request(IPv6Addr target, BaseInterface iface)
        {
            const(IPv6LinkOps)* link = ipv6_link_for(iface);
            return link && link.solicit && link.solicit(this, iface, target);
        }

        void v6_drain(Packet* pkt, BaseInterface iface, IPv6Addr next_hop, const(ubyte)[] link_addr)
        {
            if (const(IPv6LinkOps)* link = ipv6_link_for(iface))
                return link.transmit(pkt, iface, next_hop, link_addr);
            packet_free(pkt);
        }

        void v6_unreachable(Packet* pkt, BaseInterface out_iface, Ingress ingress)
        {
            BaseInterface back = ingress.forwarded ? ingress.iface : out_iface;
            if (back && !back.destroyed && !out_iface.destroyed)
                icmp6_send_error(this, Icmp6Type.dest_unreachable, Icmp6DestUnreachableCode.addr, pkt, back);
            packet_free(pkt);
        }

        ResolvePolicy v6_policy(BaseInterface iface)
        {
            const(IPv6LinkOps)* link = ipv6_link_for(iface);
            return link ? link.policy : ResolvePolicy();
        }
    }

    NeighbourCache!IPAddr neighbour_v4;
    FirewallChains firewall_v4;
    static if (has!"inet6")
    {
        NeighbourCache!IPv6Addr neighbour_v6;
        FirewallChains firewall_v6;
    }
    // TODO: ReassemblyTable reasm;
    // TODO: ConntrackTable conntrack;
}

void frame_and_send(Packet* pkt, BaseInterface out_iface, const(ubyte)[] link_addr)
{
    EthernetStation station = dyn_cast!EthernetStation(out_iface);
    if (!station || link_addr.length != 6 || pkt.data.length < 1)
        return packet_free(pkt);
    ubyte ver = (cast(const(ubyte)*)pkt.data.ptr)[0] >> 4;
    ref eth = pkt.reframe!Ethernet();
    eth.src = station.mac;
    eth.dst.b[] = link_addr[0 .. 6];
    eth.ether_type = ver == 6 ? EtherType.ip6 : EtherType.ip4;
    station.forward(pkt);
}


static if (has!"inet6")
{
    // RFC 6724 rules 2 and 3: a deprecated global address still outranks link-local for a global destination
    private IPv6Addr preferred_source_v6(BaseInterface iface)
    {
        IPv6Addr fallback = IPv6Addr.any;
        foreach (a; Collection!IPv6Address().values)
        {
            if (a.iface !is iface || a.address.addr.is_link_local)
                continue;
            if (!a.deprecated_)
                return a.address.addr;
            if (fallback == IPv6Addr.any)
                fallback = a.address.addr;
        }
        return fallback != IPv6Addr.any ? fallback : link_local_of(iface);
    }
}

private bool route_preferred(ubyte prefix, ubyte distance, bool have_best, ubyte best_prefix, ubyte best_distance) pure
    => !have_best || prefix > best_prefix || (prefix == best_prefix && distance < best_distance);

private bool route_preferred_v4(IPRoute route, IPRoute best)
{
    ubyte prefix = route.destination.prefix_len;
    ubyte best_prefix = best.destination.prefix_len;
    if (prefix != best_prefix || route.distance != best.distance)
        return route_preferred(prefix, route.distance, true, best_prefix, best.distance);
    if (!route.connected || !best.connected)
        return false;
    BaseInterface iface = route.out_interface, best_iface = best.out_interface;
    return iface && best_iface && iface.name.opCmp(best_iface.name[]) < 0;
}

unittest
{
    import manager.base : ObjectFlags;
    import manager.expression : NamedArgument;

    static class Link : BaseInterface
    {
        enum type_name = "connected-route-test-link";
    nothrow @nogc:

        ~this() {}

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
        }

        override int transmit(Packet*, MessageCallback, const(QueuePolicy)*)
            => -1;

        void carrier_up(bool up)
            => set_link(up);
    }

    auto addresses = Collection!IPAddress();
    auto routes = Collection!IPRoute();
    uint initial_routes = routes.item_count();
    Link second = Collection!Link().create("connected-test-b");
    Link first = Collection!Link().create("connected-test-a");
    assert(first && second && first.link_up && second.link_up);
    scope (exit)
    {
        first.destroy();
        second.destroy();
    }

    IPAddr peer = IPAddr(192, 0, 2, 254);
    IPRoute default_route = routes.create("connected-test-default", ObjectFlags.none,
        NamedArgument("destination", IPNetworkAddress(IPAddr.any, 0)),
        NamedArgument("out-interface", cast(BaseInterface)second));
    assert(default_route);
    scope (exit) default_route.destroy();

    IPAddress b = addresses.create("connected-test-b", ObjectFlags.none,
        NamedArgument("address", IPNetworkAddress(IPAddr(192, 0, 2, 1), 24)),
        NamedArgument("interface", cast(BaseInterface)second));
    IPAddress a1 = addresses.create("connected-test-a1", ObjectFlags.none,
        NamedArgument("address", IPNetworkAddress(IPAddr(192, 0, 2, 2), 24)),
        NamedArgument("interface", cast(BaseInterface)first));
    IPAddress a2 = addresses.create("connected-test-a2", ObjectFlags.dynamic,
        NamedArgument("address", IPNetworkAddress(IPAddr(192, 0, 2, 3), 24)),
        NamedArgument("interface", cast(BaseInterface)first));
    assert(b && a1 && a2);
    scope (exit)
    {
        a2.destroy();
        b.destroy();
    }

    IPStack stack;
    assert(routes.item_count() == initial_routes + 3);
    assert(stack.route_lookup_v4_dst(peer).out_iface is first);
    assert(stack.resolve_connected_iface(peer) is first);
    a1.destroy();
    assert(routes.item_count() == initial_routes + 3);
    assert(stack.route_lookup_v4_dst(peer).out_iface is first);

    first.carrier_up(false);
    assert(routes.item_count() == initial_routes + 2);
    assert(stack.route_lookup_v4_dst(peer).out_iface is second);
    first.carrier_up(true);
    addresses.update_all();
    assert(routes.item_count() == initial_routes + 3);
    assert(stack.route_lookup_v4_dst(peer).out_iface is first);

    a2.address = IPNetworkAddress(IPAddr(198, 51, 100, 3), 24);
    addresses.update_all();
    assert(stack.resolve_connected_iface(peer) is second);
    IPAddr new_peer = IPAddr(198, 51, 100, 254);
    assert(stack.route_lookup_v4_dst(new_peer).out_iface is first);
    a2.address = IPNetworkAddress(a2.address.addr, 32);
    addresses.update_all();
    assert(routes.item_count() == initial_routes + 2);
    assert(stack.route_lookup_v4_dst(new_peer).out_iface is second);
}


unittest
{
    assert(route_preferred(64, 10, false, 0, 0));
    assert(route_preferred(64, 10, true, 48, 1));
    assert(route_preferred(64, 9, true, 64, 10));
    assert(!route_preferred(48, 1, true, 64, 10));
    assert(!route_preferred(64, 10, true, 64, 10));

    static if (has!"inet6")
    {
        align(size_t.sizeof) ubyte[IPv6Header.sizeof + 8] data;
        auto ip = cast(IPv6Header*)data.ptr;
        ip.ver_tc_flow[0] = 0x60;
        ip.next_header = IPProtocol.ipv6_route;
        data[IPv6Header.sizeof] = IPProtocol.no_next;

        IPStack stack;
        size_t l4_offset;
        size_t nh_offset;
        IPProtocol protocol;

        data[IPv6Header.sizeof + 3] = 1;
        assert(!stack.walk_ext_headers_v6(data, l4_offset, nh_offset, protocol));

        data[IPv6Header.sizeof + 3] = 0;
        assert(stack.walk_ext_headers_v6(data, l4_offset, nh_offset, protocol));
        assert(l4_offset == data.length);
        assert(protocol == IPProtocol.no_next);
    }
}

unittest
{
    static if (has!"ipv6_ra")
    {
        import urt.mem : free;
        import manager.base : ObjectFlags;
        import protocol.ip : pseudo_header_checksum_v6;

        static class Link : EthernetStation
        {
            enum type_name = "icmp6-test-link";
        nothrow @nogc:

            ~this() {}
            uint transmissions;
            Array!ubyte captured;
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!Link, id, flags);
                _state = State.running;
                set_l2mtu(1280 + 14);
            }
            override void medium_tx(Packet* packet)
            {
                ++transmissions;
                captured = cast(const(ubyte)[])packet.data;
                packet_free(packet);
            }
        }

        Link ingress = Collection!Link().create("icmp6-test-ingress");
        Link egress = Collection!Link().create("icmp6-test-egress");
        IPv6Address address = Collection!IPv6Address().create("icmp6-test-address");
        scope(exit)
        {
            Collection!IPv6Address().remove(address);
            free(address);
            ingress.destroy();
            egress.destroy();
        }
        IPv6Addr local = IPv6Addr(0x2001, 0xdb8, 1, 0, 0, 0, 0, 1);
        IPv6Addr source = IPv6Addr(0x2001, 0xdb8, 1, 0, 0, 0, 0, 2);
        IPv6Addr destination = IPv6Addr(0x2001, 0xdb8, 2, 0, 0, 0, 0, 2);
        address.address = IPv6NetworkAddress(local, 64);
        address.iface = ingress;
        IPStack stack;
        ubyte[6] mac = [2, 0, 0, 0, 0, 1];
        stack.neighbour_v6.learn(source, ingress, mac[]);
        stack.neighbour_v6.learn(destination, egress, mac[]);

        align(uint.sizeof) ubyte[1500] data;
        auto ip = cast(IPv6Header*)data.ptr;
        ip.ver_tc_flow[0] = 0x60;
        ip.src_addr = source;
        ip.dst_addr = destination;
        ip.next_header = IPProtocol.udp;
        StackPacket packet;
        RouteResult6 route = RouteResult6(RouteResult6.Kind.forward, egress, destination);
        foreach (length; [1279, 1280, 1281, 1500])
        {
            ip.hop_limit = 64;
            storeBigEndian(cast(ushort*)ip.payload_length.ptr, cast(ushort)(length - 40));
            packet.init!Ethernet(data[0 .. length]);
            uint before = egress.transmissions;
            stack.dispatch_v6(&packet.packet, route, ingress);
            if (length <= 1280)
            {
                assert(egress.transmissions == before + 1 && ip.hop_limit == 63);
                assert(ingress.transmissions == 0);
            }
            else
            {
                assert(egress.transmissions == before && ip.hop_limit == 64);
                assert(ingress.captured.length == 1280);
                const reply = cast(const IPv6Header*)ingress.captured.ptr;
                assert(reply.src_addr == local && reply.dst_addr == source);
                assert(loadBigEndian(cast(const(ushort)*)reply.payload_length.ptr) == 1240);
                const(ubyte)[] error = ingress.captured[40 .. $];
                assert(error[0] == Icmp6Type.packet_too_big && error[1] == 0);
                assert(loadBigEndian(cast(const(uint)*)(error.ptr + 4)) == 1280);
                assert(error[8 .. $] == data[0 .. 1232]);
                ushort pseudo = pseudo_header_checksum_v6(reply.src, reply.dst, cast(uint)error.length, IPProtocol.icmp6);
                assert(internet_checksum(error, pseudo) == 0);
            }
        }
        assert(ingress.transmissions == 2 && egress.transmissions == 2);
        stack.dispatch_v6(&packet.packet, route, null);
        assert(ingress.transmissions == 2 && egress.transmissions == 2);

        ip.dst_addr = local;
        ip.next_header = IPProtocol.icmp6;
        ubyte[8] echo = [Icmp6Type.echo_request, 0, 0, 0, 0x4f, 0x57, 0, 42];
        data[40 .. 48] = echo[];
        foreach (length; 4 .. 9)
        {
            storeBigEndian(cast(ushort*)ip.payload_length.ptr, cast(ushort)length);
            data[42 .. 44] = 0;
            ushort pseudo = pseudo_header_checksum_v6(ip.src, ip.dst, cast(uint)length, IPProtocol.icmp6);
            storeBigEndian(cast(ushort*)(data.ptr + 42), internet_checksum(data[40 .. 40 + length], pseudo));
            packet.init!Ethernet(data[0 .. 40 + length]);
            icmp6_input(stack, &packet.packet, 40, ingress);
            assert(ingress.transmissions == (length == 8 ? 3 : 2));
        }
        assert(ingress.captured[40] == Icmp6Type.echo_reply);

        struct Replies
        {
            uint count;
            void reply(IPv6Addr, Duration) nothrow @nogc { ++count; }
        }
        Replies replies;
        ushort sequence = icmp6_echo_send(stack, local, ingress, &replies.reply);
        icmp6_echo_cancel(sequence);
        assert(sequence && replies.count == 1);
        IPv6Addr link_local = IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 1);
        address.address = IPv6NetworkAddress(link_local, 64);
        sequence = icmp6_echo_send(stack, link_local, ingress, &replies.reply);
        icmp6_echo_cancel(sequence);
        assert(sequence && replies.count == 2);
    }
}

unittest
{
    static if (has!"inet6")
    {
        import urt.mem.pagepool : page_category_heap, page_pool_num_categories, page_pool_stats;
        import manager.base : CompletionStatus, ObjectFlags;
        import manager.expression : NamedArgument;

        static final class Mesh : BaseInterface
        {
            enum type_name = "link6-test-mesh";
        nothrow @nogc:

            bool lingers;

            ~this() {}
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!Mesh, id, flags);
                _state = State.running;
                set_link(true);
            }
            override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*)
            {
                packet_free(packet);
                return 0;
            }
            override CompletionStatus shutdown()
                => lingers ? CompletionStatus.continue_ : CompletionStatus.complete;
            void finish()
            {
                set_state(State.destroyed);
            }
        }

        enum Callout : ubyte { none, accepts, derive, solicit, transmit }

        static struct Seen
        {
            uint solicits, sends;
            bool allow = true;
            IPv6Addr next_hop;
            ubyte[16] link;
            size_t link_length;
            bool multicast;
            uint flood;
            Callout depart;
            uint depart_after;
            BaseInterface iface;
            ubyte[56] head;
        }
        __gshared Seen seen;
        __gshared IPStack* reentrant;

        static void depart_at(Callout callout, BaseInterface iface)
        {
            if (seen.depart != callout || seen.depart_after-- > 0)
                return;
            seen.depart = Callout.none;
            iface.destroy();
        }
        static bool accepts(BaseInterface iface)
        {
            depart_at(Callout.accepts, iface);
            return dyn_cast!Mesh(iface) !is null;
        }
        static const(ubyte)[] derive(BaseInterface iface, IPv6Addr next_hop, ubyte[] scratch)
        {
            depart_at(Callout.derive, iface);
            if (!next_hop.is_link_local || next_hop.s[5] != 0x00ff || next_hop.s[6] != 0xfe00)
                return null;
            scratch[0] = next_hop.s[7] >> 8;
            scratch[1] = next_hop.s[7] & 0xff;
            return scratch[0 .. 2];
        }
        static bool solicit(ref IPStack, BaseInterface iface, IPv6Addr)
        {
            ++seen.solicits;
            depart_at(Callout.solicit, iface);
            return seen.allow;
        }
        static void transmit(Packet* pkt, BaseInterface iface, IPv6Addr next_hop, const(ubyte)[] link_addr)
        {
            ++seen.sends;
            seen.iface = iface;
            seen.next_hop = next_hop;
            seen.multicast = link_addr is null;
            seen.link_length = link_addr.length;
            seen.link[0 .. link_addr.length] = link_addr[];
            size_t head = pkt.data.length < seen.head.length ? pkt.data.length : seen.head.length;
            seen.head[0 .. head] = (cast(const(ubyte)*)pkt.data.ptr)[0 .. head];
            packet_free(pkt);
            depart_at(Callout.transmit, iface);

            uint flood = seen.flood;
            seen.flood = 0;
            foreach (i; 0 .. flood)
            {
                align(uint.sizeof) ubyte[IPv6Header.sizeof] header;
                auto ip = cast(IPv6Header*)header.ptr;
                ip.ver_tc_flow[0] = 0x60;
                ip.next_header = IPProtocol.no_next;
                ip.dst_addr = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x7777, cast(ushort)i);
                StackPacket reply;
                reply.init!RawFrame(header[]);
                reentrant.egress_v6(&reply.packet, iface, ip.dst_addr);
            }
        }

        static immutable IPv6LinkOps ops = IPv6LinkOps(&accepts, &derive, &solicit, &transmit, ResolvePolicy(3.seconds, 1, 2));
        assert(ipv6_link_register(&ops) && !ipv6_link_register(&ops));
        Mesh mesh = Collection!Mesh().create("link6-test-mesh");
        scope (exit)
        {
            ipv6_link_unregister(&ops);
            mesh.destroy();
        }
        assert(ipv6_link_for(mesh).transmit is &transmit);

        IPStack stack;
        stack.init_resolvers();

        align(uint.sizeof) ubyte[IPv6Header.sizeof + 8] data;
        auto ip = cast(IPv6Header*)data.ptr;
        ip.ver_tc_flow[0] = 0x60;
        ip.next_header = IPProtocol.no_next;
        ip.hop_limit = 64;
        ip.src_addr = IPv6Addr(0xfd00, 0, 0, 0, 0, 0x00ff, 0xfe00, 0x0400);
        StackPacket packet;
        void send(IPv6Addr next_hop)
        {
            ip.dst_addr = next_hop;
            packet.init!RawFrame(data[]);
            stack.egress_v6(&packet.packet, mesh, next_hop);
        }

        IPv6Addr group = IPv6Addr(0xff03, 0, 0, 0, 0, 0, 0, 2);
        send(group);
        assert(seen.sends == 1 && seen.multicast && seen.next_hop == group);

        send(IPv6Addr(0xfe80, 0, 0, 0, 0, 0x00ff, 0xfe00, 0x1234));
        assert(seen.sends == 2 && !seen.multicast && seen.link_length == 2 && seen.link[0 .. 2] == [ 0x12, 0x34 ]);
        assert(seen.solicits == 0);

        IPv6Addr eid = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x3333, 0x4444);
        foreach (i; 0 .. 3)
            send(eid);
        assert(seen.sends == 2 && seen.solicits == 1);
        assert(stack.neighbour_v6.find(eid, mesh).pending_count == 2);

        ubyte[2] rloc = [ 0x08, 0x01 ];
        stack.neighbour_v6.manage(eid, mesh, rloc[]);
        assert(seen.sends == 4 && seen.next_hop == eid && seen.link[0 .. 2] == rloc[]);
        stack.neighbour_v6.tick(getTime() + 3600.seconds);
        send(eid);
        assert(seen.sends == 5 && seen.solicits == 1);

        seen.allow = false;
        IPv6Addr refused = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x3333, 0x5555);
        send(refused);
        assert(seen.sends == 5 && seen.solicits == 2);
        assert(stack.neighbour_v6.find(refused, mesh).state == NeighbourState.failed);
        assert(stack.neighbour_v6.find(refused, mesh).pending_count == 0);

        seen.allow = true;
        IPv6Addr busy = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x3333, 0x6666);
        send(busy);
        send(busy);
        reentrant = &stack;
        seen.flood = 40;
        uint before = seen.sends;
        ubyte[2] router = [ 0x0c, 0x00 ];
        stack.neighbour_v6.manage(busy, mesh, router[]);
        assert(seen.sends == before + 2 && seen.next_hop == busy && seen.link[0 .. 2] == router[]);
        assert(stack.neighbour_v6.find(busy, mesh).pending_count == 0 && stack.neighbour_v6.entries.length > 40);

        static class Ether : EthernetStation
        {
            enum type_name = "link6-test-ether";
        nothrow @nogc:

            ~this() {}
            uint frames;
            MACAddress last_dst;
            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!Ether, id, flags);
                _state = State.running;
            }
            override void medium_tx(Packet* packet)
            {
                ++frames;
                last_dst = packet.hdr!Ethernet().dst;
                packet_free(packet);
            }
        }

        Mesh other = Collection!Mesh().create("link6-test-mesh2");
        Ether ether = Collection!Ether().create("link6-test-ether");
        scope (exit)
        {
            other.destroy();
            ether.destroy();
        }
        IPv6Addr shared_hop = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x3333, 0x9999);
        void send_on(BaseInterface iface)
        {
            ip.dst_addr = shared_hop;
            packet.init!RawFrame(data[]);
            stack.egress_v6(&packet.packet, iface, shared_hop);
        }
        uint sends = seen.sends, solicits = seen.solicits;
        send_on(mesh);
        send_on(other);
        send_on(ether);
        assert(seen.sends == sends && seen.solicits == solicits + 2);
        auto on_mesh = stack.neighbour_v6.find(shared_hop, mesh);
        auto on_other = stack.neighbour_v6.find(shared_hop, other);
        auto on_ether = stack.neighbour_v6.find(shared_hop, ether);
        assert(on_mesh && on_other && on_ether && on_mesh !is on_other && on_mesh !is on_ether);
        assert(on_mesh.pending_count == 1 && on_other.pending_count == 1 && on_ether.pending_count == 1);

        ubyte[2] first = [ 0x14, 0x00 ];
        stack.neighbour_v6.manage(shared_hop, mesh, first[]);
        assert(seen.sends == sends + 1 && seen.iface is mesh && seen.link[0 .. 2] == first[]);
        assert(!stack.neighbour_v6.resolve(shared_hop, other) && !stack.neighbour_v6.resolve(shared_hop, ether));
        assert(stack.neighbour_v6.find(shared_hop, other).pending_count == 1);
        assert(stack.neighbour_v6.find(shared_hop, ether).pending_count == 1);

        ubyte[2] second = [ 0x18, 0x00 ];
        stack.neighbour_v6.manage(shared_hop, other, second[]);
        assert(seen.sends == sends + 2 && seen.iface is other && seen.link[0 .. 2] == second[]);
        assert(stack.neighbour_v6.resolve(shared_hop, mesh) == first[]);

        ubyte[6] mac = [ 2, 0, 0, 0, 0, 0x42 ];
        uint frames = ether.frames;
        stack.neighbour_v6.learn(shared_hop, ether, mac[]);
        assert(ether.frames == frames + 1 && ether.last_dst.b == mac && seen.sends == sends + 2);
        assert(stack.neighbour_v6.resolve(shared_hop, mesh) == first[] && stack.neighbour_v6.resolve(shared_hop, other) == second[]);
        assert(!stack.neighbour_v6.find(shared_hop, ether).managed);

        static if (has!"ip_forward")
        {
            {
                import urt.mem : free;

                IPv6Address global = Collection!IPv6Address().create("link6-test-global");
                IPv6Address scoped = Collection!IPv6Address().create("link6-test-scoped");
                scope (exit)
                {
                    Collection!IPv6Address().remove(global);
                    Collection!IPv6Address().remove(scoped);
                    free(global);
                    free(scoped);
                }
                IPv6Addr router_global = IPv6Addr(0xfd01, 0, 0, 0, 0, 0, 0, 1);
                IPv6Addr router_scoped = IPv6Addr(0xfe80, 0, 0, 0, 0, 0x00ff, 0xfe00, 0x0400);
                global.address = IPv6NetworkAddress(router_global, 64);
                global.iface = other;
                scoped.address = IPv6NetworkAddress(router_scoped, 64);
                scoped.iface = other;

                IPv6Addr far = IPv6Addr(0xfd02, 0, 0, 0, 0, 0, 0, 1);
                void forward(IPv6Addr source)
                {
                    ip.src_addr = source;
                    ip.dst_addr = far;
                    ip.hop_limit = 64;
                    packet.init!RawFrame(data[]);
                    RouteResult6 route = RouteResult6(RouteResult6.Kind.forward, mesh, far);
                    stack.dispatch_v6(&packet.packet, route, other);
                }
                bool reported(IPv6Addr source, IPv6Addr to)
                {
                    auto error = cast(const(IPv6Header)*)seen.head.ptr;
                    return seen.iface is other && error.src_addr == source && error.dst_addr == to && error.next_header == IPProtocol.icmp6
                        && seen.head[40] == Icmp6Type.dest_unreachable && seen.head[41] == Icmp6DestUnreachableCode.addr;
                }

                IPv6Addr sender = IPv6Addr(0xfd01, 0, 0, 0, 0, 0, 0, 0x99);
                stack.neighbour_v6.manage(sender, other, second[]);
                seen.allow = false;
                sends = seen.sends;
                forward(sender);
                assert(seen.sends == sends + 1 && seen.next_hop == sender && reported(router_global, sender));

                IPv6Addr ambiguous = IPv6Addr(0xfe80, 0, 0, 0, 0, 0x00ff, 0xfe00, 0x0900);
                forward(ambiguous);
                assert(seen.sends == sends + 2 && seen.next_hop == ambiguous && reported(router_scoped, ambiguous));

                static struct Pinged
                {
                    uint errors;
                    ubyte type, code;
                    void reply(IPv6Addr, Duration) nothrow @nogc {}
                    void error(IPv6Addr, ubyte type, ubyte code, uint) nothrow @nogc
                    {
                        ++errors;
                        this.type = type;
                        this.code = code;
                    }
                }
                Pinged pinged;
                ushort sequence = icmp6_echo_send(stack, IPv6Addr(0xfd01, 0, 0, 0, 0, 0, 0, 0x77), other, &pinged.reply, &pinged.error);
                icmp6_echo_cancel(sequence);
                assert(sequence && pinged.errors == 1 && seen.sends == sends + 2);
                assert(pinged.type == Icmp6Type.dest_unreachable && pinged.code == Icmp6DestUnreachableCode.addr);
                seen.allow = true;
            }
        }

        static struct Departures
        {
            IPStack* stack;
            void on(BaseObject object, ObjectLifecycleEvent event) nothrow @nogc
            {
                if (event != ObjectLifecycleEvent.destroyed)
                    return;
                if (BaseInterface iface = dyn_cast!BaseInterface(object))
                    stack.forget_interface(iface);
            }
        }
        Departures departures = Departures(&stack);
        register_object_lifecycle_handler(&departures.on);
        scope (exit)
            unregister_object_lifecycle_handler(&departures.on);

        Mesh doomed = Collection!Mesh().create("link6-test-doomed");
        seen.allow = true;
        IPv6Addr waiting = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x3333, 0xaaaa);
        IPv6Addr owned = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x3333, 0xbbbb);
        static uint pages_in_use()
        {
            uint n = page_pool_stats(page_category_heap).pages_in_use;
            foreach (c; 0 .. page_pool_num_categories())
                n += page_pool_stats(cast(ubyte)c).pages_in_use;
            return n;
        }
        uint pages = pages_in_use();

        Mesh fleeting = Collection!Mesh().create("link6-test-fleeting");
        foreach (i; 0 .. 2)
            stack.neighbour_v6.pend(waiting, fleeting, alloc_packet!RawFrame(data[]));
        sends = seen.sends;
        seen.depart = Callout.transmit;
        stack.neighbour_v6.manage(waiting, fleeting, first[]);
        assert(seen.sends == sends + 1 && !stack.neighbour_v6.find(waiting, fleeting) && pages_in_use() == pages);

        IPv6Addr derivable = IPv6Addr(0xfe80, 0, 0, 0, 0, 0x00ff, 0xfe00, 0x1234);
        void lose(Callout callout, uint after, IPv6Addr next_hop)
        {
            Mesh lost = Collection!Mesh().create("link6-test-lost");
            size_t entries = stack.neighbour_v6.entries.length;
            sends = seen.sends;
            solicits = seen.solicits;
            seen.depart = callout;
            seen.depart_after = after;
            stack.egress_v6(alloc_packet!RawFrame(data[]), lost, next_hop);
            assert(seen.depart == Callout.none && lost.destroyed);
            assert(seen.sends == sends && seen.solicits == solicits + (callout == Callout.solicit ? 1 : 0));
            assert(stack.neighbour_v6.entries.length == entries && pages_in_use() == pages);
        }
        lose(Callout.accepts, 0, group);
        lose(Callout.accepts, 0, derivable);
        lose(Callout.derive, 0, derivable);
        lose(Callout.derive, 0, waiting);
        foreach (lookup; 0 .. 3)
            lose(Callout.accepts, lookup, waiting);
        lose(Callout.solicit, 0, waiting);

        fleeting = Collection!Mesh().create("link6-test-fleeting");
        stack.neighbour_v6.pend(waiting, fleeting, alloc_packet!RawFrame(data[]));
        sends = seen.sends;
        seen.depart = Callout.accepts;
        seen.depart_after = 0;
        stack.neighbour_v6.manage(waiting, fleeting, first[]);
        assert(seen.sends == sends && !stack.neighbour_v6.find(waiting, fleeting) && pages_in_use() == pages);

        foreach (i; 0 .. 2)
            stack.neighbour_v6.pend(waiting, doomed, alloc_packet!RawFrame(data[]));
        assert(stack.neighbour_v6.find(waiting, doomed).pending_count == 2);
        stack.neighbour_v6.manage(owned, doomed, first[]);
        stack.neighbour_v6.pend(shared_hop, doomed, alloc_packet!RawFrame(data[]));
        size_t before_removal = stack.neighbour_v6.entries.length;
        sends = seen.sends;
        solicits = seen.solicits;

        doomed.destroy();
        foreach (ref e; stack.neighbour_v6.entries)
            assert(e.iface !is doomed);
        assert(stack.neighbour_v6.entries.length == before_removal - 3 && pages_in_use() == pages);
        stack.neighbour_v6.tick(getTime() + 3600.seconds);
        assert(seen.sends == sends && seen.solicits == solicits);
        assert(stack.neighbour_v6.resolve(shared_hop, mesh) == first[] && stack.neighbour_v6.resolve(shared_hop, other) == second[]);

        IPv6Address address = Collection!IPv6Address().create("link6-test-address");
        scope (exit)
        {
            import urt.mem : free;
            Collection!IPv6Address().remove(address);
            free(address);
        }
        IPv6Addr local = IPv6Addr(0xfe80, 0, 0, 0, 0, 0x00ff, 0xfe00, 0x0400);
        IPv6Addr peer = IPv6Addr(0xfe80, 0, 0, 0, 0, 0x00ff, 0xfe00, 0x0800);
        address.address = IPv6NetworkAddress(local, 64);

        static struct Patient
        {
            ResolvePolicy policy(BaseInterface) nothrow @nogc
                => ResolvePolicy(1.seconds, 3, 2);
        }
        Patient patient;
        stack.neighbour_v6.policy = &patient.policy;
        Mesh arrival = Collection!Mesh().create("link6-test-arrival");
        ip.src_addr = peer;
        foreach (replaced; 0 .. 2)
        {
            IPv6Addr stuck = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x3333, cast(ushort)(0xcc00 + replaced));
            ip.dst_addr = stuck;
            seen.allow = true;
            stack.egress_v6(alloc_packet!RawFrame(data[]), mesh, stuck, arrival);
            assert(stack.neighbour_v6.find(stuck, mesh).pending_count == 1);
            if (replaced)
            {
                uint zone = arrival.scope_id;
                arrival.destroy();
                arrival = Collection!Mesh().create("link6-test-arrival");
                assert(arrival.scope_id == zone);
            }
            address.iface = arrival;
            seen.allow = false;
            sends = seen.sends;
            stack.neighbour_v6.tick(getTime() + 2.seconds);
            assert(stack.neighbour_v6.find(stuck, mesh).state == NeighbourState.failed);
            assert(stack.neighbour_v6.find(stuck, mesh).pending_count == 0);
            if (replaced)
                assert(seen.sends == sends);
            else
                assert(seen.sends == sends + 1 && seen.iface is arrival && seen.next_hop == peer);
        }
        arrival.destroy();

        IPv6Addr remote = IPv6Addr(0xfd05, 0, 0, 0, 0, 0, 0, 0x99);
        IPv6Route back = Collection!IPv6Route().create("link6-test-back", ObjectFlags.none, NamedArgument("destination", IPv6NetworkAddress(remote, 128)), NamedArgument("out-interface", cast(BaseInterface)other));
        scope (exit)
            back.destroy();
        stack.neighbour_v6.manage(remote, other, second[]);
        address.address = IPv6NetworkAddress(IPv6Addr(0xfd05, 0, 0, 0, 0, 0, 0, 1), 64);
        ip.src_addr = remote;
        pages = pages_in_use();
        foreach (closing; 0 .. 3)
        {
            Mesh[2] ends = [ Collection!Mesh().create("link6-test-ingress"), Collection!Mesh().create("link6-test-egress") ];
            address.iface = ends[0];
            IPv6Addr stuck = IPv6Addr(0xfd00, 0, 0, 0, 0x1111, 0x2222, 0x3333, 0xdddd);
            ip.dst_addr = stuck;
            seen.allow = true;
            stack.egress_v6(alloc_packet!RawFrame(data[]), ends[1], stuck, ends[0]);
            Mesh leaving = closing ? ends[closing - 1] : null;
            if (leaving)
            {
                leaving.lingers = true;
                leaving.destroy();
            }
            assert(stack.neighbour_v6.find(stuck, ends[1]).pending_count == 1, "teardown is not over");
            seen.allow = false;
            sends = seen.sends;
            stack.neighbour_v6.tick(getTime() + 2.seconds);
            assert(stack.neighbour_v6.find(stuck, ends[1]).pending_count == 0 && pages_in_use() == pages);
            if (leaving)
                assert(seen.sends == sends);
            else
                assert(seen.sends == sends + 1 && seen.iface is other && seen.next_hop == remote);
            foreach (end; ends)
            {
                if (end is leaving)
                    end.finish();
                else
                    end.destroy();
            }
            assert(!stack.neighbour_v6.find(stuck, ends[1]));
        }

        static struct Bare
        {
            enum Type = PacketType._6lowpan;
        }
        address.address = IPv6NetworkAddress(local, 64);
        address.iface = mesh;

        align(uint.sizeof) ubyte[IPv6Header.sizeof + 8] echo;
        auto request = cast(IPv6Header*)echo.ptr;
        request.ver_tc_flow[0] = 0x60;
        storeBigEndian(cast(ushort*)request.payload_length.ptr, ushort(8));
        request.next_header = IPProtocol.icmp6;
        request.hop_limit = 255;
        request.src_addr = peer;
        request.dst_addr = local;
        ubyte[8] message = [ Icmp6Type.echo_request, 0, 0, 0, 0, 1, 0, 1 ];
        echo[IPv6Header.sizeof .. $] = message[];
        import protocol.ip : pseudo_header_checksum_v6;
        ushort pseudo = pseudo_header_checksum_v6(request.src, request.dst, 8, IPProtocol.icmp6);
        storeBigEndian(cast(ushort*)(echo.ptr + IPv6Header.sizeof + 2), internet_checksum(echo[IPv6Header.sizeof .. $], pseudo));

        Packet* incoming = alloc_packet!Bare(echo.length);
        (cast(ubyte[])incoming.payload)[] = echo[];
        uint sent = seen.sends;
        stack.on_packet(incoming, mesh);
        assert(seen.sends == sent + 1 && seen.next_hop == peer && seen.link[0 .. 2] == [ 0x08, 0x00 ]);
    }
}
