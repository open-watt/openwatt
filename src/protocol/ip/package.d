module protocol.ip;

version (ip_stack):

import urt.array;
import urt.endian;
import urt.hash;
import urt.inet;
import urt.log;
import urt.mem : alloc;
import urt.mem.pagepool;
import urt.mem.temp;
import urt.meta.nullable;
import urt.socket;
import urt.string;
import urt.time;
import urt.util : is_aligned;

import manager.base : BaseObject;
import manager.collection;
import manager.console;
import manager.console.session : Session;
import manager.features : has;
import manager.plugin;
import manager.reactor;
import manager : EventPriority, g_app;

import router.iface.endpoint : UdpHeader;

import protocol.ip.address;
import protocol.ip.pool;
import protocol.ip.route;
import protocol.ip.stack;
import protocol.ip.tcp_stream;

version (UseInternalIPStack)
{
    import protocol.ip.igmp;
    import protocol.ip.udp;
    import protocol.ip.tcp : TcpPcb, TcpState, TcpSendBufSize, tcp_assign_id, tcp_send_data, tcp_consume_data, tcp_close, free_pcb,
        native_tcp_connect = tcp_connect, native_tcp_listen = tcp_listen;

    public import protocol.ip.stack : IPStack;
}

import router.iface;
import router.iface.endpoint;
import router.iface.ethernet;
import router.stream : SendHandler, TxRequest, TxStatus, min_tx_request, pull_tx_page;

version(Windows)
{
    import urt.internal.sys.windows.winsock2 : AF_INET, sockaddr_in;
    import driver.windows.iphlpapi;
    import driver.windows.ethernet : WindowsPcapEthernet;
    version (wifi_sta)
    {
        import driver.windows.wifi : WindowsWifiRadio;
        import driver.windows.wifi_sta : WindowsWlan;
    }
}
else version (Posix)
    import urt.internal.os : IPPROTO_IP, IP_MULTICAST_IF, SOL_SOCKET, SO_BROADCAST, os_setsockopt = setsockopt;

nothrow @nogc:


// =============================================================================
// Known limitations / TODOs across the IP stack
//
// Each entry notes what's missing and where it bites. Tags:
//   [small/medium/large]   = implementation effort
//   (high/med/low value)   = perceived value to our actual deployments
// Without explicit qualification, high-value items belong to common WAN /
// real-world paths; low-value items mostly matter for niche scenarios or
// edge security postures we don't currently expose.
// =============================================================================
//
// TCP (protocol/ip/tcp.d)
//   - No congestion control. cwnd is effectively the peer's rwnd; on a lossy
//     or congested path we'll bury it and back off only via RTO. Reno is the
//     obvious next step. [medium] (high value on WAN, low on LAN-only)
//   - No fast retransmit / SACK / DSACK. One drop stalls for ~RTO until the
//     retransmit fires. SACK is the highest-leverage addition; without it
//     bulk transfers over lossy paths are very slow. [medium] (high)
//   - No window scaling / timestamps. Throughput on high-BDP paths is capped
//     at 64KB in flight regardless of bandwidth. PAWS protection absent, but
//     at our speeds wraparound isn't a real risk. [small each] (med)
//   - No Nagle. Bursty small-write apps emit many tiny segments. Delayed
//     ACK *is* implemented. [small] (low/med — depends on app patterns)
//   - No TCP keepalive. SO_KEEPALIVE is a no-op; long-idle dead peers aren't
//     detected. FIN_WAIT_2 timeout bounds half-closes but ESTABLISHED can
//     leak indefinitely. [small] (med — long-lived MQTT/Modbus links care)
//   - PMTUD is reactive only. We set DF and react to ICMP frag-needed, but
//     never re-probe upward (RFC 1191 §6.5) and have no blackhole detection
//     (RFC 4821 / PLPMTUD). Firewalls that swallow ICMP stall us with no
//     recovery -- common in real WAN paths. [medium] (high)
//   - ISS generation isn't cryptographic (RFC 6528). Spoofing risk on
//     untrusted networks. [small] (low for LAN, med for internet-facing)
//   - No challenge-ACK on suspect RST/SYN (RFC 5961). Off-path RST injection
//     can tear down connections. [small] (low — niche)
//   - No SYN cookies. Vulnerable to SYN flood DoS on internet-exposed ports.
//     [medium] (med if we expose listeners on the public internet)
//   - No TCP Fast Open (RFC 7413). Saves an RTT on reconnect; little use for
//     our typical long-lived flows. [medium] (low)
//   - No ECN (RFC 3168). Modern routers can mark instead of drop. Pairs with
//     congestion control. [small] (low without CC)
//   - No urgent pointer / URG flag handling. Practically dead protocol
//     feature. [small] (low)
//   - PCB lookup is O(N) linear over _pcbs. Fine at our scale; replace with
//     a 4-tuple hash if connection counts grow. [small] (low at IoT scale)
//
// UDP (protocol/ip/udp.d)
//   - Recv queue cap of 16 datagrams per socket; newest dropped on overflow.
//     Bursty receivers (DHCP server, mDNS responder) can lose packets. (med)
//   - No fragmentation; datagrams larger than path MTU are refused at
//     output. Needed for oversized DNS, DHCP option storms. (med)
//   - ICMP unreachables not propagated to the socket layer. Apps see no
//     fast-fail and wait for app-level timeout. (med)
//   - No "connected UDP" semantics: after connect() we still accept packets
//     from any peer rather than filtering. [small] (low)
//   - IGMPv2 only. IGMPv3 source filters are not represented by the socket API.
//
// ICMP (protocol/ip/icmp.d)
//   - frag_needed not generated when forwarding oversized DF=1 packets.
//     Router-role only; we're primarily end-host. [small] (low)
//   - ICMP redirect (type 5) ignored on receive. We don't act on routing
//     hints from upstream gateways. [small] (low)
//   - No ICMP rate counter exposed. We rate-limit silently; no way to see
//     drops in diagnostics. [small] (low)
//   - No router solicitation / advertisement processing. Static config only.
//     [small] (low — we use DHCP)
//
// Routing / forwarding
//   - No source-address selection per RFC 6724. We pick the first IPAddress
//     on the egress iface; bites on multi-addressed interfaces (e.g. a
//     primary plus secondary IP). (med)
//   - Per-egress metric / multipath: model allows it, lookup doesn't.
//     [medium] (low — single-uplink deployments)
//   - No policy routing (mark-based / src-based). [medium] (low)
//   - No per-interface forwarding toggle. We forward whenever a route says
//     so; can't disable forwarding on, say, a guest WiFi interface. [small]
//     (med if we deploy as a real router with isolation requirements)
//   - No NAT (SNAT/DNAT). Site-to-site / multi-tenant deployments require
//     it. Also relevant if the device is the home gateway. [large] (high if
//     we ever position as a gateway, otherwise low)
//
// Neighbour cache (protocol/ip/neighbour.d)
//   - Single-slot pending-packet queue per entry. On a cold ARP burst all
//     but the last queued packet is dropped. Aging + NUD probes ARE
//     implemented; resolution kicks off on first miss. [small] (low)
//   - No gratuitous ARP on address bind. Peers won't refresh stale caches
//     when we change or move our IP. [small] (med — IP roams between iface
//     are silent failures)
//   - No ARP probe / DAD (RFC 5227) before claiming an address. Silent
//     collisions possible. [small] (low)
//   - No proxy ARP. Can't transparently bridge L2 to a routed segment.
//     [small] (low — niche)
//   - No console "add static neighbour" command for diagnostics / pinning.
//     [small] (low)
//
// IPv6
//   - ingress_v6 is a stub: no header validation, no extension-header walk,
//     no reassembly, no route lookup, no output, no ND. [large] (high if
//     we ever ship to a v6-only network; low for current deployments)
//   - No DHCPv6 / SLAAC. [medium] (paired with above)
//   - No ICMPv6 (echo, ND, MLD). [medium]
//   - 6LoWPAN frame handler not registered (PacketType._6lowpan). [medium]
//     (only valuable if we get a 6LoWPAN driver on board)
//   - No privacy extensions (RFC 4941). [small] (low)
//
// Fragmentation
//   - v4 fragments dropped at ingress (no reassembly). Affects large
//     incoming UDP / fragmented ICMP. [medium] (med — DNS-over-UDP edge
//     cases bite here)
//   - Egress doesn't fragment; oversized datagrams dropped. TCP segments by
//     MSS so this only bites UDP/raw senders. [small] (low — apps can
//     work around with smaller writes)
//
// Sockets (protocol/ip/socket.d)
//   - DNS / get_address_info stubbed. Apps must use literal IPs.
//     (low — explicit choice; we resolve via /protocol/dns module instead)
//   - No SO_ERROR readback for non-blocking connect completion. Apps poll
//     PollEvents.write to detect connect. [small] (low — current apps cope)
//   - Most SocketOption values accepted but no-op (SO_KEEPALIVE, SO_LINGER,
//     TCP_NODELAY, IP_TTL, SO_REUSEADDR, etc). [small each] (low individually,
//     med cumulatively for portability of 3rd-party libs)
//   - No raw sockets. [small] (low)
//   - No async ICMP error delivery. TCP RST / UDP port-unreachable should
//     surface as ECONNREFUSED / EHOSTUNREACH on next read/write. [small]
//     (med)
//   - No IP_PKTINFO / IP_RECVDSTADDR. Apps that bind 0.0.0.0 can't tell
//     which local addr a packet arrived on. [small] (med — DHCP server,
//     multi-homed responders)
//   - No SO_BINDTODEVICE. Can't constrain a socket to a specific egress
//     interface. [small] (med — multi-uplink scenarios)
//   - No dual-stack v4-mapped-in-v6 sockets. (paired with v6 work)
//
// Bridging / VLAN
//   - IP stack and bridges share primary dispatch on a port; bind-time check
//     warns. No automatic rebind to bridge-as-iface flow. (med)
//   - No VLAN-aware IP binding (one IP per VLAN sub-iface). May already
//     work via /interface/vlan; verify before claiming a TODO.
//
// Stack-wide
//   - No loopback interface. Apps can't connect to themselves over IP
//     (127.0.0.1). [small] (med — many libs assume loopback exists)
//   - No IP options handling on receive (record-route, source routing).
//     We silently strip / ignore. [small] (low — modern internet drops
//     these anyway)
//   - No DSCP / TOS preservation across forward. Fields are zeroed on
//     egress. [small] (low — only matters with traffic shaping)
//   - No tunneling (IP-in-IP, GRE, VXLAN). [large] (low/med — site-to-site
//     would benefit but isn't on the deployment roadmap)
//
// Diagnostics / console
//   - tcp_print and neighbour_v4_print expose live state; routes/addresses
//     print via their Collections. Missing: socket-layer print, UDP PCB
//     print, per-PCB PMTU history, ICMP error counters, packet drop
//     counters by reason. [small each] (med — debugging without these is
//     guesswork)
//   - No traceroute. [small] (med)
//   - No flow logging hook. Firewall logs only by Verdict, not full path.
//     [small] (low)
//
// Performance / scale
//   - No zero-copy receive path; every ingress copies into a Packet. Fine
//     at IoT scale; revisit if we ever push gigabits. [large] (low)
//   - Linear route lookup. Fine for tens of routes; trie if hundreds.
//     [medium] (low at our scale)
//
// =============================================================================

enum IPProtocol : ubyte
{
    hopopt     = 0,     // v6 hop-by-hop options extension header
    icmp       = 1,
    igmp       = 2,
    tcp        = 6,
    udp        = 17,
    ipv6_route = 43,    // v6 routing extension header
    ipv6_frag  = 44,    // v6 fragment extension header
    icmp6      = 58,
    no_next    = 59,
    ipv6_opts  = 60,    // v6 destination options extension header
}

struct IPv4Header
{
nothrow @nogc:

    ubyte ver_ihl;  // upper nibble = version, lower = IHL (32-bit words)
    ubyte tos;
    ubyte[2] total_length;
    ubyte[2] ident;
    ubyte[2] flags_frag;
    ubyte ttl;
    IPProtocol protocol;
    ubyte[2] checksum;
    ubyte[4] src;
    ubyte[4] dst;

    ubyte version_() const pure
        => ver_ihl >> 4;
    ubyte ihl() const pure
        => ver_ihl & 0x0F;
}

// The DSCP of each PCP, by PCP value; the IPv4 TOS and IPv6 traffic class carry it shifted left 2.
immutable ubyte[8] pcp_dscp = [0, 8, 18, 24, 34, 46, 48, 56];

struct IPv6Header
{
nothrow @nogc:

    ubyte[4] ver_tc_flow;   // 4b version, 8b traffic class, 20b flow label
    ubyte[2] payload_length;
    IPProtocol next_header;
    ubyte hop_limit;
    ubyte[16] src;
    ubyte[16] dst;

    ubyte version_() const pure
        => ver_tc_flow[0] >> 4;

    IPv6Addr src_addr() const pure
        => load_ipv6_address(src.ptr);
    IPv6Addr dst_addr() const pure
        => load_ipv6_address(dst.ptr);

    void src_addr(IPv6Addr a) pure
        => store_ipv6_address(src.ptr, a);
    void dst_addr(IPv6Addr a) pure
        => store_ipv6_address(dst.ptr, a);
}
static assert(IPv6Header.sizeof == 40);

IPv6Addr load_ipv6_address(const(ubyte)* source) pure
{
    IPv6Addr address;
    foreach (i; 0 .. 8)
        address.s[i] = loadBigEndian(cast(const(ushort)*)source + i);
    return address;
}

void store_ipv6_address(ubyte* destination, IPv6Addr address) pure
{
    foreach (i; 0 .. 8)
        storeBigEndian(cast(ushort*)destination + i, address.s[i]);
}

// RFC 768: a zero checksum means the sender opted out, and 0xFFFF on the wire is a computed zero.
bool parse_udp4(const(ubyte)[] datagram, out const(IPv4Header)* ip, out ushort src_port, out ushort dst_port,
    out const(ubyte)[] payload, bool verified = false, bool header_verified = false)
{
    if (datagram.length < IPv4Header.sizeof + UdpHeader.sizeof)
        return false;

    const h = cast(const IPv4Header*)datagram.ptr;
    size_t hdr_len = h.ihl * 4;
    size_t total = bigEndianToNative!ushort(h.total_length);
    if (h.version_ != 4 || hdr_len < IPv4Header.sizeof || total < hdr_len + UdpHeader.sizeof || total > datagram.length)
        return false;
    if (h.protocol != IPProtocol.udp || (bigEndianToNative!ushort(h.flags_frag) & 0x3FFF) != 0)
        return false;
    if (!verified && !header_verified && internet_checksum(datagram[0 .. hdr_len]) != 0)
        return false;

    const(ubyte)[] segment = datagram[hdr_len .. total];
    ushort udp_len = bigEndianToNative!ushort(segment[4 .. 6][0 .. 2]);
    if (udp_len < UdpHeader.sizeof || udp_len > segment.length)
        return false;
    ushort checksum = bigEndianToNative!ushort(segment[6 .. 8][0 .. 2]);
    if (checksum != 0 && !verified && internet_checksum(segment[0 .. udp_len], pseudo_header_checksum_v4(IPAddr(h.src), IPAddr(h.dst), IPProtocol.udp, udp_len)) != 0)
        return false;

    ip = h;
    src_port = bigEndianToNative!ushort(segment[0 .. 2][0 .. 2]);
    dst_port = bigEndianToNative!ushort(segment[2 .. 4][0 .. 2]);
    payload = segment[UdpHeader.sizeof .. udp_len];
    return true;
}

