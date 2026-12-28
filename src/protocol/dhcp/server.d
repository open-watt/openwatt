module protocol.dhcp.server;

version (dhcp_server):

import urt.array;
import urt.inet;
import urt.lifetime;
import urt.log;
import urt.mem.temp : tconcat;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.expression : NamedArgument;

import protocol.dhcp.lease;
import protocol.dhcp.message;
import protocol.dhcp.option;
import protocol.dhcp.server_ipv4;
import protocol.ip.address;
import protocol.ip.pool;
import protocol.ip : IPv4Header, parse_udp4;

version (unittest)
{
    import manager : Application;
    import manager.console : Session, StringSession;
    import manager.value : to_variant;
    import router.iface : PacketDirection;
    import urt.variant : Variant;
}

import router.iface;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;

//version = DebugDHCP;

nothrow @nogc:


final class DHCPServer : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("pool", pool),
                                 Prop!("lease-time", lease_time),
                                 Prop!("mac-limit", mac_limit),
                                 Prop!("add-default-gateway", add_default_gateway),
                                 Prop!("options", options));
nothrow @nogc:

    ~this() {}

    enum type_name = "dhcp-server";
    enum path = "/protocol/dhcp/server";
    enum collection_id = CollectionType.dhcp_server;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DHCPServer, id, flags);
        _lease_time = (24 * 60 * 60).seconds;
    }

    // Properties...

    final inout(BaseInterface) iface() inout pure
        => _iface;
    final const(char)[] iface(BaseInterface value)
    {
        if (!value)
            return "interface cannot be null";
        if (!dyn_cast!EthernetStation(value))
            return "interface must be an ethernet interface";
        if (_iface is value)
            return null;
        if (_subscribed)
        {
            _iface.unsubscribe(&iface_state_change);
            _iface.unsubscribe(&incoming_packet);
            _subscribed = false;
        }
        _iface = value;
        mark_set!(typeof(this), "interface")();
        restart();
        return null;
    }

    final inout(ObjectRef!IPPool)[] pool() inout pure
        => _pools[];
    final const(char)[] pool(IPPool[] value...)
    {
        foreach (i, p; value)
            foreach (q; value[0 .. i])
                if (p && p is q)
                    return "pool listed twice";

        // an empty value arrives as a single null
        size_t count;
        bool same = true;
        foreach (p; value)
            if (p)
                same = same && count < _pools.length && _pools[count++].get is p;
        if (same && count == _pools.length)
            return null;
        _pools.clear();
        _pools.reserve(value.length);
        foreach (p; value)
            if (p)
                _pools.emplaceBack(p);
        mark_set!(typeof(this), "pool")();
        restart();
        return null;
    }

    final Duration lease_time() const pure
        => _lease_time;
    final void lease_time(Duration value)
    {
        _lease_time = value;
        mark_set!(typeof(this), "lease-time")();
    }

    final uint mac_limit() const pure
        => _mac_limit;
    final void mac_limit(uint value)
    {
        _mac_limit = value;
        mark_set!(typeof(this), "mac-limit")();
    }

    final bool add_default_gateway() const pure
        => _add_default_gateway;
    final void add_default_gateway(bool value)
    {
        _add_default_gateway = value;
        mark_set!(typeof(this), "add-default-gateway")();
    }

    final inout(ObjectRef!DHCPOption)[] options() inout pure
        => _options[];
    final void options(DHCPOption[] value...)
    {
        _options.clear();
        _options.reserve(value.length);
        foreach (o; value)
            _options.emplaceBack(o);
        mark_set!(typeof(this), "options")();
    }

protected:

    override bool validate() const
    {
        if (!_iface)
            return false;

        auto self = cast(DHCPServer)cast(void*)this;
        const(char)[] fault = pool_fault();
        if (fault != _config_reason[])
        {
            if (fault.length)
                self.log.warning(fault);
            self._config_reason = fault.length ? fault.make_string() : String();
            self.write_status();
        }
        return fault.length == 0;
    }

    override const(char)[] status_message() const pure
    {
        if (_config_reason[].length)
            return _config_reason[];
        return super.status_message();
    }

    override CompletionStatus startup()
    {
        if (!_iface || !_iface.running)
            return CompletionStatus.continue_;

        // Locate our IPv4 binding on the interface; without one we can't answer.
        IPAddress server_addr = find_iface_address(_iface);
        if (!server_addr)
        {
            log.warning("interface ", _iface.name, " has no IP address; cannot serve");
            return CompletionStatus.continue_;
        }
        _server_ip = server_addr.address.addr;
        _subnet_mask = prefix_to_mask(server_addr.address.prefix_len);

        if (!_subscribed)
        {
            _iface.subscribe(&incoming_packet, PacketFilter(ether_type: EtherType.ip4), null);
            _iface.subscribe(&iface_state_change);
            _subscribed = true;
        }

        // Reconcile pool reservations with the leases this server answers for.
        foreach (l; Collection!DHCPLease().values)
        {
            DHCPLease lease = l;
            if (!owns(lease))
                continue;
            foreach (i; 0 .. _pools.length)
                pool_at(i).reserve(lease.leased);
        }

        log.info("serving DHCP on ", _iface.name, " as ", _server_ip,
                 "/", server_addr.address.prefix_len,
                 _pools.length ? tconcat(" from ", _pools.length, _pools.length == 1 ? " pool" : " pools") : " (static leases only)");

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            _iface.unsubscribe(&iface_state_change);
            _iface.unsubscribe(&incoming_packet);
            _subscribed = false;
        }
        return CompletionStatus.complete;
    }

