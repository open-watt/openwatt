module router.iface.udp;

// Raw-packet interface over UDP datagrams: one datagram = one packet, peers addressed per-frame via the
// UDPFrame header.
//
// Operating modes:
//   - unicast remote: point-to-point; the endpoint is opened connected, so rx is filtered to that peer
//   - broadcast/multicast remote, or no remote: multi-drop; the endpoint is opened unconnected, datagrams
//     arrive from any peer with the source carried in the UDPFrame, and tx may address peers per-frame
//
// The peer may be any address family, including ether ([mac]:port over the OW ethertype), which is
// why this is a router-layer interface: UDP datagrams ride raw ethernet with no IP configured, so
// ip-less tiers get the interface too. With the ip stack linked, udp_open dispatches every family;
// without it, the interface lowers straight onto the ether datagram service and carries ether peers.
//
// TODO: l2mtu assumes a 1500-byte link MTU; query the real path MTU from the endpoint when it can report one
// TODO: raw-frame compatibility. rx delivers UDPFrame, so PacketFilter(raw) consumers that sit happily on
//   ASH or a CPCEndpoint see nothing here (tx already accepts raw). Reconcile along CPC's trunk/leaf split:
//   [ ] connected mode (unicast remote) should deliver RawFrame on rx: the peer is fixed by configuration,
//       so the UDPFrame header adds nothing, and the interface becomes a drop-in raw pipe. Multi-drop keeps
//       UDPFrame; a consumer with no notion of peers can't sit on a multi-drop segment anyway.
//   [ ] if a consumer ever needs per-peer sessions over one socket: peer sub-interfaces bound to a
//       multi-drop trunk, each presenting one peer as a raw pipe (the CPCEndpoint shape), possibly spawned
//       dynamically on first datagram from an unknown peer like the TCP server spawns streams.

import urt.inet;
import urt.lifetime;
import urt.socket;
import urt.string;
import urt.string.format;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.features : has;
import manager.plugin;

import router.iface;
import router.iface.endpoint;
import router.iface.ethernet;

static if (has!"rdp")
    import router.iface.rdp;

nothrow @nogc:


// Peer address header: the datagram source on rx, the destination on tx (unspecified = configured remote).
struct UDPFrame
{
nothrow @nogc:
    enum Type = PacketType.udp;

    union {
        ubyte[16] addr;
        uint addr32;
    }
    ushort port;
    AddressFamily family = AddressFamily.unspecified;

    InetAddress address() const
    {
        if (family == AddressFamily.ipv4)
        {
            IPAddr ip;
            ip.address = addr32;
            return InetAddress(ip, port);
        }
        if (family == AddressFamily.ipv6)
        {
            IPv6Addr a;
            (cast(ubyte*)a.s.ptr)[0 .. 16] = addr[];
            return InetAddress(a, port);
        }
        if (family == AddressFamily.ether)
            return InetAddress(*cast(const(ubyte)[6]*)addr.ptr, port);
        return InetAddress();
    }

    void address(ref const InetAddress a) pure
    {
        family = a.family;
        if (a.family == AddressFamily.ipv4)
        {
            addr[0 .. 4] = a._a.ipv4.addr.b[];
            port = a._a.ipv4.port;
        }
        else if (a.family == AddressFamily.ipv6)
        {
            addr[] = (cast(const(ubyte)*)a._a.ipv6.addr.s.ptr)[0 .. 16];
            port = a._a.ipv6.port;
        }
        else if (a.family == AddressFamily.ether)
        {
            addr[0 .. 6] = a._a.ether.addr[];
            port = a._a.ether.port;
        }
    }
}

// what a datagram's payload gives up to the link: IP and UDP headers, or the ow transport and UDP header on ether
enum ushort udp_carrier_v4 = 28;
enum ushort udp_carrier_v6 = 48;
enum ushort udp_carrier_ether = 14;

final class UDPInterface : BaseInterface
{
    alias CommonProperties = AliasSeq!(Prop!("interface", iface),
                                       Prop!("local-host", local_host),
                                       Prop!("local-port", local_port),
                                       Prop!("remote-host", remote_host),
                                       Prop!("remote-port", remote_port));
nothrow @nogc:

    ~this() {}