ushort pseudo_header_checksum_v4(IPAddr src, IPAddr dst, ubyte protocol, ushort transport_length) pure
{
    align(8) ubyte[12] ph = void;
    ph[0..4]   = src.b;
    ph[4..8]   = dst.b;
    ph[8]      = 0;
    ph[9]      = protocol;
    storeBigEndian(cast(ushort*)(ph.ptr + 10), transport_length);
    return internet_checksum(ph[]);
}

ushort pseudo_header_checksum_v6(ref const(ubyte)[16] source, ref const(ubyte)[16] destination, uint length, IPProtocol protocol) pure
{
    align(uint.sizeof) ubyte[40] pseudo_header = void;
    debug assert(is_aligned!(uint.sizeof)(pseudo_header.ptr));
    pseudo_header[0 .. 16] = source[];
    pseudo_header[16 .. 32] = destination[];
    storeBigEndian(cast(uint*)(pseudo_header.ptr + 32), length);
    storeBigEndian(cast(uint*)(pseudo_header.ptr + 36), ubyte(protocol));
    return internet_checksum(pseudo_header[]);
}

MACAddress ipv6_multicast_mac(IPv6Addr address) pure
{
    MACAddress mac;
    mac.b[0] = 0x33;
    mac.b[1] = 0x33;
    mac.b[2] = cast(ubyte)(address.s[6] >> 8);
    mac.b[3] = cast(ubyte)address.s[6];
    mac.b[4] = cast(ubyte)(address.s[7] >> 8);
    mac.b[5] = cast(ubyte)address.s[7];
    return mac;
}

enum IPEvent : ubyte
{
    connected,      // active connect completed (TCP only)
    closed,         // peer closed the connection (graceful EOF)
    error,          // connection reset / fatal error
}

private static immutable ubyte[6] zero_mac;

alias TCPRecvHandler = void delegate(TCPConnection* conn, const(void)[] data, MonoTime rx_time) nothrow @nogc;
alias TCPEventHandler = void delegate(TCPConnection* conn, IPEvent event) nothrow @nogc;
alias TCPAcceptHandler = void delegate(TCPListener* listener, TCPConnection* conn, MonoTime rx_time) nothrow @nogc;

TCPConnection* tcp_connect(InetAddress remote, TCPRecvHandler on_recv, TCPEventHandler on_event = null, const(InetAddress)* local = null)
{
    version (UseInternalIPStack)
    {
        if (remote.family != AddressFamily.ipv4 && remote.family != AddressFamily.ether)
            return null;     // TODO: ipv6
        if (remote.family == AddressFamily.ether)
        {
            if (local && local.family == AddressFamily.ether && !local.addr_any)
            {
                EthernetStation station = find_ether_station(MACAddress(local._a.ether.addr));
                if (!station)
                    return null;
            }
        }

        TcpPcb* pcb = alloc!TcpPcb();
        tcp_assign_id(pcb);
        pcb.handle = TcpEndpointOwned;     // keep tcp_tick from auto-freeing it
        if (local && local.family == remote.family)
            pcb.local = *local;
        else if (remote.family == AddressFamily.ether)
            pcb.local = InetAddress(zero_mac, 0);
        else
            pcb.local = InetAddress(IPAddr.any, 0);
        if (pcb.local.port == 0)
            pcb.local.port = allocate_tcp_port();
        pcb.remote = remote;

        TCPConnection* c = alloc!TCPConnection();
        c._pcb = pcb;
        c._remote = remote;
        c._on_recv = on_recv;
        c._on_event = on_event;
        c._phase = TCPConnection.Phase.connecting;
        pcb.conn_owner = c;

        if (!native_tcp_connect(*_stack_ptr, pcb))
        {
            pcb.conn_owner = null;
            free_pcb(pcb);
            free(c);
            return null;
        }
        _tcp_conns ~= c;
        return c;
    }
    else version (Windows)
    {
        if (remote.family != AddressFamily.ipv4)
            return null;     // IOCP path is v4-only for now
        IOCP_SOCKET s = ws_socket(WSA_AF_INET, WSA_SOCK_STREAM, WSA_IPPROTO_TCP, null, 0, WSA_FLAG_OVERLAPPED);
        if (s == INVALID_SOCKET)
            return null;
        if (!g_app.reactor.associate(cast(HANDLE)s))
        {
            ws_closesocket(s);
            return null;
        }
        TCPConnection* c = register_tcp_conn(s, remote);
        c._on_recv = on_recv;
        c._on_event = on_event;
        if (!c.start_connect())
        {
            unregister_tcp_conn(c);
            ws_closesocket(s);
            free(c);
            return null;
        }
        return c;
    }
    else
    {
        AddressFamily af = remote.family;
        if (af != AddressFamily.ipv4 && af != AddressFamily.ipv6)
            return null;

        Socket s;
        if (create_socket(af, SocketType.stream, Protocol.tcp, s).failed)
            return null;
        s.set_socket_option(SocketOption.non_blocking, true);

        if (local && (local.family == AddressFamily.ipv4 || local.family == AddressFamily.ipv6))
        {
            if (s.bind(*local).failed)
            {
                s.close();
                return null;
            }
        }

        Result r = s.connect(remote);
        if (r.failed && r.socket_result != SocketResult.would_block)
        {
            s.close();
            return null;
        }

        TCPConnection* c = register_tcp_conn(s, remote);
        c._on_recv = on_recv;
        c._on_event = on_event;
        if (!g_app.reactor.watch_fd(s.handle, true, &c.on_ready))   // write-ready = connect completion
        {
            unregister_tcp_conn(c);
            s.close();
            free(c);
            return null;
        }
        c._watched = true;
        return c;
    }
}

TCPListener* tcp_listen(InetAddress local, TCPAcceptHandler on_accept)
{
    version (UseInternalIPStack)
    {
        if (local.family != AddressFamily.ipv4 && local.family != AddressFamily.ether)
            return null;     // TODO: ipv6
        if (local.family == AddressFamily.ether)
        {
            if (!local.addr_any)
            {
                EthernetStation station = find_ether_station(MACAddress(local._a.ether.addr));
                if (!station)
                    return null;
            }
        }

        TcpPcb* pcb = alloc!TcpPcb();
        tcp_assign_id(pcb);
        pcb.handle = TcpEndpointOwned;
        pcb.local = local;
        if (pcb.local.port == 0)
            pcb.local.port = allocate_tcp_port();

        TCPListener* l = alloc!TCPListener();
        l._lpcb = pcb;
        l._local = pcb.local;
        l._on_accept = on_accept;
        pcb.listen_owner = l;
        native_tcp_listen(pcb);     // sets state=listen, registers
        _tcp_listeners ~= l;
        return l;
    }
    else version (Windows)
    {
        if (local.family != AddressFamily.ipv4)
            return null;     // IOCP path is v4-only for now
        IOCP_SOCKET s = ws_socket(WSA_AF_INET, WSA_SOCK_STREAM, WSA_IPPROTO_TCP, null, 0, WSA_FLAG_OVERLAPPED);
        if (s == INVALID_SOCKET)
            return null;
        int yes = 1;
        ws_setsockopt(s, SOL_SOCKET_, SO_REUSEADDR_, &yes, cast(int)yes.sizeof);
        sockaddr_in la = to_sockaddr_in(local);
        if (ws_bind(s, &la, cast(int)sockaddr_in.sizeof) != 0 || ws_listen(s, 128) != 0)
        {
            ws_closesocket(s);
            return null;
        }
        TCPListener* l = alloc!TCPListener();
        l._handle = s;
        l._local = local;
        l._on_accept = on_accept;
        if (!g_app.reactor.associate(cast(HANDLE)s) || !l.post_accept())
        {
            ws_closesocket(s);
            free(l);
            return null;
        }
        _tcp_listeners ~= l;
        return l;
    }
    else
    {
        AddressFamily af = local.family;
        if (af != AddressFamily.ipv4 && af != AddressFamily.ipv6)
            return null;

        Socket s;
        if (create_socket(af, SocketType.stream, Protocol.tcp, s).failed)
            return null;
        s.set_socket_option(SocketOption.non_blocking, true);
        s.set_socket_option(SocketOption.reuse_address, true);

        if (s.bind(local).failed || s.listen().failed)
        {
            s.close();
            return null;
        }

        TCPListener* l = alloc!TCPListener();
        l._socket = s;
        l._local = local;
        l._on_accept = on_accept;
        if (!g_app.reactor.watch_fd(s.handle, false, &l.on_ready))
        {
            s.close();
            free(l);
            return null;
        }
        l._watched = true;
        _tcp_listeners ~= l;
        return l;
    }
}

TCPListener* tcp_listen(ushort port, TCPAcceptHandler on_accept)
    => tcp_listen(InetAddress(IPAddr.any, port), on_accept);

struct TCPConnection
{
nothrow @nogc:

    InetAddress remote() const pure
        => _remote;

    bool connected() const pure
        => _phase == Phase.open;

    // interface this connection's route egresses through; null when the OS owns the socket and the
    // route is opaque to us
    inout(BaseInterface) egress_iface() inout pure
    {
        version (UseInternalIPStack)
            return _pcb ? _pcb.route_egress : null;
        else
            return null;
    }

    size_t tx_request() const pure
    {
        if (_phase != Phase.open)
            return 0;
        version (UseInternalIPStack)
            enum size_t ceiling = TcpSendBufSize;
        else
            enum size_t ceiling = max_tx_refill;
        version (UseInternalIPStack)
            size_t queued = _tx_held + (_pcb ? _pcb.send_buf.length : 0);
        else
            size_t queued = _tx_held;
        return queued < ceiling / 2 ? ceiling - queued : 0;
    }

    // without a handler the connection stops reading, and what is unread holds the peer's window
    void recv_handler(TCPRecvHandler handler)
    {
        _on_recv = handler;
        version (UseInternalIPStack)
        {
            if (handler && _pcb && _pcb.recv_buf.length != 0)
                queue_service();
        }
        else version (Windows)
        {
            if (handler && _recv.held && !_recv.delivering && !_closing)
            {
                _recv.delivering = true;
                ++_outstanding;
                g_app.schedule(getTime(), &deliver_held);
            }
        }
        else
        {
            if (_watched && _phase == Phase.open)
                g_app.reactor.modify_fd(_socket.handle, _want_write, handler !is null);
        }
    }

    void event_handler(TCPEventHandler handler)
    {
        _on_event = handler;
    }

    void tx_handler(SendHandler handler)
    {
        _outgoing = handler;
        service_tx();
    }

    void release_tx_handler(SendHandler handler)
    {
        if (_outgoing is handler)
            _outgoing = null;
    }

    bool send_page(Page* page)
    {
        if (_phase != Phase.open || !page || page.length == 0)
            return false;

        bool empty = _tx_head is null;
        page.next = null;
        if (_tx_tail)
            _tx_tail.next = page;
        else
            _tx_head = page;
        _tx_tail = page;
        _tx_bytes += page.length;
        _tx_held += page.capacity;
        version (UseInternalIPStack)
        {
            if (empty)
                queue_service();
        }
        else static if (use_iocp)
        {
            if (!_send_count && !post_send())
                fail(IPEvent.error);
        }
        else
        {
            if (empty)
                want_write(true);
        }
        return true;
    }

    version (UseInternalIPStack)
    {
        InetAddress local()
            => _pcb ? _pcb.local : InetAddress();

        // The native stack has no keepalive / Nagle yet; record intent only.
        void enable_keepalive(bool enable, Duration idle = seconds(10), Duration interval = seconds(1), int count = 10)
        {
            _keepalive = enable;
            _keep_idle = idle;
            _keep_interval = interval;
            _keep_count = count;
            _keepalive_set = true;
        }

        void set_no_delay(bool enable)
        {
            _no_delay = enable;
            _no_delay_set = true;
        }

        void close()
        {
            if (_closing)
                return;
            if (_pcb)
            {
                _pcb.conn_owner = null;
                _pcb.handle = 0;     // detach: tcp_tick frees the pcb once it's fully closed
                tcp_close(*_stack_ptr, _pcb);
                if (_pcb.state == TcpState.closed)
                    free_pcb(_pcb);
                _pcb = null;
            }
            _phase = Phase.dead;
            _closing = true;
            drop_tx_handler();
            clear_tx();
        }
    }
    else version (Windows)
    {
        InetAddress local()
            => InetAddress();   // TODO: getsockname

        void enable_keepalive(bool enable, Duration idle = seconds(10), Duration interval = seconds(1), int count = 10)
        {
            _keepalive = enable;
            _keep_idle = idle;
            _keep_interval = interval;
            _keep_count = count;
            _keepalive_set = true;
        }

        void set_no_delay(bool enable)
        {
            _no_delay = enable;
            _no_delay_set = true;
        }

        void close()
        {
            if (_closing)
                return;
            _closing = true;
            _on_recv = null;
            _on_event = null;
            _phase = Phase.dead;
            drop_tx_handler();
            if (_handle != INVALID_SOCKET)
            {
                CancelIoEx(cast(HANDLE)_handle, null);
                ws_closesocket(_handle);
                _handle = INVALID_SOCKET;
            }
            clear_tx();
            // freed by the pump sweep once the cancelled ops' completions drain
        }
    }
    else
    {
        InetAddress local()
        {
            InetAddress a;
            if (_socket)
                _socket.get_socket_name(a);
            return a;
        }

        void enable_keepalive(bool enable, Duration idle = seconds(10), Duration interval = seconds(1), int count = 10)
        {
            _keepalive = enable;
            _keep_idle = idle;
            _keep_interval = interval;
            _keep_count = count;
            _keepalive_set = true;
            if (_phase == Phase.open)
                set_keepalive(_socket, enable, idle, interval, count);
        }

        void set_no_delay(bool enable)
        {
            _no_delay = enable;
            _no_delay_set = true;
            if (_phase == Phase.open)
                _socket.set_socket_option(SocketOption.tcp_no_delay, enable);
        }

        void close()
        {
            if (_closing)
                return;
            _closing = true;
            _phase = Phase.dead;
            drop_tx_handler();
            detach_watch();
            if (_socket)
            {
                _socket.close();
                _socket = null;
            }
            clear_tx();
            // freed by the pump sweep
        }
    }

private:
    version (UseInternalIPStack)
        enum use_iocp = false;
    else version (Windows)
        enum use_iocp = true;
    else
        enum use_iocp = false;

    enum Phase : ubyte { connecting, open, dead }
    enum size_t max_tx_refill = 16 * 1024;
    enum ubyte max_gather = 16;     // queued pages one send hands the OS

    Phase _phase;
    bool _closing;
    bool _keepalive;
    bool _keepalive_set;
    bool _no_delay;
    bool _no_delay_set;
    int _keep_count;
    Duration _keep_idle;
    Duration _keep_interval;
    InetAddress _remote;
    TCPRecvHandler _on_recv;
    TCPEventHandler _on_event;
    Page* _tx_head;
    Page* _tx_tail;
    ushort _tx_sent;    // into _tx_head, which may be shared and is never written
    size_t _tx_bytes;
    size_t _tx_held;    // the memory those pages occupy, which the watermark bounds
    SendHandler _outgoing;
    PageWaiter _tx_waiter;
    bool _servicing_tx;
    bool _tx_continuing;

    void drop_tx_handler()
    {
        _outgoing = null;
        page_unwait(&_tx_waiter);
        if (_tx_continuing)
        {
            _tx_continuing = false;
            g_app.cancel(&resume_tx);
            static if (use_iocp)
                --_outstanding;
        }
    }

    // one turn per pass: the next runs behind that pass's I/O, events and timers, and invitations wait for it
    void continue_tx()
    {
        _tx_continuing = true;
        static if (use_iocp)
            ++_outstanding;
        g_app.schedule(getTime(), &resume_tx);
    }

    void resume_tx(MonoTime)
    {
        _tx_continuing = false;
        static if (use_iocp)
            --_outstanding;
        if (!_closing)
            service_tx();
    }