private:
    enum Duration offer_hold = 30.seconds;
    enum Duration decline_quarantine = 600.seconds;

    ObjectRef!BaseInterface _iface;

    // TODO: remove this hack and promote _iface to EthernetStation...
    EthernetStation station()
        => dyn_cast!EthernetStation(_iface.get);
    Array!(ObjectRef!IPPool) _pools;
    Duration _lease_time;       // initialised in ctor; default = 1 day
    uint _mac_limit;        // 0 = unlimited
    bool _subscribed;
    bool _add_default_gateway = true;
    Array!(ObjectRef!DHCPOption) _options;

    IPAddr _server_ip;
    IPAddr _subnet_mask;

    String _config_reason;

    void iface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    void incoming_packet(const(Packet)* pkt, BaseInterface, PacketDirection dir, void* user_data)
    {
        if (!running)
            return;
        if (pkt.type != PacketType.ethernet || pkt.eth.ether_type != EtherType.ip4)
            return;

        const(IPv4Header)* ip;
        ushort src_port, dst_port;
        const(ubyte)[] dgram;
        if (!parse_udp4(cast(const(ubyte)[])pkt.data, ip, src_port, dst_port, dgram, pkt.checksum_verified)
            || src_port != DhcpClientPort || dst_port != DhcpServerPort)
            return;
        if (dgram.length < DhcpHeader.sizeof)
            return;

        const dh = cast(const DhcpHeader*)dgram.ptr;
        if (dh.op != BootpRequest || dh.htype != HType_Ethernet || dh.hlen != 6)
            return;
        if (dh.magic[0] != 0x63 || dh.magic[1] != 0x82 || dh.magic[2] != 0x53 || dh.magic[3] != 0x63)
            return;

        DhcpParse p;
        p.options = dgram[DhcpHeader.sizeof .. $];

        DhcpMessageType msg_type;
        if (!p.message_type(msg_type))
            return;

        MACAddress client_mac;
        client_mac.b[] = dh.chaddr[0 .. 6];

        version (DebugDHCP)
            log.debug_("received ", msg_type, " from ", client_mac);

        switch (msg_type)
        {
            case DhcpMessageType.discover:
                handle_discover(*dh, client_mac, p);
                break;
            case DhcpMessageType.request:
                handle_request(*dh, client_mac, p, IPAddr(ip.dst) == _server_ip);
                break;
            case DhcpMessageType.decline:
                handle_decline(*dh, client_mac, p);
                break;
            case DhcpMessageType.release:
                handle_release(*dh, client_mac, p);
                break;
            case DhcpMessageType.inform:
                // TODO: respond with config-only ACK; needs ciaddr handling
                break;
            default:
                break;
        }
    }

    // ---- handlers ----

    void handle_discover(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p)
    {
        // an existing binding, static or dynamic, is offered again
        DHCPLease lease = find_lease(&ipv4_kind, client_mac.b[]);
        if (!lease)
        {
            if (_pools.length == 0)
            {
                version (DebugDHCP)
                    log.debug_("no pool configured; ignoring discovery from ", client_mac);
                return;
            }
            if (over_client_limit(&ipv4_kind, client_mac.b[]))
            {
                log.info("refused ", client_mac, ": at mac-limit of ", _mac_limit);
                return;
            }

            // a pool edited into a fault since startup must not issue; revalidation takes the server down
            if (pool_fault().length)
            {
                restart_deferred();
                return;
            }

            IPAddr requested;
            p.requested_address(requested);
            LeaseAddress offer = lease_address(requested);
            LeasePool from;
            if (!allocate(offer, from))
            {
                log.warning("pools exhausted; cannot offer lease to ", client_mac);
                return;
            }

            lease = create_lease(tconcat(to_ipv4(offer)), offer, client_mac.b[], from);
            if (!lease)
            {
                log.error("failed to create lease for ", client_mac);
                return;
            }
        }

        hold_offer(lease);

        const(char)[] hostname = p.hostname();
        if (hostname.length > 0)
            lease.hostname = hostname.make_string();

        send_reply(req, client_mac, lease.address, DhcpMessageType.offer);
    }

    // RFC 2131 4.3.2: SELECTING names a server, INIT-REBOOT names an address, RENEWING/REBINDING carry ciaddr;
    // a client we hold no lease for is refused only when it addressed us, a stranger's INIT-REBOOT or REBINDING gets silence
    void handle_request(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p, bool unicast)
    {
        IPAddr requested;
        p.requested_address(requested);
        IPAddr server_id;
        bool has_server_id = p.server_id(server_id);
        IPAddr ciaddr;
        ciaddr.b = req.ciaddr;

        if (has_server_id && server_id != _server_ip)
        {
            version (DebugDHCP)
                log.debug_(client_mac, " chose another DHCP server (", server_id, "); ignoring");
            return;
        }

        IPAddr target = has_server_id || ciaddr == IPAddr.any ? requested : ciaddr;
        DHCPLease lease = find_lease(&ipv4_kind, client_mac.b[]);
        if (target == IPAddr.any || !lease)
        {
            if (has_server_id || (unicast && ciaddr != IPAddr.any))
                send_nak(req, client_mac, "no lease for client");
            return;
        }
        if (lease.address != target)
        {
            send_nak(req, client_mac, "wrong address");
            return;
        }

        extend(lease);

        log.info("issued lease ", target, " to ", client_mac,
                 lease.hostname[].length ? tconcat(" (", lease.hostname[], ")") : "",
                 lease.is_static_lease() ? " (static)" : tconcat(" for ", _lease_time.as!"seconds", "s"));

        send_reply(req, client_mac, target, DhcpMessageType.ack);
    }

    void handle_decline(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p)
    {
        IPAddr declined;
        if (!p.requested_address(declined))
            return;

        if (quarantine(lease_address(declined), client_mac.b[]))
            log.warning(client_mac, " declined ", declined, "; quarantined for ", decline_quarantine.as!"seconds", "s");
    }

    void handle_release(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p)
    {
        IPAddr ciaddr;
        ciaddr.b = req.ciaddr;
        if (ciaddr == IPAddr.any)
            return;

        if (release(lease_address(ciaddr), client_mac.b[]))
            log.info(client_mac, " released ", ciaddr);
    }

    // ---- lookup / policy ----

    // each pool keeps its own reservations, so two pools sharing an address could both lease it
    const(char)[] pool_fault() const
    {
        IPAddress addr = _iface ? find_iface_address(_iface) : null;
        foreach (i, ref r; _pools[])
        {
            const IPPool p = r.get;
            if (!p)
                continue;
            const(char)[] fault;
            if (addr && (!addr.address.contains(p.start) || !addr.address.contains(p.end)))
                fault = " lies outside the interface subnet";
            foreach (j; 0 .. i)
                if (pool_at(i).overlaps(pool_at(j)))
                    fault = " overlaps an earlier pool";
            if (fault)
                return tconcat("pool ", p.name[], fault);
        }
        return null;
    }

    // a static lease is ours when it sits in our subnet; a dynamic one when one of our pools allocated it
    bool owns(const DHCPLease lease) const
    {
        if (lease.is_static_lease())
            return lease.leased.kind is &ipv4_kind && (to_ipv4(lease.leased) & _subnet_mask) == (_server_ip & _subnet_mask);
        if (const BaseObject pool = lease.source)
            foreach (ref r; _pools[])
                if (r.get is pool)
                    return true;
        return false;
    }

    LeasePool pool_at(size_t i) const
        => LeasePool(&ipv4_kind, cast(BaseObject)_pools[i].get);

    // the address asked for from whichever pool holds it free, else the first free address in pool order
    bool allocate(ref LeaseAddress address, out LeasePool from)
    {
        foreach (any; 0 .. 2)
            foreach (i; 0 .. _pools.length)
            {
                from = pool_at(i);
                if (any ? from.allocate(address) : from.reserve(address))
                    return true;
            }
        return false;
    }

    // takes over the reservation, returning it to the pool when no lease can be made
    DHCPLease create_lease(const(char)[] name, ref const LeaseAddress address, const(ubyte)[] client, ref LeasePool from)
    {
        auto leases = Collection!DHCPLease();
        DHCPLease lease = leases.alloc(leases.generate_name(name), ObjectFlags.dynamic);
        if (!lease)
        {
            from.kind.release(from.object, address);
            return null;
        }
        lease.bind(address, client, from.object);
        leases.add(lease);
        return lease;
    }

    // a fresh offer is held briefly; a committed lease keeps whatever it already has (the REQUEST may be lost)
    void hold_offer(DHCPLease lease)
    {
        if (!lease.is_static_lease() && lease.deadline < getTime() + offer_hold)
            lease.expire_in(offer_hold);
    }

    void extend(DHCPLease lease)
    {
        if (!lease.is_static_lease())
            lease.expire_in(_lease_time);
    }

    // the lease stays as the reservation's owner, unmatchable, until its quarantine runs out
    bool quarantine(ref const LeaseAddress address, const(ubyte)[] client)
    {
        DHCPLease lease = find_lease(address.kind, client, &address);
        if (!lease || lease.is_static_lease())
            return false;
        lease.declined = true;
        lease.expire_in(decline_quarantine);
        return true;
    }

    bool release(ref const LeaseAddress address, const(ubyte)[] client)
    {
        DHCPLease lease = find_lease(address.kind, client, &address);
        if (!lease || lease.is_static_lease())
            return false;
        lease.destroy();
        return true;
    }

    // a quarantined lease still owns its reservation but answers to no client
    bool matches(const DHCPLease lease, const(AddressKind)* kind, const(ubyte)[] client) const
        => lease.leased.kind is kind && lease.client == client && !lease.declined && owns(lease);

    // the client's lease on an address, else any it holds, preferring a static one
    DHCPLease find_lease(const(AddressKind)* kind, const(ubyte)[] client, const(LeaseAddress)* address = null)
    {
        DHCPLease dynamic_match;
        foreach (lease; Collection!DHCPLease().values)
        {
            if (!matches(lease, kind, client) || (address && lease.leased != *address))
                continue;
            if (address)
                return lease;
            if (lease.is_static_lease())
                return lease;
            dynamic_match = lease;
        }
        return dynamic_match;
    }

    bool over_client_limit(const(AddressKind)* kind, const(ubyte)[] client)
    {
        if (_mac_limit == 0)
            return false;
        uint count = 0;
        foreach (lease; Collection!DHCPLease().values)
            if (matches(lease, kind, client))
                ++count;
        return count >= _mac_limit;
    }

    bool user_option_set(DhcpOption code) const
    {
        foreach (ref opt_ref; _options[])
        {
            const DHCPOption opt = opt_ref.get();
            if (opt && opt.code == cast(ubyte)code)
                return true;
        }
        return false;
    }

    // ---- reply build ----

    void send_reply(ref const DhcpHeader req, MACAddress client_mac, IPAddr yiaddr, DhcpMessageType type)
    {
        DhcpBuild b;
        b.start_reply_from(req);
        b.set_yiaddr(yiaddr);
        b.set_siaddr(_server_ip);

        b.add_message_type(type);
        b.add_addr_option(DhcpOption.server_id, _server_ip);
        b.add_addr_option(DhcpOption.subnet_mask, _subnet_mask);
        if (type == DhcpMessageType.ack || type == DhcpMessageType.offer)
            b.add_uint_option(DhcpOption.lease_time, cast(uint)_lease_time.as!"seconds");

        // Auto-advertise ourselves as the gateway unless the user supplied an explicit option 3.
        if (_add_default_gateway && !user_option_set(DhcpOption.router))
            b.add_addr_option(DhcpOption.router, _server_ip);

        // User-configured options (router, dns, domain, vendor-specific, ...).
        foreach (ref opt_ref; _options[])
        {
            DHCPOption opt = opt_ref.get();
            if (!opt)
                continue;
            if (!opt.to_wire(b))
                log.warning("option '", opt.name[], "' (code=", opt.code, ") failed to encode");
        }

        if (!b.finish())
        {
            log.error(type, " to ", client_mac, " does not fit the frame; dropped");
            return;
        }
        if (!send_to_client(b, req, client_mac, yiaddr))
            log.warning("failed to transmit ", type, " to ", client_mac);
    }

    void send_nak(ref const DhcpHeader req, MACAddress client_mac, const(char)[] reason)
    {
        log.info("NAK to ", client_mac, ": ", reason);

        DhcpBuild b;
        b.start_reply_from(req);
        b.add_message_type(DhcpMessageType.nak);
        b.add_addr_option(DhcpOption.server_id, _server_ip);
        if (reason.length > 0)
            b.add_string_option(DhcpOption.message, reason);
        b.finish();

        // NAK always broadcast (RFC 2131 4.3.2).
        if (!b.transmit(station, _server_ip, IPAddr.broadcast, MACAddress.broadcast, DhcpServerPort, DhcpClientPort))
            log.warning("failed to transmit NAK to ", client_mac);
    }

    bool send_to_client(ref DhcpBuild b, ref const DhcpHeader req, MACAddress client_mac, IPAddr yiaddr)
    {
        // Honour the BROADCAST flag; otherwise unicast to chaddr.
        bool broadcast = (req.flags[0] & 0x80) != 0;

        IPAddr ciaddr;
        ciaddr.b = req.ciaddr;
        if (!broadcast && ciaddr == IPAddr.any)
        {
            // No IP yet on the client; we can still ethernet-unicast to chaddr,
            // but the IP must be the offered yiaddr so the client receives it.
            broadcast = false;
        }

        if (broadcast)
            return b.transmit(station, _server_ip, IPAddr.broadcast, MACAddress.broadcast, DhcpServerPort, DhcpClientPort);
        IPAddr ip_dst = ciaddr != IPAddr.any ? ciaddr : yiaddr;
        return b.transmit(station, _server_ip, ip_dst, client_mac, DhcpServerPort, DhcpClientPort);
    }
}