    enum type_name = "udp";
    enum path = "/interface/udp";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!UDPInterface, id, flags);
        set_l2mtu(default_payload_v4);
    }

    final inout(EthernetStation) iface() inout pure
        => _iface.get;
    final void iface(EthernetStation value)
    {
        if (_bound == (value !is null) && _iface.get is value)
            return;
        if (_subscribed)
        {
            if (EthernetStation s = _iface.get)
                s.unsubscribe(&iface_state_change);
            _subscribed = false;
        }
        _iface = value;
        _bound = value !is null;
        mark_set!(typeof(this), "interface")();
        restart();
    }

    final ref const(String) local_host() const pure
        => _local_host;
    final void local_host(String value)
    {
        if (value == _local_host)
            return;
        _local_host = value.move;
        mark_set!(typeof(this), "local-host")();
        restart();
    }

    final ushort local_port() const pure
        => _local_port;
    final void local_port(ushort value)
    {
        if (value == _local_port)
            return;
        _local_port = value;
        mark_set!(typeof(this), "local-port")();
        restart();
    }

    final ref const(String) remote_host() const pure
        => _remote_host;
    final void remote_host(String value)
    {
        if (value == _remote_host)
            return;
        _remote_host = value.move;
        mark_set!(typeof(this), "remote-host")();
        restart();
    }

    final ushort remote_port() const pure
        => _remote_port;
    final void remote_port(ushort value)
    {
        if (value == _remote_port)
            return;
        _remote_port = value;
        mark_set!(typeof(this), "remote-port")();
        restart();
    }

    static if (has!"rdp")
    {
        final bool reliable() const pure
            => _reliable;
        final void reliable(bool value)
        {
            if (value == _reliable)
                return;
            _reliable = value;
            _caps = value ? InterfaceCaps.dedicated : InterfaceCaps.none;
            mark_set!(typeof(this), "reliable")();
            restart();
        }

        override ubyte tx_floor() const
            => !_rdp || _remote.family == AddressFamily.unspecified ? 0 : _rdp.tx_floor(_remote);

        override void abort(int msg_handle, MessageState reason = MessageState.aborted)
        {
            if (_rdp)
                _rdp.abort(msg_handle, reason);
        }

        override MessageState msg_state(int msg_handle) const
            => _rdp ? _rdp.msg_state(msg_handle) : MessageState.complete;

        alias ReliableProperties = AliasSeq!(Prop!("reliable", reliable));
    }
    else
        alias ReliableProperties = AliasSeq!();
    alias Properties = AliasSeq!(CommonProperties, ReliableProperties);

    final void configure_broadcast(bool value)
    {
        if (_broadcast == value)
            return;
        _broadcast = value;
        restart();
    }