    void fail(IPEvent ev)
    {
        if (_phase == Phase.dead)
            return;
        _phase = Phase.dead;
        drop_tx_handler();
        clear_tx();
        TCPEventHandler handler = _on_event;
        _on_recv = null;
        _on_event = null;
        if (handler)
            handler(&this, ev);
    }

    void consume_tx(size_t bytes)
    {
        while (bytes != 0)
        {
            Page* page = _tx_head;
            size_t remaining = page.length - _tx_sent;
            size_t consumed = bytes < remaining ? bytes : remaining;
            _tx_sent += cast(ushort)consumed;
            _tx_bytes -= consumed;
            bytes -= consumed;
            if (_tx_sent == page.length)
            {
                _tx_head = page.next;
                if (!_tx_head)
                    _tx_tail = null;
                _tx_sent = 0;
                _tx_held -= page.capacity;
                page_free(page);
            }
        }
    }

    void clear_tx()
    {
        Page* keep;
        static if (use_iocp)
        {
            foreach (_; 0 .. _send_count)
                keep = keep ? keep.next : _tx_head;
        }
        Page* page = keep ? keep.next : _tx_head;
        size_t sent = keep ? 0 : _tx_sent;
        if (keep)
            keep.next = null;
        else
        {
            _tx_head = null;
            _tx_sent = 0;
        }
        _tx_tail = keep;
        while (page)
        {
            Page* next = page.next;
            _tx_bytes -= page.length - sent;
            _tx_held -= page.capacity;
            sent = 0;
            page_free(page);
            page = next;
        }
    }

    void service_tx()
    {
        if (_servicing_tx || _tx_continuing || _phase != Phase.open)
            return;
        _servicing_tx = true;
        scope (exit) _servicing_tx = false;

        // pulled pages are flushed in the same pass until the producer runs dry, the transport
        // stops accepting, or the turn is spent; a spent turn resumes on the next loop pass
        MonoTime deadline = getTime() + tx_slice;
        bool yield = false;
        for (;;)
        {
            while (_outgoing && !yield)
            {
                size_t room = tx_request();
                TxRequest req = TxRequest(room < max_tx_page ? room : max_tx_page, deadline);
                if (req.bytes < min_tx_request)
                    break;
                uint generation = page_free_generation();
                TxStatus status;
                Page* page = pull_tx_page(_outgoing, req, status);
                if (page && (page.length == 0 || !send_page(page)))
                {
                    page_free(page);
                    _outgoing = null;
                    break;
                }
                if (status == TxStatus.starved)
                {
                    _tx_waiter.wake = &service_tx;
                    if (page_wait(&_tx_waiter, generation))
                        break;
                }
                yield = status == TxStatus.yield || getTime() >= deadline;
            }

            static if (use_iocp)
                break;
            else
            {
                if (!_tx_head)
                    break;
                size_t queued = _tx_bytes;
                flush_tx();
                if (_phase != Phase.open || _tx_bytes == queued)
                    break;
                if (yield || getTime() >= deadline)
                {
                    yield = true;
                    break;
                }
            }
        }

        // a spent turn resumes on the next loop pass
        version (UseInternalIPStack)
        {
            if (yield && _phase == Phase.open)
                continue_tx();
        }
        else static if (use_iocp)
        {
            if (yield && !_send_count && _phase == Phase.open)
                continue_tx();
        }
        else
        {
            if (_phase == Phase.open)
                want_write(yield || _tx_head !is null);
        }
    }

    version (UseInternalIPStack)
    {
        TcpPcb* _pcb;
        bool _service_pending;

        bool reclaimable() const
            => !_service_pending;

        void pump()
        {
            if (_closing || _pcb is null)
                return;
            final switch (_phase)
            {
                case Phase.connecting:
                    if (_pcb.state == TcpState.established)
                        mark_connected();
                    else if (_pcb.error_event || _pcb.state == TcpState.closed)
                        fail(IPEvent.error);
                    break;
                case Phase.open:
                    if (_pcb.error_event || _pcb.state == TcpState.closed)
                        fail(IPEvent.error);
                    else
                    {
                        drain_rx();
                        if (_closing || _pcb is null)
                            break;
                        if (_pcb.fin_seen && _pcb.recv_buf.length == 0)
                            fail(IPEvent.closed);
                        else
                        {
                            flush_tx();
                            service_tx();
                        }
                    }
                    break;
                case Phase.dead:
                    break;
            }
        }

        void mark_connected()
        {
            _phase = Phase.open;
            _remote = _pcb.remote;
            if (_on_event)
                _on_event(&this, IPEvent.connected);
            service_tx();
        }

        package(protocol.ip) void queue_service()
        {
            if (_service_pending || _closing || g_app is null)
                return;
            _service_pending = true;
            if (!g_app.post_event(&service_event, getTime(), EventPriority.control))
                _service_pending = false;
        }

        void service_event(MonoTime)
        {
            _service_pending = false;
            pump();
        }

        void drain_rx()
        {
            if (_pcb is null || _pcb.recv_buf.length == 0 || _on_recv is null)
                return;

            TcpPcb* pcb = _pcb;
            size_t bytes = pcb.recv_buf.length;
            MonoTime rx_time = pcb.recv_time;
            _on_recv(&this, pcb.recv_buf[0 .. bytes], rx_time);
            if (_pcb is pcb)
                tcp_consume_data(*_stack_ptr, pcb, bytes);
        }

        void flush_tx()
        {
            if (_pcb is null)
                return;
            while (_tx_head)
            {
                const(ubyte)[] data = cast(const(ubyte)[])_tx_head.data[_tx_sent .. $];
                size_t n = tcp_send_data(*_stack_ptr, _pcb, data);
                if (n == 0)
                    break;     // send buffer full; drained on a later pump
                consume_tx(n);
            }
        }
    }
    else version (Windows)
    {
        struct RecvOp { IoOp io; uint held; bool delivering; ubyte[16 * 1024] buf; }   // held: completed bytes awaiting a handler

        IOCP_SOCKET _handle = INVALID_SOCKET;
        int  _outstanding;   // overlapped ops in flight; freed by the pump sweep once they drain
        IoOp _send_op;
        ubyte _send_count;   // pages at the head of the queue the OS reads until the send completes
        IoOp _connect_op;
        RecvOp _recv;

        void pump() {}       // completion-driven; nothing to flush here

        bool reclaimable() const
            => _outstanding == 0;

        bool start_connect()
        {
            if (g_connect_ex is null)
                return false;
            sockaddr_in local_;     // ConnectEx requires an already-bound socket
            local_.sin_family = cast(short)WSA_AF_INET;
            ws_bind(_handle, &local_, cast(int)sockaddr_in.sizeof);

            sockaddr_in ra = to_sockaddr_in(_remote);
            _connect_op.ov = OVERLAPPED.init;
            _connect_op.on_complete = &connect_complete;
            uint sent;
            ++_outstanding;
            if (!g_connect_ex(_handle, &ra, cast(int)sockaddr_in.sizeof, null, 0, &sent, &_connect_op.ov) && ws_lasterror() != WSA_IO_PENDING)
            {
                --_outstanding;
                return false;
            }
            return true;
        }

        void connect_complete(IoOp*, bool ok, uint, uint)
        {
            --_outstanding;
            if (_closing)
                return;
            if (!ok)
            {
                fail(IPEvent.error);
                return;
            }
            ws_setsockopt(_handle, SOL_SOCKET_, SO_UPDATE_CONNECT_CONTEXT, null, 0);
            _phase = Phase.open;
            if (_on_event)
                _on_event(&this, IPEvent.connected);
            if (!_closing)
            {
                service_tx();
                post_recv();
            }
        }

        bool post_recv()
        {
            _recv.io.ov = OVERLAPPED.init;
            _recv.io.on_complete = &recv_complete;
            WSABUF wb = WSABUF(cast(uint)_recv.buf.length, _recv.buf.ptr);
            uint flags, recvd;
            ++_outstanding;
            if (WSARecv(_handle, &wb, 1, &recvd, &flags, &_recv.io.ov, null) != 0 && ws_lasterror() != WSA_IO_PENDING)
            {
                --_outstanding;
                fail(IPEvent.error);
                return false;
            }
            return true;
        }

        bool post_send()
        {
            WSABUF[max_gather] bufs = void;
            ubyte n;
            size_t skip = _tx_sent;
            for (Page* page = _tx_head; page && n < bufs.length; page = page.next, skip = 0)
                bufs[n++] = WSABUF(cast(uint)(page.length - skip), cast(ubyte*)page.data.ptr + skip);
            _send_op.ov = OVERLAPPED.init;
            _send_op.on_complete = &send_complete;
            uint sent;
            ++_outstanding;
            if (WSASend(_handle, bufs.ptr, n, &sent, 0, &_send_op.ov, null) != 0 && ws_lasterror() != WSA_IO_PENDING)
            {
                --_outstanding;
                return false;
            }
            _send_count = n;
            return true;
        }

        void recv_complete(IoOp*, bool ok, uint bytes, uint)
        {
            --_outstanding;
            if (_closing)
                return;
            if (!ok)
            {
                fail(IPEvent.error);
                return;
            }
            if (bytes == 0)
            {
                fail(IPEvent.closed);
                return;
            }
            if (!_on_recv)
            {
                _recv.held = bytes;
                return;
            }
            _on_recv(&this, _recv.buf[0 .. bytes], getTime());
            if (!_closing && !post_recv())
                fail(IPEvent.error);
        }

        // counted as an op in flight, so the connection is not reclaimed under it
        void deliver_held(MonoTime)
        {
            --_outstanding;
            _recv.delivering = false;
            if (_closing || _phase != Phase.open || !_on_recv)
                return;
            uint held = _recv.held;
            _recv.held = 0;
            _on_recv(&this, _recv.buf[0 .. held], getTime());
            if (!_closing && !post_recv())
                fail(IPEvent.error);
        }

        void send_complete(IoOp*, bool ok, uint bytes, uint)
        {
            --_outstanding;
            _send_count = 0;
            if (_closing || _phase != Phase.open)
                return clear_tx();
            if (!ok || bytes == 0)
                return fail(IPEvent.error);
            consume_tx(bytes);
            if (_tx_head && !post_send())
                return fail(IPEvent.error);
            service_tx();
        }
    }
    else
    {
        Socket _socket;
        bool _watched;
        bool _want_write;

        void pump() {}

        bool reclaimable() const
            => true;

        void detach_watch()
        {
            if (_watched)
            {
                g_app.unwatch_io(_socket.handle);
                _watched = false;
            }
        }

        void want_write(bool enable)
        {
            _want_write = enable;
            if (_watched)
                g_app.reactor.modify_fd(_socket.handle, enable, _on_recv !is null);
        }

        void on_ready(IoReady ready)
        {
            if (_closing)
                return;
            if (_phase == Phase.connecting)
            {
                if (ready & IoReady.error)
                {
                    detach_watch();
                    fail(IPEvent.error);
                    return;
                }
                if (ready & IoReady.writable)
                {
                    _phase = Phase.open;
                    want_write(false);
                    _socket.get_peer_name(_remote);
                    if (_keepalive_set)
                        set_keepalive(_socket, _keepalive, _keep_idle, _keep_interval, _keep_count);
                    if (_no_delay_set)
                        _socket.set_socket_option(SocketOption.tcp_no_delay, _no_delay);
                    if (_on_event)
                        _on_event(&this, IPEvent.connected);
                    service_tx();
                }
                return;
            }
            if (ready & IoReady.error)
            {
                detach_watch();
                fail(IPEvent.error);
                return;
            }
            if (ready & IoReady.readable)
                drain_rx();
            if (_closing || _phase != Phase.open)
                return;
            if (ready & IoReady.writable)
            {
                flush_tx();
                if (_closing || _phase != Phase.open)
                    return;
                want_write(_tx_head !is null);
                service_tx();
            }
        }

        void drain_rx()
        {
            ubyte[4096] buf = void;
            while (!_closing && _phase == Phase.open && _on_recv)
            {
                size_t got;
                Result r = _socket.recv(buf[], MsgFlags.none, &got);
                if (r.failed)
                {
                    if (r.socket_result == SocketResult.would_block)
                        return;
                    // a genuine peer close (FIN) arrives as a failed ConnectionClosedResult
                    detach_watch();
                    fail(IPEvent.closed);
                    return;
                }
                if (got == 0)
                    return;     // would-block reported as success+0
                _on_recv(&this, buf[0 .. got], getTime());
            }
        }

        void flush_tx()
        {
            while (_tx_head)
            {
                const(void)[][max_gather] parts = void;
                size_t n, skip = _tx_sent;
                for (Page* page = _tx_head; page && n < parts.length; page = page.next, skip = 0)
                    parts[n++] = page.data[skip .. $];
                size_t sent;
                Result r = _socket.send(MsgFlags.none, &sent, parts[0 .. n]);
                if (r.failed && r.socket_result != SocketResult.would_block)
                {
                    detach_watch();
                    fail(IPEvent.error);
                    return;
                }
                if (sent == 0)
                    return;
                consume_tx(sent);
            }
        }
    }
}


struct TCPListener
{
nothrow @nogc:
    ushort port() const pure
        => port_of(_local);

    version (UseInternalIPStack)
    {
        void close()
        {
            if (_closing)
                return;
            if (_lpcb)
            {
                _lpcb.listen_owner = null;
                _lpcb.handle = 0;
                tcp_close(*_stack_ptr, _lpcb);     // RSTs unaccepted children, frees the listen pcb
                if (_lpcb.state == TcpState.closed)
                    free_pcb(_lpcb);
                _lpcb = null;
            }
            _closing = true;
        }
    }
    else version (Windows)
    {
        void close()
        {
            if (_closing)
                return;
            _closing = true;
            if (_handle != INVALID_SOCKET)
            {
                CancelIoEx(cast(HANDLE)_handle, null);
                ws_closesocket(_handle);
                _handle = INVALID_SOCKET;
            }
        }
    }
    else
    {
        void close()
        {
            if (_closing)
                return;
            _closing = true;
            if (_watched)
            {
                g_app.unwatch_io(_socket.handle);
                _watched = false;
            }
            if (_socket)
            {
                _socket.close();
                _socket = null;
            }
        }
    }

private:
    bool _closing;
    InetAddress _local;
    TCPAcceptHandler _on_accept;