private:

IPAddress find_iface_address(const BaseInterface iface)
{
    foreach (a; Collection!IPAddress().values)
    {
        IPAddress addr = a;
        if (addr.iface is iface)
            return addr;
    }
    return null;
}


unittest
{
    auto pools = Collection!IPPool();
    auto low = pools.create("dhcp-test-low", ObjectFlags.none, NamedArgument("start", "10.9.0.10"), NamedArgument("end", "10.9.0.11"));
    auto high = pools.create("dhcp-test-high", ObjectFlags.none, NamedArgument("start", "10.9.0.20"), NamedArgument("end", "10.9.0.21"));
    auto server = Collection!DHCPServer().create("dhcp-test-server");
    assert(low && high && server);
    server.pool(low, high);
    assert(server._pools.length == 2);

    // a requested address is honoured from whichever pool holds it; a taken or foreign one falls to pool order
    BaseObject from;
    IPAddr allocate(IPAddr requested) nothrow @nogc
    {
        LeaseAddress address = lease_address(requested);
        LeasePool pool;
        bool found = server.allocate(address, pool);
        from = found ? pool.object : null;
        return found ? to_ipv4(address) : IPAddr.any;
    }
    assert(allocate(IPAddr(10, 9, 0, 21)) == IPAddr(10, 9, 0, 21) && from is high);
    assert(allocate(IPAddr(10, 9, 0, 21)) == IPAddr(10, 9, 0, 10) && from is low);
    assert(allocate(IPAddr(10, 9, 0, 99)) == IPAddr(10, 9, 0, 11) && from is low);

    // the first pool full, allocation moves to the next, and fails only when every pool is full
    assert(allocate(IPAddr.any) == IPAddr(10, 9, 0, 20) && from is high);
    assert(allocate(IPAddr.any) == IPAddr.any && from is null);

    // a dynamic lease belongs to the server through either pool, and returns its address to that pool
    auto lease = Collection!DHCPLease().create("dhcp-test-lease", ObjectFlags.dynamic,
        NamedArgument("address", IPAddr(10, 9, 0, 20)), NamedArgument("mac", MACAddress(2, 0, 0, 0, 0, 1)), NamedArgument("pool", high));
    assert(lease && server.owns(lease) && server.matches(lease, &ipv4_kind, MACAddress(2, 0, 0, 0, 0, 1).b[]));
    lease.destroy();
    assert(high.used == 1 && allocate(IPAddr.any) == IPAddr(10, 9, 0, 20) && from is high);

    // pools sharing an address are named in the fault; one pool listed twice is refused outright
    auto mid = pools.create("dhcp-test-mid", ObjectFlags.none, NamedArgument("start", "10.9.0.11"), NamedArgument("end", "10.9.0.20"));
    assert(server.pool_fault() is null);
    server.pool(low, mid);
    assert(server.pool_fault() == "pool dhcp-test-mid overlaps an earlier pool");
    assert(server.pool(high, low, high) !is null && server._pools.length == 2 && server._pools[1].get is mid);

    // a scalar value, as a saved single-pool configuration supplies, is a list of one; a list keeps its order
    Variant value = Variant("dhcp-test-low");
    assert(server.set("pool", value) && server._pools.length == 1 && server._pools[0].get is low);
    assert(allocate(IPAddr.any) == IPAddr.any);
    value = server.get("pool");
    assert(value.isArray && value.length == 1 && value[0].asString == "dhcp-test-low");
    Variant[2] names = [ Variant("dhcp-test-high"), Variant("dhcp-test-low") ];
    value = to_variant(names[]);
    assert(server.set("pool", value) && server._pools.length == 2 && server._pools[0].get is high && server._pools[1].get is low);
    value = Variant("dhcp-test-missing");
    assert(!server.set("pool", value) && server._pools.length == 2);

    // an empty value leaves the server on static leases only
    IPPool none;
    server.pool(none);
    assert(server._pools.length == 0 && allocate(IPAddr.any) == IPAddr.any);

    server.destroy();
    mid.destroy();
    high.destroy();
    low.destroy();
}