protected:

    override bool validate() const pure
        => _remote_host.empty == (_remote_port == 0) && (!_remote_host.empty || _local_port != 0);

    override CompletionStatus startup()
    {
        _remote = InetAddress();
        bool have_remote = false;
        bool multidrop = false;
        if (!_remote_host.empty)
        {
            if (!resolve(_remote_host[], _remote_port, _remote))
            {
                log.error("failed to resolve remote '", _remote_host, "'");
                return CompletionStatus.error;
            }
            have_remote = true;
            if (_remote.family == AddressFamily.ipv4)
                multidrop = _remote._a.ipv4.addr.is_multicast || _remote._a.ipv4.addr == IPAddr.broadcast;
            else if (_remote.family == AddressFamily.ipv6)
                multidrop = _remote._a.ipv6.addr.is_multicast;
            else if (_remote.family == AddressFamily.ether)
                multidrop = MACAddress(_remote._a.ether.addr).is_multicast;
        }

        InetAddress local;
        bool have_local = false;
        if (!_local_host.empty)
        {
            if (!resolve(_local_host[], _local_port, local))
            {
                log.error("failed to resolve local '", _local_host, "'");
                return CompletionStatus.error;
            }
            have_local = true;
        }
        else if (_local_port != 0 || multidrop)
        {
            local = wildcard_local(_remote.family, _local_port);
            have_local = true;
        }

        AddressFamily family = have_remote ? _remote.family : local.family;

        // a bound station is a dependency: wait for it, never degrade to a wildcard endpoint
        EthernetStation bind_station;
        if (_bound)
        {
            if (family != AddressFamily.ether)
            {
                log.error("interface= binds an ether-family peer; '", _remote_host, "' is not an ether address");
                return CompletionStatus.error;
            }
            bind_station = _iface.get;
            if (!bind_station || !bind_station.running)
                return CompletionStatus.continue_;
        }

        const(InetAddress)* peer = have_remote && !multidrop ? &_remote : null;
        static if (has!"rdp")
        {
            if (_reliable)
            {
                if (multidrop)
                {
                    log.error("reliable needs a unicast remote-host, or none");
                    return CompletionStatus.error;
                }
                _rdp = rdp_open(have_local ? &local : null, peer, &on_message, &on_rdp_event, bind_station);
                if (!_rdp)
                {
                    log.error("failed to open RDP endpoint");
                    return CompletionStatus.error;
                }
                _caps = cast(InterfaceCaps)(InterfaceCaps.reliable | InterfaceCaps.ordered | InterfaceCaps.dedicated);
                set_l2mtu(rdp_max_message);
                watch_station(bind_station);
                return CompletionStatus.complete;
            }
        }
        _ep = udp_open(have_local ? &local : null, peer, &on_recv, bind_station);
        if (!_ep)
        {
            log.error("failed to open UDP endpoint");
            return CompletionStatus.error;
        }
        if (_remote.family == AddressFamily.ipv4 && _remote._a.ipv4.addr.is_multicast)
        {
            IPAddr local_address = IPAddr.any;
            if (have_local && local.family == AddressFamily.ipv4)
                local_address = local._a.ipv4.addr;
            if (!_ep.join(_remote._a.ipv4.addr, local_address))
            {
                log.error("failed to join multicast group ", _remote._a.ipv4.addr);
                _ep.close();
                _ep = null;
                return CompletionStatus.error;
            }
        }
        else if (_remote.family == AddressFamily.ether)
        {
            MACAddress group = MACAddress(_remote._a.ether.addr);
            if (group.is_multicast && !group.is_broadcast && !_ep.join(group))
            {
                log.error("failed to join multicast group ", group);
                _ep.close();
                _ep = null;
                return CompletionStatus.error;
            }
        }
        static if (has!"inet6")
        {
            if (_remote.family == AddressFamily.ipv6 && _remote._a.ipv6.addr.is_multicast)
            {
                BaseInterface link = interface_for_scope(_remote._a.ipv6.scope_id);
                if (!link || !_ep.join(_remote._a.ipv6.addr, link))
                {
                    log.error("failed to join multicast group ", _remote, link ? "" : " (a zone must name the interface)");
                    _ep.close();
                    _ep = null;
                    return CompletionStatus.error;
                }
            }
        }
        if (_broadcast && !_ep.enable_broadcast())
        {
            log.error("failed to enable UDP broadcast");
            _ep.close();
            _ep = null;
            return CompletionStatus.error;
        }

        set_l2mtu(family == AddressFamily.ipv6 ? default_payload_v6 : family == AddressFamily.ether ? default_payload_ether : default_payload_v4);
        watch_station(bind_station);
        return CompletionStatus.complete;
    }

    static if (has!"rdp")
    {
        override bool carrier() const
            => !_rdp || _remote.family == AddressFamily.unspecified || _rdp.established(_remote);
    }

    override void online()
    {
        super.online();

        // a multi-drop endpoint has no single egress, so this only resolves for a connected peer
        BaseInterface egress = _ep ? _ep.egress_iface(_ep.remote) : null;
        if (egress)
            set_link_speed(egress.tx_link_speed, egress.rx_link_speed);
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            if (EthernetStation s = _iface.get)
                s.unsubscribe(&iface_state_change);
            _subscribed = false;
        }
        if (_ep)
        {
            _ep.close();
            _ep = null;
        }
        static if (has!"rdp")
        {
            if (_rdp)
            {
                _rdp.close();
                _rdp = null;
                _caps = _reliable ? InterfaceCaps.dedicated : InterfaceCaps.none;
            }
        }
        _remote = InetAddress();
        return CompletionStatus.complete;
    }

    override int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null)
    {
        InetAddress dst = _remote;
        if (packet.type == PacketType.udp)
        {
            ref const frame = packet.hdr!UDPFrame;
            if (frame.family != AddressFamily.unspecified)
                dst = frame.address;
        }
        else if (packet.type != PacketType.raw)
            dst = InetAddress();

        size_t length = packet.data.length;
        int result = -1;
        if (dst.family > AddressFamily.unspecified)
        {
            static if (has!"rdp")
            {
                if (_rdp)
                {
                    result = _rdp.send(packet, dst, callback);
                    packet = null;
                }
            }
            if (packet && _ep && _ep.sendto(packet.data, dst) == length)
                result = 0;
        }
        packet_free(packet);
        if (result < 0)
            add_tx_drop();
        else
            add_tx_frame(length);
        return result;
    }