    version (UseInternalIPStack)
    {
        TcpPcb* _lpcb;

        bool reclaimable() const
            => true;

        package(protocol.ip) void on_child(TcpPcb* child, MonoTime rx_time)
        {
            child.handle = TcpEndpointOwned;
            TCPConnection* c = register_tcp_conn_pcb(child);
            if (_on_accept)
                _on_accept(&this, c, rx_time);
            else
                c.close();
        }
    }
    else version (Windows)
    {
        struct AcceptOp
        {
            IoOp io;
            IOCP_SOCKET child = INVALID_SOCKET;
            ubyte[(sockaddr_in.sizeof + 16) * 2] addrs;
        }

        IOCP_SOCKET _handle = INVALID_SOCKET;
        int  _outstanding;
        AcceptOp _accept;

        bool reclaimable() const
            => _outstanding == 0;

        bool post_accept()
        {
            if (_closing || g_accept_ex is null)
                return false;
            IOCP_SOCKET child = ws_socket(WSA_AF_INET, WSA_SOCK_STREAM, WSA_IPPROTO_TCP, null, 0, WSA_FLAG_OVERLAPPED);
            if (child == INVALID_SOCKET)
                return false;
            enum uint addr_len = cast(uint)sockaddr_in.sizeof + 16;
            _accept.io.ov = OVERLAPPED.init;
            _accept.io.on_complete = &accept_complete;
            _accept.child = child;
            uint received;
            ++_outstanding;
            if (!g_accept_ex(_handle, child, _accept.addrs.ptr, 0, addr_len, addr_len, &received, &_accept.io.ov) && ws_lasterror() != WSA_IO_PENDING)
            {
                --_outstanding;
                ws_closesocket(child);
                _accept.child = INVALID_SOCKET;
                return false;
            }
            return true;
        }

        void accept_complete(IoOp*, bool ok, uint, uint)
        {
            --_outstanding;
            IOCP_SOCKET child = _accept.child;
            _accept.child = INVALID_SOCKET;
            if (_closing)
            {
                if (child != INVALID_SOCKET)
                    ws_closesocket(child);
                return;
            }
            if (!ok)
            {
                if (child != INVALID_SOCKET)
                    ws_closesocket(child);
                post_accept();
                return;
            }
            ws_setsockopt(child, SOL_SOCKET_, SO_UPDATE_ACCEPT_CONTEXT, cast(void*)&_handle, cast(int)IOCP_SOCKET.sizeof);
            sockaddr_in ra;
            int ralen = cast(int)sockaddr_in.sizeof;
            ws_getpeername(child, &ra, &ralen);
            if (!g_app.reactor.associate(cast(HANDLE)child))
            {
                ws_closesocket(child);
                post_accept();
                return;
            }
            TCPConnection* c = register_tcp_conn(child, from_sockaddr_in(ra));
            c._phase = TCPConnection.Phase.open;
            if (!c.post_recv())
            {
                c.close();
                post_accept();
                return;
            }
            if (_on_accept)
                _on_accept(&this, c, getTime());
            else
                c.close();
            if (!post_accept() && _on_accept)
                _on_accept(&this, null, getTime());
        }
    }
    else
    {
        Socket _socket;
        bool _watched;

        bool reclaimable() const
            => true;

        void on_ready(IoReady ready)
        {
            if (_closing)
                return;
            if (ready & IoReady.error)
            {
                if (_watched)
                {
                    g_app.unwatch_io(_socket.handle);
                    _watched = false;
                }
                if (_on_accept)
                    _on_accept(&this, null, getTime());
                return;
            }
            if ((ready & IoReady.readable) == 0)
                return;
            foreach (_; 0 .. 16)
            {
                Socket child;
                InetAddress remote;
                Result r = _socket.accept(child, &remote);
                if (r.failed)
                    return;     // would-block or transient
                child.set_socket_option(SocketOption.non_blocking, true);

                TCPConnection* c = register_tcp_conn(child, remote);
                c._phase = TCPConnection.Phase.open;
                // watch before on_accept so a close() from the handler is ordered after
                if (!g_app.reactor.watch_fd(child.handle, false, &c.on_ready))
                {
                    c.close();
                    continue;
                }
                c._watched = true;
                if (_on_accept)
                    _on_accept(&this, c, getTime());
                else
                    c.close();
            }
        }
    }
}


bool link_send_zone(uint bound, uint outbound, bool pinned, bool zone_joined, ref uint zone) pure
{
    if (bound)
    {
        if (zone && zone != bound)
            return false;
        zone = bound;
        return true;
    }
    if (!zone)
        zone = outbound;
    if (pinned)
        return zone && zone == outbound;
    return !outbound || zone == outbound || zone_joined;
}

struct Membership6
{
    IPv6Addr group;
    uint scope_;
    uint index;     // the interface may lose this index before the group is left
}

struct IPUDPState
{
nothrow @nogc:
    bool open(UDPEndpoint* owner, const(InetAddress)* local, const(InetAddress)* remote)
    {
        AddressFamily family = local ? local.family : remote ? remote.family : AddressFamily.ipv4;
        if (family != AddressFamily.ipv4 && family != AddressFamily.ipv6)
            return false;
        if ((local && local.family != family) || (remote && remote.family != family))
            return false;
        InetAddress any = family == AddressFamily.ipv4 ? InetAddress(IPAddr.any, 0) : InetAddress(IPv6Addr.any, 0);

        version (UseInternalIPStack)
        {
            static if (!has!"inet6")
            {
                if (family == AddressFamily.ipv6)
                    return false;
            }
            UdpPcb* pcb = alloc!UdpPcb();
            pcb.family = family;
            if (!udp_bind(pcb, local ? *local : any) || (remote && !udp_connect(pcb, *remote)))
            {
                free(pcb);
                return false;
            }
            _owner = owner;
            pcb.owner = &this;
            _pcb = pcb;
            udp_register(pcb);
            return true;
        }
        else version (Windows)
        {
            bool v6 = family == AddressFamily.ipv6;
            Socket datagram;
            if (create_socket(family, SocketType.datagram, Protocol.udp, datagram).failed)
                return false;
            IOCP_SOCKET socket = datagram.handle;
            int yes = 1;
            bool configured = g_recv_msg !is null;
            if (v6)
                configured = configured && ws_setsockopt(socket, WSA_IPPROTO_IPV6, WSA_IPV6_V6ONLY, &yes, int.sizeof) == 0 && ws_setsockopt(socket, WSA_IPPROTO_IPV6, WSA_IPV6_PKTINFO, &yes, int.sizeof) == 0;
            else
                configured = configured && ws_setsockopt(socket, WSA_IPPROTO_IP, WSA_IP_PKTINFO, &yes, int.sizeof) == 0;
            SockAddrBuf address;
            int length = configured ? to_sockaddr(local ? *local : any, address) : 0;
            if (length == 0 || ws_bind(socket, &address, length) != 0)
            {
                ws_closesocket(socket);
                return false;
            }
            if (remote)
            {
                SockAddrBuf peer;
                int peer_length = to_sockaddr(*remote, peer);
                if (peer_length == 0 || ws_connect(socket, &peer, peer_length) != 0)
                {
                    ws_closesocket(socket);
                    return false;
                }
            }
            SockAddrBuf bound;
            int bound_length = SockAddrBuf.sizeof;
            if (ws_getsockname(socket, &bound, &bound_length) != 0)
            {
                ws_closesocket(socket);
                return false;
            }
            _owner = owner;
            _handle = socket;
            _family = family;
            _local = from_sockaddr(bound);
            if (!g_app.reactor.associate(cast(HANDLE)socket) || !post_recv())
            {
                ws_closesocket(socket);
                _handle = INVALID_SOCKET;
                return false;
            }
            return true;
        }
        else
        {
            Socket socket;
            if (create_socket(family, SocketType.datagram, Protocol.udp, socket).failed)
                return false;
            socket.set_socket_option(SocketOption.non_blocking, true);
            version (linux)
            {
                SocketOption receive_info = family == AddressFamily.ipv6 ? SocketOption.ipv6_pktinfo : SocketOption.ip_pktinfo;
                if (socket.set_socket_option(receive_info, true).failed)
                {
                    socket.close();
                    return false;
                }
            }
            if (family == AddressFamily.ipv6)
            {
                enum int IPPROTO_IPV6_ = 41;
                version (linux)
                    enum int IPV6_V6ONLY_ = 26;
                else
                    enum int IPV6_V6ONLY_ = 27;
                int yes = 1;
                if (os_setsockopt(socket.handle, IPPROTO_IPV6_, IPV6_V6ONLY_, &yes, cast(uint)yes.sizeof) != 0)
                {
                    socket.close();
                    return false;
                }
            }
            if (socket.bind(local ? *local : any).failed || (remote && socket.connect(*remote).failed) || socket.get_socket_name(_local).failed)
            {
                socket.close();
                return false;
            }

            _owner = owner;
            _socket = socket;
            if (!g_app.reactor.watch_fd(socket.handle, false, &on_ready))
            {
                socket.close();
                _socket = null;
                return false;
            }
            _watched = true;
            return true;
        }
    }

    InetAddress local_address()
    {
        version (UseInternalIPStack)
            return _pcb ? udp_local(_pcb) : InetAddress();
        else
            return _local;
    }

    BaseInterface egress_iface(InetAddress remote)
    {
        version (UseInternalIPStack)
        {
            if (_stack_ptr && remote.family == AddressFamily.ipv4)
            {
                RouteResult route = _stack_ptr.route_lookup_v4_dst(v4_addr(remote));
                if (route.kind == RouteResult.Kind.forward)
                    return route.out_iface;
            }
            static if (has!"inet6")
            {
                if (_stack_ptr && remote.family == AddressFamily.ipv6)
                {
                    BaseInterface hint;
                    if (!udp_send_link(_pcb, remote._a.ipv6.scope_id, hint))
                        return null;
                    RouteResult6 route = _stack_ptr.route_lookup_v6_dst(remote._a.ipv6.addr, hint);
                    if (route.kind == RouteResult6.Kind.forward)
                        return route.out_iface;
                }
            }
        }
        return null;
    }

    bool join(IPAddr group, IPAddr interface_ = IPAddr.any)
    {
        if (!group.is_multicast)
            return false;
        version (UseInternalIPStack)
            return udp_join(*_stack_ptr, _pcb, group, interface_);
        else version (Windows)
        {
            IPv4Membership membership = IPv4Membership(group.address, interface_.address);
            if (ws_setsockopt(_handle, WSA_IPPROTO_IP, WSA_IP_MULTICAST_IF, &interface_.address, cast(int)interface_.address.sizeof) != 0)
                return false;
            if (ws_setsockopt(_handle, WSA_IPPROTO_IP, WSA_IP_ADD_MEMBERSHIP, &membership, cast(int)membership.sizeof) != 0)
                return false;
            return true;
        }
        else
        {
            MulticastGroup membership = MulticastGroup(group, interface_);
            if (os_setsockopt(_socket.handle, IPPROTO_IP, IP_MULTICAST_IF, &interface_.address, cast(uint)interface_.address.sizeof) != 0)
                return false;
            if (_socket.set_socket_option(SocketOption.multicast, membership).failed)
                return false;
            return true;
        }
    }

    static if (has!"inet6")
    {
        bool join(IPv6Addr group, BaseInterface iface)
        {
            if (!group.is_multicast || !iface)
                return false;
            version (UseInternalIPStack)
                return udp_join6(*_stack_ptr, _pcb, group, iface);
            else
                return add_membership(group, iface);
        }

        void leave(IPv6Addr group, BaseInterface iface)
        {
            if (!iface)
                return;
            version (UseInternalIPStack)
                udp_leave6(*_stack_ptr, _pcb, group, iface);
            else
                drop_membership(group, iface.scope_id);
        }

        // Pins the link for link-scoped and multicast sends.
        bool outbound_interface(BaseInterface iface)
        {
            version (UseInternalIPStack)
                return udp_pin6(_pcb, iface);
            else
            {
                if (!iface || (bound_scope6 && iface.scope_id != bound_scope6) || !select_link(iface))
                    return false;
                _pinned6 = true;
                return true;
            }
        }
    }

    bool outbound_interface(IPAddr interface_)
    {
        if (interface_ == IPAddr.any)
            return false;
        version (UseInternalIPStack)
        {
            if (!interface_for_address(interface_))
                return false;
            _pcb.outbound_interface = interface_;
            return true;
        }
        else
        {
            uint address = interface_.address;
            version (Windows)
                return ws_setsockopt(_handle, WSA_IPPROTO_IP, WSA_IP_MULTICAST_IF, &address, cast(int)address.sizeof) == 0;
            else
                return os_setsockopt(_socket.handle, IPPROTO_IP, IP_MULTICAST_IF, &address, cast(uint)address.sizeof) == 0;
        }
    }

    bool enable_broadcast()
    {
        version (UseInternalIPStack)
            return true;
        else version (Windows)
        {
            int yes = 1;
            return ws_setsockopt(_handle, SOL_SOCKET_, SO_BROADCAST_, &yes, cast(int)yes.sizeof) == 0;
        }
        else
        {
            int yes = 1;
            return os_setsockopt(_socket.handle, SOL_SOCKET, SO_BROADCAST, &yes, cast(uint)yes.sizeof) == 0;
        }
    }

    ptrdiff_t sendto(scope const(void)[] data, InetAddress dst, PCP pcp)
    {
        version (UseInternalIPStack)
            return udp_send(*_stack_ptr, _pcb, dst, cast(const(ubyte)[])data, pcp) ? data.length : 0;
        else version (Windows)
        {
            if (_handle == INVALID_SOCKET || data.length == 0)
                return 0;
            SockAddrBuf to;
            int length = with_zone(dst) && aim_multicast(dst) ? to_sockaddr(dst, to) : 0;
            if (length == 0)
                return 0;
            int sent = ws_sendto(_handle, data.ptr, cast(int)data.length, 0, &to, length);
            return sent > 0 ? sent : 0;
        }
        else
        {
            size_t sent;
            if (!with_zone(dst) || _socket.sendto(&dst, &sent, data).failed)
                return 0;
            return sent;
        }
    }

    static if (has!"inet6")
    {
        ptrdiff_t sendto(scope const(void)[] data, InetAddress dst, BaseInterface link, PCP pcp)
        {
            version (UseInternalIPStack)
                return udp_send_on(*_stack_ptr, _pcb, dst, link, cast(const(ubyte)[])data, pcp) ? data.length : 0;
            else
            {
                uint zone = link.scope_id;
                if ((dst._a.ipv6.scope_id && dst._a.ipv6.scope_id != zone) || !link_send_zone(bound_scope6, _scope6, _pinned6, joined_scope6(zone), zone))
                    return 0;
                if (dst._a.ipv6.addr.is_link_scoped)
                {
                    dst._a.ipv6.scope_id = zone;
                    return sendto(data, dst, pcp);
                }
                uint index;
                if (dst._a.ipv6.addr.is_multicast || !inet_scope_to_native(AddressFamily.ipv6, zone, index) || !route_unicast(index))
                    return 0;
                scope (exit)
                    route_unicast(0);
                return sendto(data, dst, pcp);
            }
        }

        void forget_interface(BaseInterface iface)
        {
            version (UseInternalIPStack) {} else
            {
                uint zone = iface.scope_id;
                for (size_t i = 0; i < _groups6.length; )
                {
                    if (_groups6[i].scope_ != zone)
                    {
                        ++i;
                        continue;
                    }
                    membership_op(false, _groups6[i].group, _groups6[i].index, zone);
                    _groups6.remove(i);
                }
                if (_scope6 != zone)
                    return;
                if (_pinned6)
                    _scope6 = 0;
                else
                    select_next_link();
            }
        }
    }

    void close()
    {
        _closing = true;
        version (UseInternalIPStack)
        {
            if (_pcb)
                _pcb.owner = null;
        }
        else version (Windows)
        {
            if (_handle != INVALID_SOCKET)
            {
                CancelIoEx(cast(HANDLE)_handle, null);
                ws_closesocket(_handle);
                _handle = INVALID_SOCKET;
            }
        }
        else
        {
            if (_watched)
            {
                g_app.unwatch_io(_socket.handle);
                _watched = false;
            }
            if (_socket)
            {
                _socket.close();
                _socket = null;
            }
        }
    }

    bool reclaimable() const
        => backend_reclaimable();

    void release()
        => backend_release();

private:
    bool _closing;
    UDPEndpoint* _owner;