// the console hands a saved single pool over as a scalar and splits a comma-separated list in order
version (unittest)
public void test_pool_console(Application app)
{
    auto pools = Collection!IPPool();
    auto servers = Collection!DHCPServer();
    auto low = pools.create("dhcp-cli-low", ObjectFlags.none, NamedArgument("start", "10.9.0.10"), NamedArgument("end", "10.9.0.11"));
    auto high = pools.create("dhcp-cli-high", ObjectFlags.none, NamedArgument("start", "10.9.0.20"), NamedArgument("end", "10.9.0.21"));
    auto session = app.console.createSession!StringSession();
    assert(low && high && session);

    Variant value;
    app.console.execute(session, "/protocol/dhcp/server add name=dhcp-cli-scalar pool=dhcp-cli-low", value);
    app.console.execute(session, "/protocol/dhcp/server add name=dhcp-cli-list pool=dhcp-cli-high,dhcp-cli-low", value);
    app.console.execute(session, "/protocol/dhcp/server add name=dhcp-cli-twice pool=dhcp-cli-low,dhcp-cli-low", value);
    DHCPServer scalar = servers.get("dhcp-cli-scalar"), list = servers.get("dhcp-cli-list");
    assert(scalar && scalar._pools.length == 1 && scalar._pools[0].get is low);
    assert(list && list._pools.length == 2 && list._pools[0].get is high && list._pools[1].get is low);
    value = list.get("pool");
    assert(value.isArray && value.length == 2 && value[0].asString == "dhcp-cli-high" && value[1].asString == "dhcp-cli-low");
    assert(!servers.get("dhcp-cli-twice"));

    app.console.execute(session, "/protocol/dhcp/server set dhcp-cli-list pool=dhcp-cli-low,dhcp-cli-high", value);
    assert(list._pools.length == 2 && list._pools[0].get is low && list._pools[1].get is high);

    scalar.destroy();
    list.destroy();
    high.destroy();
    low.destroy();
    app.console.destroy_session(session);
    Collection!Session().update_all();
}

