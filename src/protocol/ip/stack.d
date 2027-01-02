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
import protocol.ip.mld;
import protocol.ip.nd;
import protocol.ip.neighbour;
import protocol.ip.reassembly;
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
            reassembly_v6.tick(this, now);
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
        => walk_ext_headers_v6(data, offset, next_header_offset, protocol, true);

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
        // TODO: sixlowpan handler -> register for PacketType._6lowpan
        // TODO: ppp handler -> register for an appropriate PacketType
        // TODO: raw_ip tunnel handler -> register for PacketType.raw (peek IP version byte)
        packet_free(pkt);
    }

    void forget_interface(BaseInterface iface)
    {
        neighbour_v4.forget_interface(iface);
        static if (has!"inet6")
        {
            neighbour_v6.forget_interface(iface);
            reassembly_v6.forget_interface(iface);
        }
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
        {
            r = route_lookup_v4(pkt);
            if (r.kind != RouteResult.Kind.local && is_link_group(*pkt))
                return packet_free(pkt);
        }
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

        if (is_link_group(*pkt))
            return packet_free(pkt);

        RouteResult6 r = route_lookup_v6_dst(dst);
        dispatch_v6(pkt, r, iface);
    }

    // Every station on the link received this packet; routing it would duplicate it (RFC 1812 5.3.4 for IPv4).
    static bool is_link_group(ref const Packet pkt)
        => pkt.type == PacketType.ethernet && pkt.hdr!Ethernet().dst.is_multicast();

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
                egress_v6(pkt, r.out_iface, r.next_hop);
                return;
            }
        }
    }

    void egress_v6(Packet* pkt, BaseInterface out_iface, IPv6Addr next_hop)
    {
        if (firewall_v6.run(HookPoint.postrouting, pkt) == Verdict.drop)
            return packet_free(pkt);

        if (!out_iface)
            return packet_free(pkt);

        version (DebugIPEgress)
            log.trace("egress6 if=", out_iface.name, " next_hop=", next_hop, " (", pkt.length, ")");

        if (next_hop.is_multicast)
        {
            MACAddress mac = ipv6_multicast_mac(next_hop);
            frame_and_send(pkt, out_iface, mac.b[]);
            return;
        }

        const(ubyte)[] link_addr = neighbour_v6.resolve(next_hop, out_iface);
        if (link_addr is null)
        {
            version (DebugIPEgress)
                log.trace("egress6 defer: no neighbour for ", next_hop, " (queued, awaiting resolution)");
            return neighbour_v6.pend(next_hop, out_iface, pkt);
        }

        frame_and_send(pkt, out_iface, link_addr);
    }

    void deliver_local_v6(Packet* pkt, BaseInterface iface, bool reassembled = false)
    {
        scope (exit) packet_free(pkt);
        size_t l4_offset, nh_offset;
        IPProtocol proto;
        if (!walk_ext_headers_v6(pkt.data, l4_offset, nh_offset, proto))
            return;

        switch (proto)
        {
            case IPProtocol.ipv6_frag:
                if (Packet* whole = reassembly_v6.add(this, pkt, l4_offset, nh_offset, iface))
                    deliver_local_v6(whole, iface, true);
                break;
            case IPProtocol.icmp6:
                // RFC 6980: neighbour discovery is never fragmented
                if (reassembled)
                {
                    ubyte type = (cast(const(ubyte)*)pkt.data.ptr)[l4_offset];
                    if (type >= Icmp6Type.router_solicit && type <= Icmp6Type.redirect)
                        break;
                }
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

    // Walk v6 extension headers to the upper-layer protocol, or to a fragment
    // header that hides it. Returns false for malformed chains. nh_offset is
    // the offset of the field that named the resulting protocol.
    pragma(inline, false)
    bool walk_ext_headers_v6(const(void)[] data, out size_t l4_offset, out size_t nh_offset, out IPProtocol proto, bool into_fragment = false)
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
                    if (data.length < offset + 8)
                        return false;
                    if (!into_fragment || loadBigEndian(cast(const(ushort)*)(bytes + offset + 2)) >= 8)
                        goto default;
                    into_fragment = false;
                    next = cast(IPProtocol)bytes[offset];
                    nh_offset = offset;
                    offset += 8;
                    break;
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

    // TODO: when sixlowpan / ppp / raw_ip are added, dispatch by iface type
    //       (or by a virtual on BaseInterface) to choose the framing.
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

    void v4_drain(Packet* pkt, BaseInterface iface, const(ubyte)[] link_addr)
    {
        frame_and_send(pkt, iface, link_addr);
    }

    static if (has!"inet6")
    {
        void v6_send_request(IPv6Addr target, BaseInterface iface)
        {
            if (EthernetStation station = dyn_cast!EthernetStation(iface))
                send_neighbour_solicit(this, target, station);
        }

        void v6_drain(Packet* pkt, BaseInterface iface, const(ubyte)[] link_addr)
        {
            frame_and_send(pkt, iface, link_addr);
        }
    }

    NeighbourCache!IPAddr neighbour_v4;
    FirewallChains firewall_v4;
    static if (has!"inet6")
    {
        NeighbourCache!IPv6Addr neighbour_v6;
        FirewallChains firewall_v6;
        Reassembly reassembly_v6;
    }
    // TODO: ConntrackTable conntrack;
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
        data[40] = IPProtocol.udp;
        StackPacket packet;
        RouteResult6 route = RouteResult6(RouteResult6.Kind.forward, egress, destination);
        foreach (length; [1279, 1280, 1281, 1500])
        {
            ip.hop_limit = 64;
            ip.next_header = length == 1500 ? IPProtocol.ipv6_frag : IPProtocol.udp;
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

        uint replies_before;
        void deliver(BaseInterface link, IPProtocol next_header, const(ubyte)[] content, ubyte hop_limit = 64)
        {
            ip.next_header = next_header;
            ip.hop_limit = hop_limit;
            storeBigEndian(cast(ushort*)ip.payload_length.ptr, cast(ushort)content.length);
            data[40 .. 40 + content.length] = content[];
            packet.init!Ethernet(data[0 .. 40 + content.length]);
            replies_before = ingress.transmissions;
            stack.deliver_local_v6(&packet.packet, link);
        }
        static ubyte[8] fragment_header(ubyte next_header, ubyte position)
            => [next_header, 0, 0, position, 0, 0, 0, 7];

        ubyte[24] nested;
        nested[0 .. 8] = fragment_header(IPProtocol.icmp6, 0);
        nested[8 .. 16] = echo[];
        ushort sum = internet_checksum(echo[], pseudo_header_checksum_v6(ip.src, ip.dst, 8, IPProtocol.icmp6));
        storeBigEndian(cast(ushort*)(nested.ptr + 10), sum);
        deliver(ingress, IPProtocol.ipv6_frag, nested[0 .. 16]);
        assert(ingress.transmissions == replies_before + 1);
        nested[16 .. 24] = nested[8 .. 16];
        nested[8 .. 16] = nested[0 .. 8];
        nested[0] = IPProtocol.ipv6_frag;
        deliver(ingress, IPProtocol.ipv6_frag, nested[]);
        assert(ingress.transmissions == replies_before, "a nested fragment header delivers nothing");

        ubyte[24] whole = 0;
        whole[0 .. 8] = echo[];
        sum = internet_checksum(whole[], pseudo_header_checksum_v6(ip.src, ip.dst, 24, IPProtocol.icmp6));
        storeBigEndian(cast(ushort*)(whole.ptr + 2), sum);
        ubyte[24] head = void, tail = void;
        head[0 .. 8] = fragment_header(IPProtocol.icmp6, 1);
        head[8 .. 24] = whole[0 .. 16];
        tail[0 .. 8] = fragment_header(IPProtocol.icmp6, 16);
        tail[8 .. 16] = whole[16 .. 24];
        foreach (replaced; 0 .. 2)
        {
            Link link = Collection!Link().create("icmp6-test-reused");
            uint zone = link.scope_id;
            deliver(link, IPProtocol.ipv6_frag, head[]);
            if (replaced)
            {
                stack.forget_interface(link);
                link.destroy();
                link = Collection!Link().create("icmp6-test-reused");
                assert(link.scope_id == zone);
            }
            deliver(link, IPProtocol.ipv6_frag, tail[0 .. 16]);
            assert(ingress.transmissions == replies_before + !replaced, "pieces do not outlive their link");
            stack.forget_interface(link);
            link.destroy();
        }

        ubyte[40] advert = 0;
        advert[0 .. 8] = fragment_header(IPProtocol.icmp6, 0);
        advert[8] = Icmp6Type.neighbour_advert;
        advert[12] = 0x60;
        advert[16 .. 32] = ip.src[];
        static immutable ubyte[8] link_address = [2, 1, 2, 0, 0, 0, 0, 9];
        advert[32 .. 40] = link_address[];
        sum = internet_checksum(advert[8 .. 40], pseudo_header_checksum_v6(ip.src, ip.dst, 32, IPProtocol.icmp6));
        storeBigEndian(cast(ushort*)(advert.ptr + 10), sum);
        deliver(ingress, IPProtocol.ipv6_frag, advert[], 255);
        assert(stack.neighbour_v6.resolve(source, ingress) == mac[]);
        deliver(ingress, IPProtocol.icmp6, advert[8 .. 40], 255);
        assert(stack.neighbour_v6.resolve(source, ingress) == advert[34 .. 40]);

        IPv6Addr group = IPv6Addr(0xff02, 0, 0, 0, 0, 0, 0, 0xfb);
        ip.src_addr = IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 2);
        ip.dst_addr = group;
        whole[] = 0;
        whole[0] = Icmp6Type.listener_report;
        whole[8 .. 24] = ip.dst[];
        sum = internet_checksum(whole[], pseudo_header_checksum_v6(ip.src, ip.dst, 24, IPProtocol.icmp6));
        storeBigEndian(cast(ushort*)(whole.ptr + 2), sum);
        head[8 .. 24] = whole[0 .. 16];
        tail[8 .. 16] = whole[16 .. 24];
        foreach (heard; 0 .. 2)
        {
            assert(mld_join(stack, group, ingress));
            if (heard)
            {
                deliver(ingress, IPProtocol.ipv6_frag, head[], 1);
                deliver(ingress, IPProtocol.ipv6_frag, tail[0 .. 16], 1);
            }
            uint before = ingress.transmissions;
            mld_leave(stack, group, ingress);
            assert(ingress.transmissions == before + !heard, "another listener's fragmented report makes our Done unnecessary");
        }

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
    import manager.base : ObjectFlags;
    import manager.expression : NamedArgument;

    static class Link : EthernetStation
    {
        enum type_name = "link-broadcast-test-link";
    nothrow @nogc:

        uint transmissions;

        ~this() {}

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
        }

        override void medium_tx(Packet* packet)
        {
            ++transmissions;
            packet_free(packet);
        }
    }

    Link link = Collection!Link().create("link-broadcast-test");
    assert(link && link.link_up);
    scope(exit) link.destroy();

    IPAddr local = IPAddr(192, 0, 2, 1);
    IPAddr source = IPAddr(192, 0, 2, 2);
    IPAddr other = IPAddr(192, 0, 2, 3);
    IPAddr unreachable = IPAddr(203, 0, 113, 1);
    IPAddress address = Collection!IPAddress().create("link-broadcast-test", ObjectFlags.none,
        NamedArgument("address", IPNetworkAddress(local, 24)),
        NamedArgument("interface", cast(BaseInterface)link));
    assert(address);
    scope(exit) address.destroy();

    IPStack stack;
    ubyte[6] mac = [2, 0, 0, 0, 0, 1];
    stack.neighbour_v4.learn(source, link, mac[]);
    stack.neighbour_v4.learn(other, link, mac[]);

    align(uint.sizeof) ubyte[28] data;
    StackPacket packet;

    uint sent(IPAddr destination, MACAddress link_destination)
    {
        data[] = 0;
        auto ip = cast(IPv4Header*)data.ptr;
        data[0] = 0x45;
        ip.total_length = nativeToBigEndian(ushort(data.length));
        ip.ttl = 64;
        ip.protocol = IPProtocol.icmp;
        ip.src = source.b;
        ip.dst = destination.b;
        ip.checksum = nativeToBigEndian(internet_checksum(data[0 .. 20]));
        data[20] = 8;
        storeBigEndian(cast(ushort*)&data[22], internet_checksum(data[20 .. $]));
        ref Ethernet eth = packet.init!Ethernet(data[]);
        eth.src = MACAddress(mac);
        eth.dst = link_destination;
        uint before = link.transmissions;
        stack.ingress_v4(&packet.packet, link);
        return link.transmissions - before;
    }

    static if (has!"ip_forward")
        assert(sent(other, link.mac) == 1);
    assert(sent(other, MACAddress.broadcast) == 0);
    assert(sent(unreachable, link.mac) == 1);
    assert(sent(unreachable, MACAddress.broadcast) == 0);
    assert(sent(local, MACAddress.broadcast) == 1);

    static if (has!"inet6")
    {
        import urt.mem : free;
        import protocol.ip : pseudo_header_checksum_v6;

        IPv6Addr local6 = IPv6Addr(0x2001, 0xdb8, 1, 0, 0, 0, 0, 1);
        IPv6Addr source6 = IPv6Addr(0x2001, 0xdb8, 1, 0, 0, 0, 0, 2);
        IPv6Addr other6 = IPv6Addr(0x2001, 0xdb8, 1, 0, 0, 0, 0, 3);
        IPv6Addr unreachable6 = IPv6Addr(0x2001, 0xdb8, 2, 0, 0, 0, 0, 1);
        IPv6Addr group = IPv6Addr(0xff02, 0, 0, 0, 0, 0, 0, 0x1234);
        IPv6Address address6 = Collection!IPv6Address().create("link-broadcast-test");
        assert(address6);
        scope(exit)
        {
            Collection!IPv6Address().remove(address6);
            free(address6);
        }
        address6.address = IPv6NetworkAddress(local6, 64);
        address6.iface = link;
        stack.neighbour_v6.learn(source6, link, mac[]);
        stack.neighbour_v6.learn(other6, link, mac[]);

        align(uint.sizeof) ubyte[IPv6Header.sizeof + 8] data6;

        uint sent6(IPv6Addr destination, MACAddress link_destination)
        {
            data6[] = 0;
            auto ip = cast(IPv6Header*)data6.ptr;
            ip.ver_tc_flow[0] = 0x60;
            storeBigEndian(cast(ushort*)ip.payload_length.ptr, ushort(8));
            ip.next_header = IPProtocol.icmp6;
            ip.hop_limit = 64;
            ip.src_addr = source6;
            ip.dst_addr = destination;
            data6[40] = Icmp6Type.echo_request;
            ushort pseudo = pseudo_header_checksum_v6(ip.src, ip.dst, 8, IPProtocol.icmp6);
            storeBigEndian(cast(ushort*)&data6[42], internet_checksum(data6[40 .. $], pseudo));
            ref Ethernet eth = packet.init!Ethernet(data6[]);
            eth.src = MACAddress(mac);
            eth.dst = link_destination;
            uint before = link.transmissions;
            stack.ingress_v6(&packet.packet, link);
            return link.transmissions - before;
        }

        static if (has!"ip_forward")
        {
            assert(sent6(other6, link.mac) == 1);
            assert(sent6(unreachable6, link.mac) == 1);
        }
        assert(sent6(other6, MACAddress.broadcast) == 0);
        assert(sent6(unreachable6, MACAddress.broadcast) == 0);
        assert(sent6(local6, MACAddress.broadcast) == 1);

        assert(sent6(group, ipv6_multicast_mac(group)) == 0);
        mld_join(stack, group, link);
        assert(sent6(group, ipv6_multicast_mac(group)) == 1);
        mld_leave(stack, group, link);
    }
}