    version (UseInternalIPStack)
    {
        UdpPcb* _pcb;

        bool backend_reclaimable() const
            => true;

        void backend_release()
        {
            if (_pcb)
            {
                udp_close(*_stack_ptr, _pcb);
                _pcb = null;
            }
        }

        package(protocol.ip) void deliver(ref InetAddress src, ref InetAddress dst, BaseInterface ingress, const(ubyte)[] data, MonoTime rx_time)
        {
            UDPReceiveInfo info;
            info.source = src;
            info.destination = dst;
            info.rx_time = rx_time;
            info.ingress = ingress;
            udp_deliver(_owner, data, info);
        }
    }
    else
    {
        InetAddress _local;
        uint _scope6;
        bool _pinned6;
        Array!Membership6 _groups6;

        bool with_zone(ref InetAddress dst)
        {
            if (dst.family != AddressFamily.ipv6 || !dst._a.ipv6.addr.is_link_scoped)
                return true;
            uint zone = dst._a.ipv6.scope_id;
            if (!link_send_zone(bound_scope6, _scope6, _pinned6, joined_scope6(zone), zone))
                return false;
            dst._a.ipv6.scope_id = zone;
            return true;
        }

        uint bound_scope6() const
            => _local.family == AddressFamily.ipv6 && _local._a.ipv6.addr.is_link_scoped ? _local._a.ipv6.scope_id : 0;

        bool joined_scope6(uint zone) const
        {
            foreach (ref m; _groups6[])
                if (m.scope_ == zone)
                    return true;
            return false;
        }

        void release_memberships()
        {
            Array!Membership6 released = _groups6.move;
        }

        static if (has!"inet6")
        {
            bool select_link(BaseInterface iface)
            {
                version (Windows)
                {
                    uint index = cast(uint)iface.kernel_ifindex6;
                    if (index == 0 || !set_multicast_index(index))
                        return false;
                }
                else
                {
                    if (!_socket || _socket.set_socket_option(SocketOption.multicast_interface6, cast(int)iface.scope_id).failed)
                        return false;
                }
                _scope6 = iface.scope_id;
                return true;
            }

            bool add_membership(IPv6Addr group, BaseInterface iface)
            {
                uint index;
                version (Windows)
                    index = cast(uint)iface.kernel_ifindex6;
                else
                    inet_scope_to_native(AddressFamily.ipv6, iface.scope_id, index);
                if (index == 0)
                    return false;
                foreach (ref m; _groups6[])
                {
                    if (m.group != group || m.scope_ != iface.scope_id)
                        continue;
                    if (m.index == index)
                        return true;
                    drop_membership(group, iface.scope_id);
                    break;
                }
                if (!membership_op(true, group, index, iface.scope_id))
                    return false;
                if (!_scope6 && !_pinned6 && !bound_scope6 && !select_link(iface))
                {
                    membership_op(false, group, index, iface.scope_id);
                    return false;
                }
                _groups6 ~= Membership6(group, iface.scope_id, index);
                return true;
            }

            void drop_membership(IPv6Addr group, uint zone)
            {
                foreach (i, ref m; _groups6[])
                {
                    if (m.group != group || m.scope_ != zone)
                        continue;
                    membership_op(false, group, m.index, zone);
                    _groups6.remove(i);
                    break;
                }
                if (!_pinned6 && _scope6 == zone && !joined_scope6(zone))
                    select_next_link();
            }

            void select_next_link()
            {
                _scope6 = 0;
                foreach (ref m; _groups6[])
                    if (BaseInterface next = interface_for_scope(m.scope_))
                        if (select_link(next))
                            break;
            }

            bool route_unicast(uint index)
            {
                version (Windows)
                {
                    enum int WSA_IPV6_UNICAST_IF = 31;
                    return ws_setsockopt(_handle, WSA_IPPROTO_IPV6, WSA_IPV6_UNICAST_IF, &index, cast(int)index.sizeof) == 0;
                }
                else version (linux)
                {
                    enum int IPPROTO_IPV6_ = 41, IPV6_UNICAST_IF_ = 76;
                    ubyte[4] value = nativeToBigEndian(index);
                    return os_setsockopt(_socket.handle, IPPROTO_IPV6_, IPV6_UNICAST_IF_, value.ptr, cast(uint)value.sizeof) == 0;
                }
                else
                    return false;
            }

            bool membership_op(bool add, IPv6Addr group, uint index, uint zone)
            {
                version (Windows)
                {
                    enum int WSA_IPV6_DROP_MEMBERSHIP = 13;
                    IPv6Membership membership;
                    store_ipv6_address(membership.group.ptr, group);
                    membership.interface_index = index;
                    return _handle != INVALID_SOCKET && ws_setsockopt(_handle, WSA_IPPROTO_IPV6, add ? WSA_IPV6_ADD_MEMBERSHIP : WSA_IPV6_DROP_MEMBERSHIP, &membership, cast(int)membership.sizeof) == 0;
                }
                else
                {
                    if (!_socket)
                        return false;
                    if (add)
                        return _socket.set_socket_option(SocketOption.multicast6, MulticastGroup6(group, zone)).succeeded;
                    enum int IPPROTO_IPV6_ = 41;
                    version (linux)
                        enum int IPV6_LEAVE_GROUP_ = 21;
                    else
                        enum int IPV6_LEAVE_GROUP_ = 13;
                    static struct Request
                    {
                        ubyte[16] group;
                        uint index;
                    }
                    Request request;
                    store_ipv6_address(request.group.ptr, group);
                    request.index = index;
                    return os_setsockopt(_socket.handle, IPPROTO_IPV6_, IPV6_LEAVE_GROUP_, &request, cast(uint)request.sizeof) == 0;
                }
            }
        }
    }

    version (UseInternalIPStack) {}
    else version (Windows)
    {
        struct RecvFromOp
        {
            IoOp io;
            SockAddrBuf from;
            WSABUF buffer;
            WSAMSG message;
            ubyte[64] control;
            ubyte[64 * 1024] buf;
        }

        IOCP_SOCKET _handle = INVALID_SOCKET;
        AddressFamily _family;
        int  _outstanding;
        RecvFromOp _recv;

        uint _multicast_index;

        void backend_release()
            => release_memberships();

        bool backend_reclaimable() const
            => _outstanding == 0;

        bool aim_multicast(ref const InetAddress dst)
        {
            if (!_multicast_index || dst.family != AddressFamily.ipv6 || !dst._a.ipv6.addr.is_multicast)
                return true;
            // Winsock refuses a multicast send whose zone is not the socket's multicast interface.
            uint zone = dst._a.ipv6.scope_id ? dst._a.ipv6.scope_id : _scope6;
            uint index;
            return inet_scope_to_native(AddressFamily.ipv6, zone, index) && set_multicast_index(index);
        }

        bool set_multicast_index(uint index)
        {
            if (index == _multicast_index)
                return true;
            if (_handle == INVALID_SOCKET || ws_setsockopt(_handle, WSA_IPPROTO_IPV6, WSA_IPV6_MULTICAST_IF, &index, cast(int)index.sizeof) != 0)
                return false;
            _multicast_index = index;
            return true;
        }

        bool post_recv()
        {
            _recv.io.ov = OVERLAPPED.init;
            _recv.io.on_complete = &recv_complete;
            _recv.buffer = WSABUF(uint(_recv.buf.length), _recv.buf.ptr);
            _recv.message.name = &_recv.from;
            _recv.message.namelen = SockAddrBuf.sizeof;
            _recv.message.lpBuffers = &_recv.buffer;
            _recv.message.dwBufferCount = 1;
            _recv.message.Control = WSABUF(uint(_recv.control.length), _recv.control.ptr);
            _recv.message.dwFlags = 0;
            uint recvd;
            ++_outstanding;
            if (g_recv_msg(_handle, &_recv.message, &recvd, &_recv.io.ov, null) != 0 && ws_lasterror() != WSA_IO_PENDING)
            {
                --_outstanding;
                return false;
            }
            return true;
        }

        void recv_complete(IoOp*, bool ok, uint bytes, uint)
        {
            --_outstanding;
            if (_closing)
                return;
            if (ok && bytes > 0)
            {
                uint interface_index;
                InetAddress destination = _local;
                if (_recv.message.Control.len >= control_data_offset)
                {
                    WSACMSGHDR* header = cast(WSACMSGHDR*)_recv.message.Control.buf;
                    ubyte* payload = _recv.message.Control.buf + control_data_offset;
                    if (_family == AddressFamily.ipv4)
                    {
                        if (header.length >= control_data_offset + IN_PKTINFO.sizeof && header.level == WSA_IPPROTO_IP && header.type == WSA_IP_PKTINFO)
                        {
                            IN_PKTINFO* packet_info = cast(IN_PKTINFO*)payload;
                            destination._a.ipv4.addr.address = packet_info.address;
                            interface_index = packet_info.interface_index;
                        }
                    }
                    else if (header.length >= control_data_offset + IN6_PKTINFO.sizeof && header.level == WSA_IPPROTO_IPV6 && header.type == WSA_IPV6_PKTINFO)
                    {
                        IN6_PKTINFO* packet_info = cast(IN6_PKTINFO*)payload;
                        interface_index = packet_info.interface_index;
                        IPv6Addr address = load_ipv6_address(packet_info.address.ptr);
                        destination = InetAddress(address, _local.port, 0, address.is_link_scoped ? inet_scope_from_native(AddressFamily.ipv6, interface_index) : 0);
                    }
                }
                UDPReceiveInfo info;
                info.source = from_sockaddr(_recv.from);
                info.destination = destination;
                info.rx_time = getTime();
                info.ingress = interface_for_kernel_index(_family, int(interface_index));
                udp_deliver(_owner, _recv.buf[0 .. bytes], info);
            }
            if (!_closing)
                post_recv();    // transient errors / empty datagrams: keep the socket armed
        }
    }
    else
    {
        Socket _socket;
        bool _watched;

        void backend_release()
            => release_memberships();

        bool backend_reclaimable() const
            => true;

        void on_ready(IoReady ready)
        {
            if (_closing)
                return;
            while (!_closing)
            {
                size_t got;
                InetAddress from;
                InetAddress destination = _local;
                uint scope_id;
                version (linux)
                    Result r = _socket.recvfrom(_udp_scratch[], MsgFlags.none, &from, &got, &destination, &scope_id);
                else
                    Result r = _socket.recvfrom(_udp_scratch[], MsgFlags.none, &from, &got);
                if (r.failed || got == 0)
                    return;     // would-block, or a transient error udp just shrugs off
                if (destination.family == AddressFamily.unspecified)
                    destination = _local;
                else
                    destination.port = _local.port;
                UDPReceiveInfo info;
                info.source = from;
                info.destination = destination;
                info.rx_time = getTime();
                version (linux)
                    info.ingress = interface_for_scope(scope_id);
                else if (destination.family == AddressFamily.ipv4)
                    info.ingress = interface_for_address(v4_addr(destination));
                udp_deliver(_owner, _udp_scratch[0 .. got], info);
            }
        }
    }
}


struct IPModule
{
    mixin DeclareStaticModule!"protocol.ip";
    static __gshared IPModule module_state;
nothrow @nogc:

    version (UseInternalIPStack)
    static if (has!"ipv6_ra")
    ref IPStack stack() return
        => _stack;

    void pre_init()
    {
        version (UseInternalIPStack)
        {
            import protocol.ip.socket : install_socket_backend;
            install_socket_backend(&_stack);
            _stack_ptr = &_stack;
        }
    }

    void init()
    {
        g_app.console.register_collection!IPAddress();
        g_app.console.register_collection!IPPool();
        g_app.console.register_collection!IPRoute();
        static if (has!"inet6")
        {
            g_app.console.register_collection!IPv6Address();
            g_app.console.register_collection!IPv6Pool();
            g_app.console.register_collection!IPv6Route();
        }
        g_app.console.register_collection!TCPStream();
        g_app.console.register_collection!TCPServer();
        register_object_lifecycle_handler(&object_lifecycle);

        version (KernelMirror)
        {
            import protocol.ip.linux_mirror : mirror_init;
            mirror_init();
        }

        version (UseInternalIPStack)
        {
            static if (has!"ipv6_ra")
            {
                import protocol.ip.ra : RAService;
                g_app.console.register_collection!RAService();
            }

            _stack.init_resolvers();

            register_frame_handler(PacketType.ethernet, &_stack.on_packet);
            // TODO: register additional frame handlers when other L3 carriers land
            //       (PacketType._6lowpan, ppp/IPCP frame type, raw_ip tunnels).

            set_ether_tcp_input(&ether_tcp_input);

            import protocol.ip.tcp : tcp_print;
            g_app.console.register_command!(tcp_print, "print")("/protocol/ip/tcp", &this);
            g_app.console.register_command!(neighbour_v4_print, "print")("/protocol/ip/neighbour", &this);
            static if (has!"inet6")
                g_app.console.register_command!(neighbour_v6_print, "print")("/protocol/ip/neighbour6", &this);
        }
        else version (Windows)
            load_socket_extensions();
    }

    void deinit()
    {
        unregister_object_lifecycle_handler(&object_lifecycle);
        version (UseInternalIPStack)
        {
            set_ether_tcp_input(null);
            unregister_frame_handler(PacketType.ethernet);
        }
        else
        {
            // close whatever the owners left behind; the pump sweep won't run again, so free
            // what's immediately reclaimable and let cancelled in-flight ops leak at exit
            foreach (c; _tcp_conns[])
                c.close();
            foreach (l; _tcp_listeners[])
                l.close();
            pump_ip_endpoints();
        }
    }

    void object_lifecycle(BaseObject object, ObjectLifecycleEvent event)
    {
        import manager.base : dyn_cast;

        if (event != ObjectLifecycleEvent.destroyed)
            return;
        BaseInterface iface = dyn_cast!BaseInterface(object);
        if (!iface)
            return;
        version (UseInternalIPStack)
            _stack.forget_interface(iface);
        static if (has!"inet6")
        {
            version (UseInternalIPStack)
                udp_forget_interface(iface);
            else
                udp_endpoints_forget(iface);
        }
    }

    version (UseInternalIPStack)
    CommandState neighbour_v4_print(Session session)
    {
        import router.iface.mac : MACAddress;
        import manager.console.table : print_table, Table;
        import urt.mem.temp : tconcat;

        auto entries = _stack.neighbour_v4_cache.entries;
        if (entries.length == 0)
        {
            session.write_line("No IPv4 neighbour entries");
            return null;
        }

        Table t;
        t.add_column("ip");
        t.add_column("mac");
        t.add_column("state");
        t.add_column("rtry", Table.TextAlign.right);
        t.add_column("iface");

        foreach (ref e; entries)
        {
            MACAddress mac;
            if (e.link_addr_len >= 6)
                mac.b[] = e.link_addr[0 .. 6];

            t.add_row();
            t.cell(tconcat(e.ip));
            t.cell(tconcat(mac));
            t.cell(tconcat(e.state));
            t.cell(tconcat(e.retry_count));
            t.cell(e.iface ? e.iface.name[] : "");
        }

        return print_table(session, t);
    }

    version (UseInternalIPStack)
    static if (has!"inet6")
    CommandState neighbour_v6_print(Session session)
    {
        import urt.mem.temp : tconcat;
        import manager.console.table : print_table, Table;
        import router.iface.mac : MACAddress;

        auto entries = _stack.neighbour_v6_cache.entries;
        if (entries.length == 0)
        {
            session.write_line("No IPv6 neighbour entries");
            return null;
        }

        Table t;
        t.add_column("ip");
        t.add_column("mac");
        t.add_column("state");
        t.add_column("rtry", Table.TextAlign.right);
        t.add_column("iface");

        foreach (ref e; entries)
        {
            MACAddress mac;
            if (e.link_addr_len >= 6)
                mac.b[] = e.link_addr[0 .. 6];

            t.add_row();
            t.cell(tconcat(e.ip));
            t.cell(tconcat(mac));
            t.cell(tconcat(e.state));
            t.cell(tconcat(e.retry_count));
            t.cell(e.iface ? e.iface.name[] : "");
        }

        return print_table(session, t);
    }