unittest
{
    static class Link : EthernetStation
    {
        enum type_name = "dhcp-server-test-link";
    nothrow @nogc:

        Array!ubyte sent;
        MACAddress sent_to;

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
        }
        override void medium_tx(Packet* packet)
        {
            assert(sent.empty && packet.eth.ether_type == EtherType.ip4);
            sent = cast(const(ubyte)[])packet.data;
            sent_to = packet.eth.dst;
            packet_free(packet);
        }
        void receive(const(ubyte)[] frame, MACAddress src)
        {
            StackPacket p;
            p.init!Ethernet(frame) = Ethernet(MACAddress.broadcast, src, EtherType.ip4);
            dispatch(&p.packet);
        }
    }

    enum server_ip = IPAddr(10, 9, 1, 1);
    static IPAddr host(ubyte n) nothrow @nogc
        => IPAddr(10, 9, 1, n);
    static MACAddress client(ubyte n) nothrow @nogc
        => MACAddress(2, 0, 0, 0, 1, n);

    auto pool = Collection!IPPool().create("dhcp-wire-pool", ObjectFlags.none, NamedArgument("start", host(10)), NamedArgument("end", host(13)));
    auto link = Collection!Link().create("dhcp-wire-link");
    auto address = Collection!IPAddress().create("dhcp-wire-address", ObjectFlags.none,
        NamedArgument("address", IPNetworkAddress(server_ip, 24)), NamedArgument("interface", cast(BaseInterface)link));
    auto fixed = Collection!DHCPLease().create("dhcp-wire-fixed", ObjectFlags.none, NamedArgument("address", host(13)), NamedArgument("mac", client(9)));
    auto foreign = Collection!DHCPLease().create("dhcp-wire-foreign", ObjectFlags.none, NamedArgument("address", IPAddr(10, 9, 2, 13)), NamedArgument("mac", client(8)));
    auto server = Collection!DHCPServer().create("dhcp-wire-server", ObjectFlags.none,
        NamedArgument("interface", cast(BaseInterface)link), NamedArgument("pool", "dhcp-wire-pool"), NamedArgument("lease-time", 3600.seconds));
    assert(pool && link && address && fixed && foreign && server && server.running);
    assert(pool.used == 1, "a static lease reserves its address in the pool");

    static void settle() nothrow @nogc
    {
        foreach (_; 0 .. 8)
            Collection!DHCPServer().update_all();
    }

    static struct Request
    {
        DhcpMessageType type;
        MACAddress mac;
        IPAddr requested, server_id, ciaddr;
        IPAddr dst = IPAddr.broadcast;
        bool broadcast;
    }

    enum silent = cast(DhcpMessageType)0;
    enum uint xid = 0x12345678;
    IPAddr yiaddr, ip_dst;

    DhcpMessageType exchange(Request r) nothrow @nogc
    {
        DhcpBuild b;
        b.start(BootpRequest, r.mac, xid, 0, r.broadcast);
        b.set_ciaddr(r.ciaddr);
        b.add_message_type(r.type);
        if (r.requested != IPAddr.any)
            b.add_addr_option(DhcpOption.requested_address, r.requested);
        if (r.server_id != IPAddr.any)
            b.add_addr_option(DhcpOption.server_id, r.server_id);
        assert(b.finish());

        link.sent.clear();
        link.receive(b.frame(r.ciaddr, r.dst, DhcpClientPort, DhcpServerPort), r.mac);
        if (link.sent.empty)
            return silent;

        const(IPv4Header)* ip;
        ushort src_port, dst_port;
        const(ubyte)[] dgram;
        assert(parse_udp4(link.sent[], ip, src_port, dst_port, dgram) && src_port == DhcpServerPort && dst_port == DhcpClientPort);
        auto dh = cast(const DhcpHeader*)dgram.ptr;
        assert(dh.op == BootpReply && dh.xid == [0x12, 0x34, 0x56, 0x78] && dh.chaddr[0 .. 6] == r.mac.b[]);
        assert(IPAddr(ip.src) == server_ip);
        yiaddr = IPAddr(dh.yiaddr);
        ip_dst = IPAddr(ip.dst);

        DhcpParse p;
        p.options = dgram[DhcpHeader.sizeof .. $];
        DhcpMessageType type;
        IPAddr value;
        assert(p.message_type(type) && p.server_id(value) && value == server_ip);
        if (type == DhcpMessageType.nak)
        {
            assert(ip_dst == IPAddr.broadcast && link.sent_to == MACAddress.broadcast && yiaddr == IPAddr.any);
            return type;
        }
        uint lease_time;
        assert(p.subnet_mask(value) && value == IPAddr(255, 255, 255, 0));
        assert(p.router(value) && value == server_ip);
        assert(p.uint_option(DhcpOption.lease_time, lease_time) && lease_time == 3600);
        return type;
    }

    DhcpMessageType discover(MACAddress mac, IPAddr requested = IPAddr.any, bool broadcast = false) nothrow @nogc
        => exchange(Request(type: DhcpMessageType.discover, mac: mac, requested: requested, broadcast: broadcast));
    DhcpMessageType select(MACAddress mac, IPAddr requested, IPAddr server_id = server_ip) nothrow @nogc
        => exchange(Request(type: DhcpMessageType.request, mac: mac, requested: requested, server_id: server_id));
    DhcpMessageType reboot(MACAddress mac, IPAddr requested) nothrow @nogc
        => exchange(Request(type: DhcpMessageType.request, mac: mac, requested: requested));
    DhcpMessageType renew(MACAddress mac, IPAddr ciaddr) nothrow @nogc
        => exchange(Request(type: DhcpMessageType.request, mac: mac, ciaddr: ciaddr, dst: server_ip));
    DhcpMessageType rebind(MACAddress mac, IPAddr ciaddr) nothrow @nogc
        => exchange(Request(type: DhcpMessageType.request, mac: mac, ciaddr: ciaddr));
    DhcpMessageType decline(MACAddress mac, IPAddr requested) nothrow @nogc
        => exchange(Request(type: DhcpMessageType.decline, mac: mac, requested: requested, server_id: server_ip));
    DhcpMessageType release(MACAddress mac, IPAddr ciaddr) nothrow @nogc
        => exchange(Request(type: DhcpMessageType.release, mac: mac, ciaddr: ciaddr, server_id: server_ip, dst: server_ip));

    static DHCPLease lease(const(char)[] name) nothrow @nogc
        => Collection!DHCPLease().get(name);
    static bool expires_within(DHCPLease l, Duration least, Duration most) nothrow @nogc
        => l.deadline >= getTime() + least && l.deadline <= getTime() + most;

    alias T = DhcpMessageType;
    immutable a = client(1), b = client(2), c = client(3), stranger = client(4);

    // discover: a short hold on a fresh offer, addressed by the broadcast flag, and stable when repeated
    assert(discover(a) == T.offer && yiaddr == host(10) && ip_dst == host(10) && link.sent_to == a);
    assert(pool.used == 2 && expires_within(lease("10.9.1.10"), 20.seconds, 30.seconds));
    assert(discover(a, host(12), true) == T.offer && yiaddr == host(10) && ip_dst == IPAddr.broadcast && link.sent_to == MACAddress.broadcast);
    assert(pool.used == 2);

    // request: only the server chosen binds, and only the address offered
    assert(select(a, host(10), host(2)) == silent && expires_within(lease("10.9.1.10"), 20.seconds, 30.seconds));
    assert(select(a, host(11)) == T.nak);
    assert(select(stranger, host(10)) == T.nak);
    assert(select(a, host(10)) == T.ack && yiaddr == host(10) && link.sent_to == a);
    assert(expires_within(lease("10.9.1.10"), 3590.seconds, 3600.seconds));
    assert(discover(a) == T.offer && expires_within(lease("10.9.1.10"), 3590.seconds, 3600.seconds));
    assert(reboot(a, host(10)) == T.ack && reboot(a, host(11)) == T.nak && reboot(stranger, host(10)) == silent);

    // renew: the binding extends, a stranger is refused only when it addressed the server
    lease("10.9.1.10").expire_in(60.seconds);
    assert(renew(a, host(10)) == T.ack && yiaddr == host(10) && ip_dst == host(10));
    assert(expires_within(lease("10.9.1.10"), 3590.seconds, 3600.seconds));
    lease("10.9.1.10").expire_in(60.seconds);
    assert(rebind(a, host(10)) == T.ack && expires_within(lease("10.9.1.10"), 3590.seconds, 3600.seconds));
    assert(renew(a, host(11)) == T.nak && renew(stranger, host(10)) == T.nak && rebind(stranger, host(10)) == silent);

    // decline: only the holder can, and the address stays out of the pool while the client moves on
    assert(discover(b, host(11)) == T.offer && yiaddr == host(11) && select(b, host(11)) == T.ack);
    assert(decline(stranger, host(11)) == silent && !lease("10.9.1.11").declined);
    assert(decline(b, host(11)) == silent && lease("10.9.1.11").declined);
    assert(expires_within(lease("10.9.1.11"), 590.seconds, 600.seconds) && pool.used == 3);
    assert(renew(b, host(11)) == T.nak);
    assert(discover(b, host(11)) == T.offer && yiaddr == host(12) && pool.used == 4);
    assert(discover(c) == silent, "every address is leased, quarantined or static");

    // release: only the holder can, and the address is free for the next client
    assert(release(stranger, host(10)) == silent && pool.used == 4);
    assert(release(a, host(10)) == silent && pool.used == 3 && !lease("10.9.1.10"));
    assert(renew(a, host(10)) == T.nak);
    assert(discover(c) == T.offer && yiaddr == host(10));

    // a quarantine that runs out returns the address
    lease("10.9.1.11").destroy();
    assert(pool.used == 3 && discover(a) == T.offer && yiaddr == host(11));

    // static: offered only to its owner, never shortened, declined or released; one outside the subnet is not ours
    assert(discover(client(9)) == T.offer && yiaddr == host(13) && select(client(9), host(13)) == T.ack);
    assert(decline(client(9), host(13)) == silent && !fixed.declined);
    assert(release(client(9), host(13)) == silent && lease("dhcp-wire-fixed") is fixed);
    assert(renew(client(9), host(13)) == T.ack);
    assert(renew(client(8), IPAddr(10, 9, 2, 13)) == T.nak);

    // a restart keeps the bindings and their reservations
    server.restart();
    settle();
    assert(server.running && pool.used == 4 && renew(c, host(10)) == T.ack);

    static immutable string[3] bound = [ "10.9.1.10", "10.9.1.11", "10.9.1.12" ];
    foreach (name; bound)
        lease(name).destroy();
    assert(pool.used == 1);

    // a pool at fault keeps the server down, and the status property follows the fault from one pool to another
    auto pools = Collection!IPPool();
    auto first = pools.create("dhcp-wire-first", ObjectFlags.none, NamedArgument("start", host(20)), NamedArgument("end", host(20)));
    auto second = pools.create("dhcp-wire-second", ObjectFlags.none, NamedArgument("start", host(30)), NamedArgument("end", host(30)));
    auto outside = pools.create("dhcp-wire-outside", ObjectFlags.none, NamedArgument("start", IPAddr(10, 9, 2, 5)), NamedArgument("end", IPAddr(10, 9, 2, 5)));
    auto beyond = pools.create("dhcp-wire-beyond", ObjectFlags.none, NamedArgument("start", IPAddr(10, 9, 3, 5)), NamedArgument("end", IPAddr(10, 9, 3, 5)));
    assert(first && second && outside && beyond);
    server.pool(first, outside);
    settle();
    assert(!server.running && server.get("status").asString == "pool dhcp-wire-outside lies outside the interface subnet");
    assert(discover(a) == silent);
    server.pool(first, beyond);
    settle();
    assert(!server.running && server.get("status").asString == "pool dhcp-wire-beyond lies outside the interface subnet");
    server.pool(first, second);
    settle();
    assert(server.running && server.get("status").asString != "pool dhcp-wire-beyond lies outside the interface subnet");

    // two clients are served from the two pools in order, and a third is refused with both full
    assert(discover(a) == T.offer && yiaddr == host(20) && select(a, host(20)) == T.ack && renew(a, host(20)) == T.ack);
    assert(discover(b) == T.offer && yiaddr == host(30) && select(b, host(30)) == T.ack && renew(b, host(30)) == T.ack);
    assert(lease("10.9.1.20").pool is first && lease("10.9.1.30").pool is second);
    assert(discover(c) == silent && first.used == 1 && second.used == 1);

    // startup marks the leases of every pool again after the pools lose their reservations
    assert(first.start(host(20)) is null && second.start(host(30)) is null && first.used == 0 && second.used == 0);
    server.restart();
    settle();
    assert(server.running && first.used == 1 && second.used == 1);

    // a release returns each address to its own pool, where the next client finds it
    assert(release(a, host(20)) == silent && first.used == 0 && second.used == 1);
    assert(release(b, host(30)) == silent && first.used == 0 && second.used == 0);
    assert(discover(c, host(30)) == T.offer && yiaddr == host(30) && lease("10.9.1.30").pool is second && first.used == 0);

    // a range edited over a pool that holds a lease stops the running server before it issues from either
    assert(first.end(host(30)) is null);
    assert(discover(a) == silent && first.used == 0 && !lease("10.9.1.20"));
    settle();
    assert(!server.running && server.get("status").asString == "pool dhcp-wire-second overlaps an earlier pool");
    assert(first.end(host(20)) is null);
    settle();
    assert(server.running && discover(a) == T.offer && yiaddr == host(20));

    lease("10.9.1.20").destroy();
    lease("10.9.1.30").destroy();
    server.destroy();
    beyond.destroy();
    outside.destroy();
    second.destroy();
    first.destroy();
    fixed.destroy();
    foreign.destroy();
    address.destroy();
    link.destroy();
    pool.destroy();
}