private:
    // datagrams that fit a 1500-byte link without IP fragmentation, which embedded peers cannot reassemble
    enum default_payload_v4 = 1500 - udp_carrier_v4;
    enum default_payload_v6 = 1500 - udp_carrier_v6;
    enum default_payload_ether = 1500 - udp_carrier_ether;

    ObjectRef!EthernetStation _iface;
    bool _bound;        // iface was configured; a detached ref must wait for rebind, not go wildcard
    bool _subscribed;
    String _local_host;
    String _remote_host;
    ushort _local_port;
    ushort _remote_port;
    bool _broadcast;
    static if (has!"rdp")
        bool _reliable;
    InetAddress _remote;
    UDPEndpoint* _ep;
    static if (has!"rdp")
        RDPEndpoint* _rdp;

    void watch_station(EthernetStation station)
    {
        if (!_bound)
            return;
        station.subscribe(&iface_state_change);
        _subscribed = true;
    }

    void iface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    static bool resolve(const(char)[] host, ushort port, out InetAddress addr)
    {
        // literals first: mac (and v4/v6) parse without a resolver
        if (host.length && addr.fromString(host) == host.length && addr.family != AddressFamily.unspecified)
        {
            addr.port = port;
            return true;
        }

        AddressInfoResolver resolver;
        if (!host.get_address_info(tconcat(port), null, resolver))
            return false;
        AddressInfo info;
        if (!resolver.next_address(info))
            return false;
        addr = info.address;
        return true;
    }

    static InetAddress wildcard_local(AddressFamily family, ushort port)
    {
        if (family == AddressFamily.ether)
            return InetAddress(MACAddress().b, port);
        if (family == AddressFamily.ipv6)
            return InetAddress(IPv6Addr.any, port);
        return InetAddress(IPAddr.any, port);
    }

    void on_recv(UDPEndpoint*, const(void)[] data, ref UDPReceiveInfo info)
    {
        StackPacket packet;
        packet.init!UDPFrame(data, info.rx_time).address = info.source;
        incoming_packet(&packet.packet);
    }

    static if (has!"rdp")
    {
        void on_message(RDPEndpoint*, const(void)[] message, PCP lane, ref UDPReceiveInfo info)
        {
            StackPacket packet;
            packet.init!UDPFrame(message, info.rx_time).address = info.source;
            packet.pcp = lane;
            incoming_packet(&packet.packet);
        }

        void on_rdp_event(RDPEndpoint*, ref const InetAddress peer, RDPEvent event)
        {
            if (event == RDPEvent.writable)
                invite_tx();
            else if (running && peer == _remote)
                set_link(event == RDPEvent.established);
        }
    }
}


unittest
{
    UDPFrame f;
    InetAddress v4 = InetAddress(IPAddr(192, 168, 1, 20), 502);
    f.address = v4;
    assert(f.family == AddressFamily.ipv4 && f.port == 502);
    assert(f.address == v4);

    InetAddress v6 = InetAddress(IPv6Addr.linkLocal_allNodes, 5353);
    f.address = v6;
    assert(f.family == AddressFamily.ipv6 && f.port == 5353);
    assert(f.address == v6);

    static immutable ubyte[6] kMac = [0x02, 0x13, 0x37, 0xAA, 0xBB, 0x64];
    InetAddress em = InetAddress(kMac, 4826);
    f.address = em;
    assert(f.family == AddressFamily.ether && f.port == 4826);
    assert(f.address == em);

    InetAddress wildcard = UDPInterface.wildcard_local(AddressFamily.ether, 0);
    assert(wildcard.family == AddressFamily.ether && wildcard.port == 0 && wildcard.addr_any);

    {
        import urt.mem;
        import router.iface.bridge : BridgeInterface;

        UDPInterface u = alloc!UDPInterface(CID(1));
        BridgeInterface b = alloc!BridgeInterface(CID(2));
        scope(exit) { free(b); free(u); }

        u.iface(b);
        assert(u._bound && u.iface is null);    // configured, but unresolvable: detached, not wildcard
        u.iface(null);
        assert(!u._bound);                      // the null-vs-detached ambiguity must not block the clear
    }

    static if (has!"rdp")
    {
        UDPInterface u = Collection!UDPInterface().create("udp-test-reliable-caps");
        scope(exit) u.destroy();
        assert(!(u.caps & InterfaceCaps.dedicated));
        u.reliable(true);
        assert(u.caps & InterfaceCaps.dedicated, "a sync peer binds a reliable interface before it is running");
        u.reliable(false);
        assert(!(u.caps & InterfaceCaps.dedicated));
    }
}