    version (UseInternalIPStack)
    {
        PingState ping(Session session, InetAddress address, Nullable!uint count, BaseInterface iface = null)
        {
            if (address.addr_any)
            {
                session.write_line("ping requires a destination address");
                return null;
            }
            if (address.family == AddressFamily.ipv6)
            {
                static if (!has!"inet6")
                {
                    session.write_line("IPv6 is unavailable in this build");
                    return null;
                }
                if ((address._a.ipv6.addr.is_link_local || address._a.ipv6.addr.is_multicast) && !iface)
                {
                    session.write_line("scoped destinations need iface=<interface>");
                    return null;
                }
            }
            else if ((address._a.ipv4.addr.is_multicast || address._a.ipv4.addr == IPAddr.broadcast) && !iface)
            {
                session.write_line("group destinations need iface=<interface>");
                return null;
            }
            return alloc!PingState(&_stack, session, address, count ? count.value : 4, iface);
        }

        static class PingState : CommandState
        {
            import manager.base : ActiveObject, ObjectRef, StateSignal;
        nothrow @nogc:

            CommandCompletionState state = CommandCompletionState.in_progress;

            this(IPStack* stack, Session session, InetAddress dst, uint count, BaseInterface iface)
            {
                super(session, null);
                this.stack = stack;
                this.dst = dst;
                this.iface = iface;
                this.count = count ? count : 1;
                if (iface)
                {
                    if (!iface.running)
                    {
                        request_cancel();
                        return;
                    }
                    iface.subscribe(&iface_state_change);
                    subscribed = true;
                }
            }

            ~this()
            {
                cancel_round();
                release_interface();
            }

            override CommandCompletionState update()
            {
                if (state == CommandCompletionState.cancel_requested)
                {
                    cancel_round();
                    state = CommandCompletionState.cancelled;
                    return state;
                }
                if (state != CommandCompletionState.in_progress)
                    return state;
                if (!sent || getTime() - last_send >= 1.seconds)
                {
                    cancel_round();
                    if (sent >= count)
                    {
                        if (dst.family == AddressFamily.ipv4)
                            session.write(dst._a.ipv4.addr);
                        else static if (has!"inet6")
                            session.write(dst._a.ipv6.addr, zone());
                        session.write_line(": ", replies, " replies for ", sent, " requests");
                        state = CommandCompletionState.finished;
                    }
                    else
                        send_round();
                }
                return state;
            }

            override void request_cancel()
            {
                if (state == CommandCompletionState.in_progress)
                {
                    cancel_round();
                    release_interface();
                    state = CommandCompletionState.cancel_requested;
                }
            }

        private:
            IPStack* stack;
            InetAddress dst;
            ObjectRef!BaseInterface iface;
            MonoTime last_send;
            uint count;
            uint sent;
            uint replies;
            ushort seq;
            bool subscribed;

            const(char)[] zone()
            {
                static if (has!"inet6")
                    if (dst.family == AddressFamily.ipv6 && dst._a.ipv6.scope_id)
                        return tconcat('%', iface.name);
                return null;
            }

            void cancel_round()
            {
                if (dst.family == AddressFamily.ipv4)
                {
                    import protocol.ip.icmp : icmp_echo_cancel;
                    icmp_echo_cancel(seq);
                }
                else static if (has!"inet6")
                {
                    import protocol.ip.icmp6 : icmp6_echo_cancel;
                    icmp6_echo_cancel(seq);
                }
                seq = 0;
            }

            void release_interface()
            {
                if (subscribed)
                {
                    if (auto i = iface.get)
                        i.unsubscribe(&iface_state_change);
                    subscribed = false;
                }
            }

            void iface_state_change(ActiveObject, StateSignal signal)
            {
                if (signal == StateSignal.offline || signal == StateSignal.destroyed)
                    request_cancel();
            }

            void send_round()
            {
                if (subscribed && iface is null)
                {
                    request_cancel();
                    return;
                }
                ++sent;
                last_send = getTime();
                if (dst.family == AddressFamily.ipv4)
                {
                    import protocol.ip.icmp : icmp_echo_send;
                    seq = icmp_echo_send(*stack, dst._a.ipv4.addr, iface, &on_reply!IPAddr, &on_error_v4);
                }
                else static if (has!"inet6")
                {
                    import protocol.ip.icmp6 : icmp6_echo_send;
                    seq = icmp6_echo_send(*stack, dst._a.ipv6.addr, iface, &on_reply!IPv6Addr, &on_error_v6);
                }
                if (seq == 0)
                    session.write_line("no source address or route for ", dst);
            }

            void on_reply(Addr)(Addr from, Duration rtt)
            {
                ++replies;
                session.write_line("reply from ", from, zone(), ": time=", rtt);
            }

            void on_error_v4(IPAddr from, ubyte type, ubyte code, uint data)
            {
                import protocol.ip.icmp : IcmpType, IcmpDestUnreachableCode;
                switch (type)
                {
                    case IcmpType.dest_unreachable:
                        if (code == IcmpDestUnreachableCode.frag_needed)
                            session.write_line("fragmentation needed from ", from, ": mtu=", data & 0xffff);
                        else
                            session.write_line("destination unreachable from ", from, ": code=", code);
                        break;
                    case IcmpType.time_exceeded: session.write_line("time exceeded from ", from, ": code=", code); break;
                    case IcmpType.parameter_problem: session.write_line("parameter problem from ", from, ": code=", code, " pointer=", data >> 24); break;
                    default: break;
                }
            }

            static if (has!"inet6")
            void on_error_v6(IPv6Addr from, ubyte type, ubyte code, uint data)
            {
                import protocol.ip.icmp6 : Icmp6Type;
                switch (type)
                {
                    case Icmp6Type.dest_unreachable: session.write_line("destination unreachable from ", from, ": code=", code); break;
                    case Icmp6Type.packet_too_big: session.write_line("packet too big from ", from, ": mtu=", data); break;
                    case Icmp6Type.time_exceeded: session.write_line("time exceeded from ", from, ": code=", code); break;
                    case Icmp6Type.parameter_problem: session.write_line("parameter problem from ", from, ": code=", code, " pointer=", data); break;
                    default: session.write_line("ICMPv6 error from ", from, ": type=", type, " code=", code); break;
                }
            }
        }

        version (Tiny) {} else
        static if (has!"inet6")
        unittest
        {
            import manager.base : CID, ObjectFlags;
            import manager.console.session : StringSession;
            import manager.expression : NamedArgument;
            import protocol.ip.icmp : icmp_input, pending4 = test_pending_count;
            import protocol.ip.icmp6 : icmp6_input, pending6 = test_pending_count;
            import router.iface.packet : Packet, StackPacket, RawFrame, packet_free;
            import urt.mem : free;
            import urt.mem.temp : tconcat;
            import urt.variant : Variant;

            static class Link : EthernetStation
            {
                enum type_name = "ping-group-link";
            nothrow @nogc:
                uint sent;
                align(4) ubyte[60] v4;
                align(4) ubyte[80] v6;
                ~this() {}
                this(CID id, ObjectFlags flags = ObjectFlags.none)
                {
                    super(collection_type_info!Link, id, flags);
                    _state = State.running;
                    set_l2mtu(1500);
                }
                override void medium_tx(Packet* packet)
                {
                    auto data = cast(const(ubyte)[])packet.data;
                    if (data.length == 60)
                        v4[] = data;
                    else if (data.length == 80)
                        v6[] = data;
                    ++sent;
                    packet_free(packet);
                }
            }
            auto link = Collection!Link().create("ping-dual");
            auto local = IPAddr(192, 0, 2, 1), peer = IPAddr(192, 0, 2, 2);
            auto local6 = IPv6AddrLit!"fe80::1", peer6 = IPv6AddrLit!"fe80::2";
            auto a = Collection!IPAddress().create("ping-group-v4", ObjectFlags.none,
                NamedArgument("address", IPNetworkAddress(local, 24)), NamedArgument("interface", cast(BaseInterface)link));
            auto b = Collection!IPv6Address().create("ping-group-v6", ObjectFlags.none,
                NamedArgument("address", IPv6NetworkAddress(local6, 64)), NamedArgument("interface", cast(BaseInterface)link));
            auto route = Collection!IPRoute().create("ping-group-route", ObjectFlags.none,
                NamedArgument("destination", IPNetworkAddress(peer, 32)),
                NamedArgument("out-interface", cast(BaseInterface)link));
            auto stack = &IPModule.module_state._stack;
            scope(exit)
            {
                stack.forget_interface(link);
                route.destroy();
                b.destroy();
                a.destroy();
                link.destroy();
            }
            ubyte[6] mac = [2, 0, 0, 0, 0, 2];
            assert(link.running && a && b && route);
            assert(stack.route_lookup_v4_dst(peer).out_iface is link);
            stack.neighbour_v4_cache.learn(peer, link, mac[]);
            stack.neighbour_v6_cache.learn(peer6, link, mac[]);
            InterfaceModule router;
            auto console = alloc!Console(null, StringLit!"test.ping-group");
            scope(exit) free(console);
            console.register_command!(InterfaceModule.ping, "ping")("/", &router);
            console.register_command!(InterfaceModule.ping_peer, "ping-peer")("/", &router);
            auto session = console.createSession!StringSession();
            scope(exit)
            {
                console.destroy_session(session);
                Collection!Session().update_all();
            }
            Variant result;
            enum prefix = "/ping iface=ping-dual address=192.0.2.2,";
            assert(!console.execute(session, prefix ~ "invalid", result));
            assert(!link.sent && !pending4() && !pending6());
            session.clearOutput();
            assert(!console.execute(session, tconcat(prefix, "fe80::2,fe80::2%", link.scope_id), result));
            assert(!link.sent && session.getOutput().contains("duplicate ping destination"));
            session.clearOutput();
            auto command = console.execute(session, prefix ~ "fe80::2 count=3", result);
            scope(exit) free(command);
            assert(command);
            assert(pending4() == 1);
            assert(pending6() == 1);
            assert(link.sent == 2);
            assert(link.v4[20] == 8 && link.v6[40] == 128);
            StackPacket packet;
            auto ip = cast(IPv4Header*)link.v4.ptr;
            ip.src = peer.b;
            ip.dst = local.b;
            link.v4[20] = 0;
            link.v4[22 .. 24] = 0;
            link.v4[22 .. 24] = nativeToBigEndian(internet_checksum(link.v4[20 .. $]));
            packet.init!RawFrame(link.v4[]);
            icmp_input(*stack, &packet.packet, link);
            assert(!pending4() && pending6() == 1 && session.getOutput().contains("reply from 192.0.2.2"));
            session.clearOutput();
            auto ip6 = cast(IPv6Header*)link.v6.ptr;
            ip6.src_addr = peer6;
            ip6.dst_addr = local6;
            link.v6[40] = 129;
            link.v6[42 .. 44] = 0;
            auto pseudo = pseudo_header_checksum_v6(ip6.src, ip6.dst, 40, IPProtocol.icmp6);
            link.v6[42 .. 44] = nativeToBigEndian(internet_checksum(link.v6[40 .. $], pseudo));
            packet.init!RawFrame(link.v6[]);
            icmp6_input(*stack, &packet.packet, 40, link);
            assert(!pending6() && session.getOutput().contains("reply from fe80::2"));
            command.request_cancel();
            assert(command.update() == CommandCompletionState.cancelled);
            auto again = console.execute(session, prefix ~ "fe80::2 count=3", result);
            scope(exit) free(again);
            assert(again && pending4() && pending6());
            again.request_cancel();
            assert(again.update() == CommandCompletionState.cancelled);
            assert(!pending4() && !pending6() && link.sent == 4);

            // Tiny builds register ping_peer as /ping.
            assert(!console.execute(session, "/ping-peer iface=ping-dual address=192.0.2.2,fe80::2", result));
            assert(!pending4() && !pending6() && link.sent == 4);
            auto one = console.execute(session, "/ping-peer iface=ping-dual address=192.0.2.2", result);
            scope(exit) free(one);
            assert(one && pending4() == 1 && link.sent == 5);
            one.request_cancel();
            assert(one.update() == CommandCompletionState.cancelled);

            foreach (dst; [InetAddress(peer, 0), InetAddress(peer6, 0)])
            {
                session.clearOutput();
                auto probe = alloc!PingState(stack, session, dst, 1, link);
                scope(exit) free(probe);
                probe.last_send = getTime();
                assert(probe.update() == CommandCompletionState.in_progress && probe.sent == 1);
                assert(probe.update() == CommandCompletionState.in_progress && probe.sent == 1);
                probe.last_send -= 1.seconds;
                assert(probe.update() == CommandCompletionState.finished);
                assert(session.getOutput().contains(dst.family == AddressFamily.ipv4 ? "192.0.2.2: 0 replies for 1 requests" : "fe80::2: 0 replies for 1 requests"));
            }

            // One link-local address on two interfaces is two peers.
            auto other = Collection!Link().create("ping-other");
            scope(exit) other.destroy();
            session.clearOutput();
            foreach (i, l; [link, other])
            {
                auto probe = alloc!PingState(stack, session, InetAddress(peer6, 0, 0, l.scope_id), 1, l);
                scope(exit) free(probe);
                assert(probe.update() == CommandCompletionState.in_progress);
                if (i == 0)
                    probe.on_reply(peer6, 1.msecs);
                probe.last_send -= 1.seconds;
                assert(probe.update() == CommandCompletionState.finished);
            }
            assert(session.getOutput().contains("reply from fe80::2%ping-dual: time="));
            assert(session.getOutput().contains("fe80::2%ping-dual: 1 replies for 1 requests"));
            assert(session.getOutput().contains("fe80::2%ping-other: 0 replies for 1 requests"));
        }

        unittest
        {
            import urt.mem : free;

            static class Link : BaseInterface
            {
                import router.iface.packet : Packet, QueuePolicy;
                enum type_name = "ping-test-link";
            nothrow @nogc:

                ~this() {}
                this(CID id, ObjectFlags flags = ObjectFlags.none)
                {
                    super(collection_type_info!Link, id, flags);
                    _state = State.running;
                }
                override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy) { packet_free(packet); return 0; }
            }

            Link link = Collection!Link().create("ping-lifetime-test");
            scope(exit)
            {
                if (link)
                {
                    link.destroy();
                }
            }
            Console* console = alloc!Console(null, StringLit!"test.ping");
            Session session = alloc!Session(CID(1), ObjectFlags.none, *console);
            scope(exit) free(session);
            IPStack stack;
            PingState command = alloc!PingState(&stack, session, InetAddress(IPAddr.loopback, 0), 4, link);
            scope(exit) free(command);
            assert(command.subscribed && command.update() == CommandCompletionState.in_progress && command.sent == 1);
            link.disabled(true);
            assert(!command.subscribed);
            link.destroy();
            link = null;
            assert(command.update() == CommandCompletionState.cancelled);
            command.last_send -= 2.seconds;
            assert(command.update() == CommandCompletionState.cancelled && command.sent == 1);
        }
    }

    version(Windows)
    void seed_from_windows()
    {
        if (!iphlpapi_loaded() || GetIpForwardTable2 is null)
            return;

        struct IfMapEntry { uint if_index; BaseInterface iface; }
        Array!IfMapEntry if_map;

        enumerate_os_adapters((IP_ADAPTER_ADDRESSES_LH* p) nothrow @nogc {
            const(char)[] guid = adapter_guid(p);
            if (guid.length == 0)
                return;

            BaseInterface iface;
            foreach (e; Collection!WindowsPcapEthernet().values)
            {
                if (parse_npf_guid(e.adapter) == guid)
                {
                    iface = e;
                    break;
                }
            }
            version (wifi_sta)
            {
                if (!iface)
                {
                    foreach (w; Collection!WindowsWlan().values)
                    {
                        auto r = dyn_cast!WindowsWifiRadio(w.radio);
                        if (r && parse_npf_guid(r.adapter) == guid)
                        {
                            iface = w;
                            break;
                        }
                    }
                }
            }
            if (!iface)
                return;

            if_map ~= IfMapEntry(p.IfIndex, iface);

            for (auto u = p.FirstUnicastAddress; u !is null; u = u.Next)
            {
                if (u.Address.lpSockaddr is null)
                    continue;
                ushort family = *cast(ushort*)u.Address.lpSockaddr;
                if (family != AF_INET)
                    continue;
                const sockaddr_in* sin = cast(const sockaddr_in*)u.Address.lpSockaddr;

                IPNetworkAddress net_addr;
                net_addr.addr.address = sin.sin_addr.s_addr;
                net_addr.prefix_len   = u.OnLinkPrefixLength;

                IPAddress ip = Collection!IPAddress().create(tconcat(iface.name, ".addr"));
                if (!ip)
                    continue;
                ip.address = net_addr;
                ip.iface   = iface;
            }
        });

        if (if_map.length == 0)
            return;

        enumerate_ipv4_routes((ref const IpForwardRowV4 r) nothrow @nogc {
            if (r.is_loopback)
                return;
            if (IPNetworkAddress.loopback.contains(r.destination.addr))
                return;
            if (IPNetworkAddress.linklocal.contains(r.destination.addr))
                return;
            if (IPNetworkAddress.multicast.contains(r.destination.addr))
                return;
            if (r.destination.prefix_len == 32)
                return;     // host routes (incl. 255.255.255.255) are stack-internal

            BaseInterface iface = null;
            foreach (ref m; if_map[])
            {
                if (m.if_index == r.if_index)
                {
                    iface = m.iface;
                    break;
                }
            }
            if (!iface)
                return;

            IPRoute rt = Collection!IPRoute().create(null);
            if (!rt)
                return;
            rt.destination = r.destination;
            if (r.gateway != IPAddr.any)
                rt.gateway = r.gateway;
            else
                rt.out_interface = iface;
            rt.distance = r.metric > 255 ? cast(ubyte)255 : cast(ubyte)r.metric;
        });
    }

    void update()
    {
        pump_ip_endpoints();

        Collection!IPAddress().update_all();
        Collection!IPPool().update_all();
        Collection!IPRoute().update_all();
        static if (has!"inet6")
        {
            Collection!IPv6Address().update_all();
            Collection!IPv6Pool().update_all();
            Collection!IPv6Route().update_all();
        }
        Collection!TCPServer().update_all();

        version (UseInternalIPStack)
        {
            static if (has!"ipv6_ra")
            {
                import protocol.ip.ra : RAService;
                Collection!RAService().update_all();
            }
            _stack.update();
        }

        version (KernelMirror)
        {
            import protocol.ip.linux_mirror : mirror_drain;
            mirror_drain();
        }
    }

private:
    version (UseInternalIPStack)
        IPStack _stack;
}


private:

__gshared Array!(TCPConnection*) _tcp_conns;
__gshared Array!(TCPListener*)   _tcp_listeners;


bool tcp_conn_registered(TCPConnection* c)
{
    foreach (conn; _tcp_conns[])
        if (conn is c)
            return true;
    return false;
}

void unregister_tcp_conn(TCPConnection* c)
{
    for (size_t i = _tcp_conns.length; i-- > 0; )
    {
        if (_tcp_conns[i] is c)
        {
            _tcp_conns.removeSwapLast(i);
            return;
        }
    }
}

version (UseInternalIPStack) {} else version (Windows) {} else
    __gshared ubyte[64 * 1024] _udp_scratch;    // datagram drain buffer; main thread only

IPAddr v4_addr(ref const InetAddress a) pure
    => a.family == AddressFamily.ipv4 ? a._a.ipv4.addr : IPAddr.any;

ushort port_of(ref const InetAddress a) pure
{
    if (a.family == AddressFamily.ipv4)
        return a._a.ipv4.port;
    if (a.family == AddressFamily.ipv6)
        return a._a.ipv6.port;
    return 0;
}

void pump_ip_endpoints()
{
    foreach (i; 0 .. _tcp_conns.length)
        _tcp_conns[i].pump();

    // closed endpoints are freed here once nothing references them (on windows that means their
    // cancelled overlapped ops have all delivered; elsewhere close is immediately reclaimable)
    for (size_t i = _tcp_conns.length; i-- > 0; )
    {
        if (_tcp_conns[i]._closing && _tcp_conns[i].reclaimable)
        {
            free(_tcp_conns[i]);
            _tcp_conns.removeSwapLast(i);
        }
    }
    for (size_t i = _tcp_listeners.length; i-- > 0; )
    {
        if (_tcp_listeners[i]._closing && _tcp_listeners[i].reclaimable)
        {
            free(_tcp_listeners[i]);
            _tcp_listeners.removeSwapLast(i);
        }
    }
}

version (UseInternalIPStack)
{
    enum int TcpEndpointOwned = -1;

    __gshared IPStack* _stack_ptr;
    __gshared ushort _next_tcp_port = 49_152;

    ushort allocate_tcp_port()
    {
        ushort p = _next_tcp_port;
        _next_tcp_port = _next_tcp_port == 65_535 ? 49_152 : cast(ushort)(_next_tcp_port + 1);
        return p;
    }

    TCPConnection* register_tcp_conn_pcb(TcpPcb* pcb)
    {
        TCPConnection* c = alloc!TCPConnection();
        c._pcb = pcb;
        c._phase = TCPConnection.Phase.open;
        c._remote = pcb.remote;
        pcb.conn_owner = c;
        _tcp_conns ~= c;
        return c;
    }

    void ether_tcp_input(MACAddress src, MACAddress dst, const(void)[] segment, MonoTime rx_time)
    {
        import protocol.ip.tcp : tcp_segment_input;
        if (_stack_ptr)
            tcp_segment_input(*_stack_ptr, InetAddress(src.b, 0), InetAddress(dst.b, 0), cast(const(ubyte)[])segment, rx_time);
    }
}
else version (Windows)
{
    // direct Winsock bindings; endpoints drive their own overlapped I/O and hand completions to
    // the reactor's IO completion port (see manager.reactor), rather than going via urt.socket
    import urt.internal.sys.windows.basetsd : HANDLE;
    import urt.internal.sys.windows.winbase : OVERLAPPED, CancelIoEx;

    alias IOCP_SOCKET = size_t;
    struct WSABUF { uint len; ubyte* buf; }     // ULONG len; CHAR* buf
    struct WSAMSG
    {
        void* name;
        int namelen;
        WSABUF* lpBuffers;
        uint dwBufferCount;
        WSABUF Control;
        uint dwFlags;
    }
    struct WSACMSGHDR
    {
        size_t length;
        int level;
        int type;
    }
    struct IN_PKTINFO
    {
        uint address;
        uint interface_index;
    }
    struct IN6_PKTINFO
    {
        ubyte[16] address;
        uint interface_index;
    }
    struct sockaddr_in6
    {
        short sin6_family;
        ushort sin6_port;
        uint sin6_flowinfo;
        ubyte[16] sin6_addr;
        uint sin6_scope_id;
    }
    union SockAddrBuf
    {
        sockaddr_in v4;
        sockaddr_in6 v6;
    }
    struct IOCP_GUID { uint Data1; ushort Data2, Data3; ubyte[8] Data4; }
    struct IPv4Membership { uint group; uint interface_; }
    struct IPv6Membership { ubyte[16] group; uint interface_index; }

    extern (Windows) int WSARecv (IOCP_SOCKET, WSABUF*, uint, uint*, uint*, OVERLAPPED*, void*) nothrow @nogc;
    extern (Windows) int WSASend (IOCP_SOCKET, WSABUF*, uint, uint*, uint,  OVERLAPPED*, void*) nothrow @nogc;
    extern (Windows) int WSAIoctl(IOCP_SOCKET, uint, void*, uint, void*, uint, uint*, OVERLAPPED*, void*) nothrow @nogc;

    alias LPFN_CONNECTEX = extern(Windows) int function(IOCP_SOCKET, const(void)*, int, const(void)*, uint, uint*, OVERLAPPED*) nothrow @nogc;
    alias LPFN_ACCEPTEX  = extern(Windows) int function(IOCP_SOCKET, IOCP_SOCKET, void*, uint, uint, uint, uint*, OVERLAPPED*) nothrow @nogc;
    alias LPFN_RECVMSG   = extern(Windows) int function(IOCP_SOCKET, WSAMSG*, uint*, OVERLAPPED*, void*) nothrow @nogc;

    enum uint SIO_GET_EXTENSION_FUNCTION_POINTER = 0xC8000006;
    enum int  SO_UPDATE_CONNECT_CONTEXT = 0x7010;
    enum int  SO_UPDATE_ACCEPT_CONTEXT  = 0x700B;

    __gshared immutable IOCP_GUID WSAID_CONNECTEX = IOCP_GUID(0x25a207b9, 0xddf3, 0x4660, [0x8e,0xe9,0x76,0xe5,0x8c,0x74,0x06,0x3e]);
    __gshared immutable IOCP_GUID WSAID_ACCEPTEX  = IOCP_GUID(0xb5367df1, 0xcbac, 0x11cf, [0x95,0xca,0x00,0x80,0x5f,0x48,0xa1,0x92]);
    __gshared immutable IOCP_GUID WSAID_RECVMSG  = IOCP_GUID(0xf689d7c8, 0x6f1f, 0x436b, [0x8a,0x53,0xe5,0x4f,0xe3,0x51,0xc3,0x22]);

    enum IOCP_SOCKET INVALID_SOCKET = ~IOCP_SOCKET(0);
    enum int WSA_AF_INET = 2, WSA_AF_INET6 = 23, WSA_SOCK_STREAM = 1, WSA_SOCK_DGRAM = 2;
    enum int WSA_IPPROTO_IP = 0, WSA_IPPROTO_TCP = 6, WSA_IPPROTO_UDP = 17, WSA_IPPROTO_IPV6 = 41;
    enum int WSA_IP_MULTICAST_IF = 9, WSA_IP_ADD_MEMBERSHIP = 12, WSA_IP_PKTINFO = 19;
    enum int WSA_IPV6_MULTICAST_IF = 9, WSA_IPV6_ADD_MEMBERSHIP = 12, WSA_IPV6_PKTINFO = 19, WSA_IPV6_V6ONLY = 27;
    enum int SOL_SOCKET_ = 0xffff, SO_REUSEADDR_ = 0x0004, SO_BROADCAST_ = 0x0020, SO_ERROR_ = 0x1007;
    enum size_t control_data_offset = (WSACMSGHDR.sizeof + size_t.alignof - 1) & ~(size_t.alignof - 1);

    // raw winsock; pragma(mangle) keeps the common names from clashing with urt.socket's exports
    enum uint WSA_FLAG_OVERLAPPED = 0x01;
    pragma(mangle, "WSASocketW")  extern(Windows) IOCP_SOCKET ws_socket(int af, int type, int protocol, void* protoInfo, uint group, uint flags) nothrow @nogc;
    pragma(mangle, "bind")        extern(Windows) int ws_bind(IOCP_SOCKET, const(void)*, int) nothrow @nogc;
    pragma(mangle, "connect")     extern(Windows) int ws_connect(IOCP_SOCKET, const(void)*, int) nothrow @nogc;
    pragma(mangle, "listen")      extern(Windows) int ws_listen(IOCP_SOCKET, int) nothrow @nogc;
    pragma(mangle, "closesocket") extern(Windows) int ws_closesocket(IOCP_SOCKET) nothrow @nogc;
    pragma(mangle, "shutdown")    extern(Windows) int ws_shutdown(IOCP_SOCKET, int) nothrow @nogc;
    pragma(mangle, "WSAGetLastError") extern(Windows) int ws_lasterror() nothrow @nogc;
    pragma(mangle, "setsockopt")  extern(Windows) int ws_setsockopt(IOCP_SOCKET, int, int, const(void)*, int) nothrow @nogc;
    pragma(mangle, "getsockopt")  extern(Windows) int ws_getsockopt(IOCP_SOCKET, int, int, void*, int*) nothrow @nogc;
    enum int WSA_IO_PENDING = 997;

    pragma(mangle, "getpeername") extern(Windows) int ws_getpeername(IOCP_SOCKET, void*, int*) nothrow @nogc;
    pragma(mangle, "getsockname") extern(Windows) int ws_getsockname(IOCP_SOCKET, void*, int*) nothrow @nogc;
    pragma(mangle, "sendto")      extern(Windows) int ws_sendto(IOCP_SOCKET, const(void)*, int, int, const(void)*, int) nothrow @nogc;
    __gshared LPFN_CONNECTEX g_connect_ex;
    __gshared LPFN_ACCEPTEX  g_accept_ex;
    __gshared LPFN_RECVMSG   g_recv_msg;

    // IOCP TCP is v4-only for now
    sockaddr_in to_sockaddr_in(ref const InetAddress a) nothrow @nogc
    {
        sockaddr_in sa;
        sa.sin_family = cast(short)WSA_AF_INET;
        storeBigEndian(&sa.sin_port, a._a.ipv4.port);
        sa.sin_addr.s_addr = a._a.ipv4.addr.address;   // octets in memory order == network order
        return sa;
    }

    InetAddress from_sockaddr_in(ref const sockaddr_in sa) nothrow @nogc
    {
        IPAddr ip;
        ip.address = sa.sin_addr.s_addr;
        return InetAddress(ip, loadBigEndian(&sa.sin_port));
    }

    // Returns the sockaddr length, 0 when a zone has no host interface.
    int to_sockaddr(ref const InetAddress a, ref SockAddrBuf sa) nothrow @nogc
    {
        if (a.family == AddressFamily.ipv4)
        {
            sa.v4 = to_sockaddr_in(a);
            return sockaddr_in.sizeof;
        }
        sa.v6 = sockaddr_in6.init;
        sa.v6.sin6_family = short(WSA_AF_INET6);
        storeBigEndian(&sa.v6.sin6_port, a._a.ipv6.port);
        storeBigEndian(&sa.v6.sin6_flowinfo, a._a.ipv6.flow_info);
        store_ipv6_address(sa.v6.sin6_addr.ptr, a._a.ipv6.addr);
        if (!inet_scope_to_native(AddressFamily.ipv6, a._a.ipv6.scope_id, sa.v6.sin6_scope_id))
            return 0;
        return sockaddr_in6.sizeof;
    }

    InetAddress from_sockaddr(ref const SockAddrBuf sa) nothrow @nogc
    {
        if (sa.v4.sin_family == short(WSA_AF_INET))
            return from_sockaddr_in(sa.v4);
        return InetAddress(load_ipv6_address(sa.v6.sin6_addr.ptr), loadBigEndian(&sa.v6.sin6_port), loadBigEndian(&sa.v6.sin6_flowinfo), inet_scope_from_native(AddressFamily.ipv6, sa.v6.sin6_scope_id));
    }


    TCPConnection* register_tcp_conn(IOCP_SOCKET s, InetAddress remote)
    {
        TCPConnection* c = alloc!TCPConnection();
        c._handle = s;
        c._remote = remote;
        _tcp_conns ~= c;
        return c;
    }

    void load_socket_extensions()
    {
        IOCP_SOCKET s = ws_socket(WSA_AF_INET, WSA_SOCK_STREAM, WSA_IPPROTO_TCP, null, 0, WSA_FLAG_OVERLAPPED);
        if (s == INVALID_SOCKET)
        {
            writeError("IOCPWorker: probe socket for extension fns failed");
            return;
        }
        uint bytes;
        IOCP_GUID cx = WSAID_CONNECTEX;
        WSAIoctl(s, SIO_GET_EXTENSION_FUNCTION_POINTER, cast(void*)&cx, cast(uint)IOCP_GUID.sizeof, cast(void*)&g_connect_ex, cast(uint)g_connect_ex.sizeof, &bytes, null, null);
        IOCP_GUID ax = WSAID_ACCEPTEX;
        WSAIoctl(s, SIO_GET_EXTENSION_FUNCTION_POINTER, cast(void*)&ax, cast(uint)IOCP_GUID.sizeof, cast(void*)&g_accept_ex, cast(uint)g_accept_ex.sizeof, &bytes, null, null);
        ws_closesocket(s);

        s = ws_socket(WSA_AF_INET, WSA_SOCK_DGRAM, WSA_IPPROTO_UDP, null, 0, WSA_FLAG_OVERLAPPED);
        if (s != INVALID_SOCKET)
        {
            IOCP_GUID rx = WSAID_RECVMSG;
            WSAIoctl(s, SIO_GET_EXTENSION_FUNCTION_POINTER, cast(void*)&rx, uint(IOCP_GUID.sizeof), cast(void*)&g_recv_msg, uint(g_recv_msg.sizeof), &bytes, null, null);
            ws_closesocket(s);
        }
        if (g_connect_ex is null || g_accept_ex is null || g_recv_msg is null)
            writeError("IOCPWorker: failed to resolve socket extension functions");
    }

}
else
{
    TCPConnection* register_tcp_conn(Socket s, InetAddress remote)
    {
        TCPConnection* c = alloc!TCPConnection();
        c._socket = s;
        c._remote = remote;
        _tcp_conns ~= c;
        return c;
    }
}


unittest
{
    uint zone = 0;
    assert(link_send_zone(0, 0, false, false, zone) && zone == 0);
    assert(link_send_zone(0, 3, false, false, zone) && zone == 3);
    zone = 5;
    assert(link_send_zone(0, 3, false, true, zone) && zone == 5);
    assert(!link_send_zone(0, 3, true, true, zone));
    assert(!link_send_zone(0, 3, false, false, zone));
    assert(link_send_zone(4, 3, false, true, zone = 0) && zone == 4);
    assert(!link_send_zone(4, 3, false, true, zone = 3));
    assert(!link_send_zone(0, 0, true, false, zone = 0) && !link_send_zone(0, 0, true, true, zone = 5));
}

version (UseInternalIPStack) {} else version (linux)
{
    private extern (C) int socketpair(int domain, int type, int protocol, int* sockets) nothrow @nogc;

    unittest
    {
        import core.sys.posix.sys.socket : AF_UNIX, SOCK_STREAM;
        import core.sys.posix.unistd : close;

        static struct Producer
        {
        nothrow @nogc:
            size_t total, produced;
            Duration cost;      // simulated production time per page

            Page* produce(ref const TxRequest req, out TxStatus status)
            {
                size_t take = total - produced;
                if (take > req.bytes)
                    take = req.bytes;
                if (take > 1600)
                    take = 1600;
                if (take == 0)
                {
                    status = TxStatus.idle;
                    return null;
                }
                for (MonoTime until = getTime() + cost; getTime() < until; ) {}
                Page* page = page_alloc(take);
                foreach (i, ref b; cast(ubyte[])page.data)
                    b = cast(ubyte)((produced + i) * 7);
                produced += take;
                return page;
            }
        }

        static size_t receive(int fd, ref size_t received)
        {
            ubyte[4096] buf = void;
            size_t got;
            while (recv(Socket(fd), buf[], MsgFlags.none, &got).succeeded && got != 0)
            {
                foreach (i, b; buf[0 .. got])
                    assert(b == cast(ubyte)((received + i) * 7), "bytes out of order");
                received += got;
            }
            return received;
        }

        static void open_pair(ref TCPConnection c, ref int[2] fds)
        {
            assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds.ptr) == 0);
            set_socket_option(Socket(fds[0]), SocketOption.non_blocking, true);
            set_socket_option(Socket(fds[1]), SocketOption.non_blocking, true);
            c._socket = Socket(fds[0]);
            c._phase = TCPConnection.Phase.open;
        }

        enum size_t page_size = 1600;

        // one invitation drains what fits in its turn, not one refill's worth
        {
            TCPConnection c;
            int[2] fds;
            open_pair(c, fds);
            scope (exit) { c.close(); close(fds[1]); }

            Producer p = Producer(32 * 1024);
            c.tx_handler(&p.produce);
            assert(p.produced == p.total && c._tx_head is null && c._tx_bytes == 0);
            size_t received;
            assert(receive(fds[1], received) == p.total);
        }

        // each writable event resumes the transfer, and under partial kernel writes the bytes still arrive whole and in order
        {
            TCPConnection c;
            int[2] fds;
            open_pair(c, fds);
            scope (exit) { c.close(); close(fds[1]); }

            Producer p = Producer(4 * 1024 * 1024);
            size_t received;
            c.tx_handler(&p.produce);
            for (uint passes = 0; received < p.total; ++passes)
            {
                assert(passes < 10_000, "transmit stalled");
                receive(fds[1], received);
                c.on_ready(IoReady.writable);
            }
            assert(p.produced == p.total && c._tx_head is null);
        }

        // a slow producer stops when the turn is spent
        {
            TCPConnection c;
            int[2] fds;
            open_pair(c, fds);
            scope (exit) { c.close(); close(fds[1]); }

            Producer p = Producer(1024 * 1024, 0, usecs(500));
            c.tx_handler(&p.produce);
            assert(p.produced >= page_size && p.produced <= (tx_slice.as!"usecs" / 500 + 2) * page_size, "slow producer ran past its turn");
        }
    }
}
else version (Windows)
{
    unittest
    {
        struct Reception
        {
            IoOp op;
            bool complete, succeeded;
            uint bytes;

            void receive(IoOp*, bool ok, uint received, uint) nothrow @nogc
            {
                complete = true;
                succeeded = ok;
                bytes = received;
            }
        }

        Reactor reactor;
        assert(reactor.init());
        scope (exit) reactor.destroy();

        Socket receiver;
        assert(create_socket(AddressFamily.ipv4, SocketType.datagram, Protocol.udp, receiver).succeeded);
        scope (exit) receiver.close();
        InetAddress loopback = InetAddress(IPAddr.loopback, 0);
        assert(receiver.bind(loopback).succeeded);
        InetAddress target;
        assert(receiver.get_socket_name(target).succeeded);
        assert(reactor.associate(cast(HANDLE)receiver.handle));

        IOCP_GUID extension = WSAID_RECVMSG;
        LPFN_RECVMSG recv_msg;
        uint bytes;
        assert(WSAIoctl(receiver.handle, SIO_GET_EXTENSION_FUNCTION_POINTER, &extension,
                        cast(uint)extension.sizeof, &recv_msg, cast(uint)recv_msg.sizeof,
                        &bytes, null, null) == 0 && recv_msg);

        Socket peer;
        assert(create_socket(AddressFamily.ipv4, SocketType.datagram, Protocol.udp, peer).succeeded);
        assert(peer.bind(loopback).succeeded);
        InetAddress unused;
        assert(peer.get_socket_name(unused).succeeded);
        assert(peer.close().succeeded);
        assert(receiver.sendto("miss", MsgFlags.none, &unused).succeeded);

        ubyte[4] data;
        SockAddrBuf from;
        WSABUF buffer = WSABUF(cast(uint)data.length, data.ptr);
        WSAMSG message;
        message.name = &from;
        message.namelen = from.sizeof;
        message.lpBuffers = &buffer;
        message.dwBufferCount = 1;
        Reception result;
        result.op.on_complete = &result.receive;
        assert(recv_msg(receiver.handle, &message, &bytes, &result.op.ov, null) != 0
            && ws_lasterror() == WSA_IO_PENDING);
        scope (exit)
        {
            if (!result.complete)
            {
                CancelIoEx(cast(HANDLE)receiver.handle, &result.op.ov);
                reactor.wait(2.seconds);
            }
        }
        assert(!reactor.wait(250.msecs));

        assert(create_socket(AddressFamily.ipv4, SocketType.datagram, Protocol.udp, peer).succeeded);
        scope (exit) peer.close();
        assert(peer.sendto("live", MsgFlags.none, &target).succeeded);
        assert(reactor.wait(2.seconds));
        assert(result.complete && result.succeeded && result.bytes == data.length);
        assert(cast(const(char)[])data[] == "live");
    }
}


version (UseInternalIPStack)
unittest
{
    import manager.base : ObjectFlags;
    import protocol.ip.neighbour : NeighbourCache;
    import router.iface.packet : alloc_packet, Packet, packet_free, QueuePolicy, RawFrame;

    static class Link : BaseInterface
    {
        enum type_name = "neighbour-test-link";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
        }
        override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*)
        {
            packet_free(packet);
            return 0;
        }
    }

    static uint pages_in_use()
    {
        uint n = page_pool_stats(page_category_heap).pages_in_use;
        foreach (c; 0 .. page_pool_num_categories())
            n += page_pool_stats(cast(ubyte)c).pages_in_use;
        return n;
    }

    static void check(IP)(ref NeighbourCache!IP cache, IP known, IP waiting)
    {
        Link removed = Collection!Link().create("neighbour-test-removed");
        Link kept = Collection!Link().create("neighbour-test-kept");
        ubyte[6] mac = [ 2, 0, 0, 0, 0, 1 ];
        ubyte[8] data;
        cache.learn(known, removed, mac[]);
        cache.learn(known, kept, mac[]);
        cache.pend(waiting, removed, alloc_packet!RawFrame(data[]));
        assert(cache.find(waiting, removed).pending_count == 1);
        removed.destroy();
        assert(!cache.find(known, removed) && !cache.find(waiting, removed));
        assert(cache.resolve(known, kept) == mac[]);

        static struct Teardown
        {
        nothrow @nogc:
            NeighbourCache!IP cache;
            BaseInterface victim;
            uint requests, drained;

            void request(IP, BaseInterface)
            {
                ++requests;
                cache.forget_interface(victim);
            }
            void drain(Packet* packet, BaseInterface, const(ubyte)[])
            {
                ++drained;
                cache.forget_interface(victim);
                packet_free(packet);
            }
        }

        uint pages = pages_in_use();
        Teardown teardown;
        teardown.cache.send_request = &teardown.request;
        teardown.cache.drain = &teardown.drain;
        foreach (i; 0 .. 2)
            teardown.cache.pend(waiting, removed, alloc_packet!RawFrame(data[]));
        teardown.cache.pend(waiting, kept, alloc_packet!RawFrame(data[]));
        teardown.victim = removed;
        teardown.cache.learn(waiting, removed, mac[]);
        assert(teardown.drained == 2 && !teardown.cache.find(waiting, removed));
        assert(teardown.cache.find(waiting, kept).pending_count == 1);

        teardown.cache.forget_interface(kept);

        teardown.victim = null;
        teardown.cache.pend(known, removed, alloc_packet!RawFrame(data[]));
        teardown.cache.pend(waiting, removed, alloc_packet!RawFrame(data[]));
        teardown.cache.pend(waiting, kept, alloc_packet!RawFrame(data[]));
        teardown.victim = removed;
        teardown.requests = 0;
        teardown.cache.tick(getTime() + 2.seconds);
        assert(teardown.requests == 1);
        assert(teardown.cache.entries.length == 1 && teardown.cache.find(waiting, kept).pending_count == 1);
        teardown.cache.forget_interface(kept);
        assert(pages_in_use() == pages);

        kept.destroy();
        assert(!cache.find(known, kept));
    }

    IPModule* ip = &IPModule.module_state;
    register_object_lifecycle_handler(&ip.object_lifecycle);
    scope (exit) unregister_object_lifecycle_handler(&ip.object_lifecycle);
    check(ip._stack.neighbour_v4_cache, IPAddr(192, 0, 2, 1), IPAddr(192, 0, 2, 2));
    static if (has!"inet6")
        check(ip._stack.neighbour_v6_cache, IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 1), IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 2));
}

// Called from the manager's unittest because it needs a running application.
version (unittest) version (UseInternalIPStack) static if (has!"inet6")
public void test_udp6_links()
{
    import manager.base : CID, ObjectFlags;
    import manager.expression : NamedArgument;

    static class Link : EthernetStation
    {
        enum type_name = "udp6-endpoint-test-link";
    nothrow @nogc:

        uint frames;

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
        }
        override void medium_tx(Packet* packet)
        {
            ++frames;
            packet_free(packet);
        }
    }

    static struct Sink
    {
        void recv(UDPEndpoint*, const(void)[], ref UDPReceiveInfo) nothrow @nogc {}
    }

    enum IPv6Addr group = IPv6AddrLit!"ff02::4f57";
    enum IPv6Addr link_local = IPv6AddrLit!"fe80::1";
    InetAddress any = InetAddress(IPv6Addr.any, 0);
    Link[2] links;
    Sink sink;

    Link create_link(size_t i)
        => links[i] = Collection!Link().create(i ? "udp6-endpoint-b" : "udp6-endpoint-a");

    Link sent(UDPEndpoint* ep, uint zone, BaseInterface via = null)
    {
        foreach (l; links)
            if (l)
                l.frames = 0;
        ubyte[1] data;
        InetAddress to = InetAddress(group, 5353, 0, zone);
        bool accepted = (via ? ep.sendto(data[], to, via) : ep.sendto(data[], to)) == 1;
        Link seen;
        foreach (l; links)
        {
            if (!l || !l.frames)
                continue;
            assert(!seen && l.frames == 1);
            seen = l;
        }
        assert(accepted == (seen !is null));
        return seen;
    }

    Link a = create_link(0), b = create_link(1);
    uint zone_a = a.scope_id, zone_b = b.scope_id;
    IPv6Address[2] addresses;
    foreach (i; 0 .. 2)
    {
        addresses[i] = Collection!IPv6Address().create(i ? "udp6-endpoint-b" : "udp6-endpoint-a", ObjectFlags.none, NamedArgument("address", IPv6NetworkAddress(link_local, 64)), NamedArgument("interface", cast(BaseInterface)links[i]));
        assert(addresses[i]);
    }

    UDPEndpoint* multi = udp_open(&any, null, &sink.recv);
    assert(multi.join(group, a) && multi.join(group, b));
    foreach (_; 0 .. 2)
    {
        assert(sent(multi, zone_a) is a);
        assert(sent(multi, zone_b) is b);
        assert(sent(multi, 0) is a);
        assert(sent(multi, 0, b) is b);
        assert(sent(multi, zone_a, b) is null);
    }

    UDPEndpoint* pinned = udp_open(&any, null, &sink.recv);
    assert(pinned.join(group, a) && pinned.join(group, b) && pinned.outbound_interface(b));
    assert(sent(pinned, 0) is b && sent(pinned, zone_b) is b);
    assert(sent(pinned, zone_a) is null && sent(pinned, 0, a) is null);

    InetAddress on_a = InetAddress(link_local, 0, 0, zone_a);
    UDPEndpoint* bound = udp_open(&on_a, null, &sink.recv);
    assert(bound);
    assert(bound.join(group, b) && !bound.outbound_interface(b));
    assert(sent(bound, 0) is a && sent(bound, zone_a) is a);
    assert(sent(bound, zone_b) is null && sent(bound, 0, b) is null);
    bound.close();

    a.destroy();
    links[0] = null;
    assert(sent(multi, 0) is b && sent(multi, zone_a) is null);
    a = create_link(0);
    assert(a.scope_id == zone_a && sent(multi, zone_a) is null);
    assert(multi.join(group, a));
    assert(sent(multi, zone_a) is a && sent(multi, 0) is b);
    multi.leave(group, b);
    assert(sent(multi, 0) is a && sent(multi, zone_b) is null);
    b.destroy();
    links[1] = null;
    assert(sent(pinned, 0) is null && sent(pinned, zone_a) is null);
    assert(pinned.join(group, a));
    assert(sent(pinned, 0) is null && sent(pinned, zone_a) is null && sent(pinned, 0, a) is null, "a join does not replace a pin");
    assert(pinned.outbound_interface(a));
    assert(sent(pinned, 0) is a && sent(pinned, zone_a) is a);

    multi.close();
    pinned.close();
    a.destroy();
    foreach (address; addresses)
        address.destroy();
}
