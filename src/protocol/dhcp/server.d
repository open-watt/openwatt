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
            foreach (ref r; _pools[])
                if (IPPool p = r.get)
                    p.reserve(lease.address);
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
        DHCPLease lease = find_lease_for_mac(client_mac);
        IPAddr offer;

        if (lease)
        {
            // Existing binding (static or dynamic): re-offer same address.
            offer = lease.address;
        }
        else
        {
            if (_pools.length == 0)
            {
                version (DebugDHCP)
                    log.debug_("no pool configured; ignoring discovery from ", client_mac);
                return;
            }
            if (over_mac_limit(client_mac))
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
            IPPool from;
            offer = allocate(requested, from);
            if (offer == IPAddr.any)
            {
                log.warning("pools exhausted; cannot offer lease to ", client_mac);
                return;
            }

            const(char)[] lease_name = Collection!DHCPLease().generate_name(addr_string(offer));
            lease = Collection!DHCPLease().create(
                lease_name,
                ObjectFlags.dynamic,
                NamedArgument("address", offer),
                NamedArgument("mac", client_mac),
                NamedArgument("pool", from));
            if (!lease)
            {
                from.release(offer);
                log.error("failed to create lease for ", client_mac);
                return;
            }
        }

        // Hold a fresh offer briefly; a committed lease keeps whatever it already has (the REQUEST may be lost)
        if (!lease.is_static_lease() && lease.deadline < getTime() + offer_hold)
            lease.expire_in(offer_hold);

        const(char)[] hostname = p.hostname();
        if (hostname.length > 0)
            lease.hostname = hostname.make_string();

        send_reply(req, client_mac, offer, DhcpMessageType.offer);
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
        DHCPLease lease = find_lease_for_mac(client_mac);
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

        // Bind / extend.
        if (!lease.is_static_lease())
            lease.expire_in(_lease_time);

        log.info("issued lease ", target, " to ", client_mac,
                 lease.hostname[].length ? tconcat(" (", lease.hostname[], ")") : "",
                 lease.is_static_lease() ? " (static)" : tconcat(" for ", _lease_time.as!"seconds", "s"));

        send_reply(req, client_mac, target, DhcpMessageType.ack);
    }

    // the lease stays as the reservation's owner, unmatchable, until its quarantine runs out
    void handle_decline(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p)
    {
        IPAddr declined;
        if (!p.requested_address(declined))
            return;

        DHCPLease lease = find_lease_for_addr_and_mac(declined, client_mac);
        if (!lease || lease.is_static_lease())
            return;

        log.warning(client_mac, " declined ", declined, "; quarantined for ", decline_quarantine.as!"seconds", "s");
        lease.declined = true;
        lease.expire_in(decline_quarantine);
    }

    void handle_release(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p)
    {
        IPAddr ciaddr;
        ciaddr.b = req.ciaddr;
        if (ciaddr == IPAddr.any)
            return;

        DHCPLease lease = find_lease_for_addr_and_mac(ciaddr, client_mac);
        if (!lease || lease.is_static_lease())
            return;

        log.info(client_mac, " released ", ciaddr);
        lease.destroy();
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
            foreach (ref o; _pools[][0 .. i])
            {
                const IPPool q = o.get;
                if (q && p.start <= q.end && q.start <= p.end)
                    fault = " overlaps an earlier pool";
            }
            if (fault)
                return tconcat("pool ", p.name[], fault);
        }
        return null;
    }

    // a static lease is ours when it sits in our subnet; a dynamic one when one of our pools allocated it
    bool owns(const DHCPLease lease) const
    {
        if (lease.is_static_lease())
            return (lease.address & _subnet_mask) == (_server_ip & _subnet_mask);
        if (const IPPool pool = lease.pool)
            foreach (ref r; _pools[])
                if (r.get is pool)
                    return true;
        return false;
    }

    // the requested address from whichever pool holds it free, else the first free address in pool order
    IPAddr allocate(IPAddr requested, out IPPool from)
    {
        foreach (ref r; _pools[])
        {
            IPPool p = r.get;
            if (p && requested != IPAddr.any && p.reserve(requested))
            {
                from = p;
                return requested;
            }
        }
        foreach (ref r; _pools[])
        {
            IPPool p = r.get;
            IPAddr addr = p ? p.allocate() : IPAddr.any;
            if (addr != IPAddr.any)
            {
                from = p;
                return addr;
            }
        }
        return IPAddr.any;
    }

    // a quarantined lease still owns its reservation but answers to no client
    bool matches(const DHCPLease lease, MACAddress mac) const
        => lease.mac == mac && !lease.declined && owns(lease);

    DHCPLease find_lease_for_mac(MACAddress mac)
    {
        // Prefer static leases (long-lived bindings) over dynamic ones.
        DHCPLease dynamic_match;
        foreach (l; Collection!DHCPLease().values)
        {
            DHCPLease lease = l;
            if (!matches(lease, mac))
                continue;
            if (lease.is_static_lease())
                return lease;
            dynamic_match = lease;
        }
        return dynamic_match;
    }

    DHCPLease find_lease_for_addr_and_mac(IPAddr addr, MACAddress mac)
    {
        foreach (l; Collection!DHCPLease().values)
        {
            DHCPLease lease = l;
            if (lease.address == addr && matches(lease, mac))
                return lease;
        }
        return null;
    }

    bool over_mac_limit(MACAddress mac)
    {
        if (_mac_limit == 0)
            return false;
        uint count = 0;
        foreach (l; Collection!DHCPLease().values)
        {
            DHCPLease lease = l;
            if (matches(lease, mac))
                ++count;
        }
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

const(char)[] addr_string(IPAddr a)
{
    return tconcat(a);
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
    IPPool from;
    assert(server.allocate(IPAddr(10, 9, 0, 21), from) == IPAddr(10, 9, 0, 21) && from is high);
    assert(server.allocate(IPAddr(10, 9, 0, 21), from) == IPAddr(10, 9, 0, 10) && from is low);
    assert(server.allocate(IPAddr(10, 9, 0, 99), from) == IPAddr(10, 9, 0, 11) && from is low);

    // the first pool full, allocation moves to the next, and fails only when every pool is full
    assert(server.allocate(IPAddr.any, from) == IPAddr(10, 9, 0, 20) && from is high);
    assert(server.allocate(IPAddr.any, from) == IPAddr.any && from is null);

    // a dynamic lease belongs to the server through either pool, and returns its address to that pool
    auto lease = Collection!DHCPLease().create("dhcp-test-lease", ObjectFlags.dynamic,
        NamedArgument("address", IPAddr(10, 9, 0, 20)), NamedArgument("mac", MACAddress(2, 0, 0, 0, 0, 1)), NamedArgument("pool", high));
    assert(lease && server.owns(lease) && server.matches(lease, MACAddress(2, 0, 0, 0, 0, 1)));
    lease.destroy();
    assert(high.used == 1 && server.allocate(IPAddr.any, from) == IPAddr(10, 9, 0, 20) && from is high);

    // pools sharing an address are named in the fault; one pool listed twice is refused outright
    auto mid = pools.create("dhcp-test-mid", ObjectFlags.none, NamedArgument("start", "10.9.0.11"), NamedArgument("end", "10.9.0.20"));
    assert(server.pool_fault() is null);
    server.pool(low, mid);
    assert(server.pool_fault() == "pool dhcp-test-mid overlaps an earlier pool");
    assert(server.pool(high, low, high) !is null && server._pools.length == 2 && server._pools[1].get is mid);

    // a scalar value, as a saved single-pool configuration supplies, is a list of one; a list keeps its order
    Variant value = Variant("dhcp-test-low");
    assert(server.set("pool", value) && server._pools.length == 1 && server._pools[0].get is low);
    assert(server.allocate(IPAddr.any, from) == IPAddr.any);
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
    assert(server._pools.length == 0 && server.allocate(IPAddr.any, from) == IPAddr.any);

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
        enum type_name = "dhcp-test-link";
    nothrow @nogc:

        ~this() {}
        Array!ubyte sent;
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
        }
        override void medium_tx(Packet* packet)
        {
            sent = cast(const(ubyte)[])packet.data;
            packet_free(packet);
        }
    }

    enum IPAddr server_ip = IPAddr(10, 9, 1, 1), first = IPAddr(10, 9, 1, 10), second = IPAddr(10, 9, 1, 20);
    Link link = Collection!Link().create("dhcp-test-link");
    IPAddress address = Collection!IPAddress().create("dhcp-test-address", ObjectFlags.none,
        NamedArgument("address", IPNetworkAddress(server_ip, 24)), NamedArgument("interface", cast(BaseInterface)link));
    auto pools = Collection!IPPool();
    auto a = pools.create("dhcp-test-a", ObjectFlags.none, NamedArgument("start", first), NamedArgument("end", first));
    auto b = pools.create("dhcp-test-b", ObjectFlags.none, NamedArgument("start", second), NamedArgument("end", second));
    auto outside = pools.create("dhcp-test-outside", ObjectFlags.none, NamedArgument("start", IPAddr(10, 9, 2, 5)), NamedArgument("end", IPAddr(10, 9, 2, 5)));
    auto beyond = pools.create("dhcp-test-beyond", ObjectFlags.none, NamedArgument("start", IPAddr(10, 9, 3, 5)), NamedArgument("end", IPAddr(10, 9, 3, 5)));
    auto server = Collection!DHCPServer().create("dhcp-test-served", ObjectFlags.none, NamedArgument("interface", cast(BaseInterface)link));
    assert(link && address && a && b && outside && beyond && server);

    void settle()
    {
        foreach (_; 0 .. 8)
            Collection!DHCPServer().update_all();
    }

    // a pool at fault keeps the server down, and the status property follows the fault from one pool to another
    server.pool(a, outside);
    settle();
    assert(!server.running && server.get("status").asString == "pool dhcp-test-outside lies outside the interface subnet");
    server.pool(a, beyond);
    settle();
    assert(!server.running && server.get("status").asString == "pool dhcp-test-beyond lies outside the interface subnet");
    server.pool(a, b);
    settle();
    assert(server.running && server.get("status").asString != "pool dhcp-test-beyond lies outside the interface subnet");

    DhcpMessageType exchange(DhcpMessageType type, MACAddress mac, IPAddr requested, IPAddr ciaddr, out IPAddr yiaddr)
    {
        DhcpBuild msg;
        msg.start(BootpRequest, mac, 1, 0, true);
        msg.set_ciaddr(ciaddr);
        msg.add_message_type(type);
        if (requested != IPAddr.any)
        {
            msg.add_addr_option(DhcpOption.requested_address, requested);
            msg.add_addr_option(DhcpOption.server_id, server_ip);
        }
        assert(msg.finish());
        StackPacket request;
        ref eth = request.init!Ethernet(msg.frame(ciaddr, ciaddr == IPAddr.any ? IPAddr.broadcast : server_ip, DhcpClientPort, DhcpServerPort));
        eth.src = mac;
        eth.dst = MACAddress.broadcast;
        eth.ether_type = EtherType.ip4;
        link.sent.clear();
        server.incoming_packet(&request.packet, link, PacketDirection.incoming, null);

        const(IPv4Header)* ip;
        ushort src_port, dst_port;
        const(ubyte)[] dgram;
        DhcpMessageType reply;
        if (link.sent.length == 0 || !parse_udp4(link.sent[], ip, src_port, dst_port, dgram))
            return reply;
        yiaddr.b = (cast(const DhcpHeader*)dgram.ptr).yiaddr;
        DhcpParse options;
        options.options = dgram[DhcpHeader.sizeof .. $];
        assert(options.message_type(reply));
        return reply;
    }

    // two clients are served from the two pools in order, and a third is refused with both full
    enum MACAddress[3] client = [ MACAddress(2, 0, 0, 0, 1, 1), MACAddress(2, 0, 0, 0, 1, 2), MACAddress(2, 0, 0, 0, 1, 3) ];
    static immutable IPAddr[2] leased = [ first, second ];
    IPAddr yiaddr;
    foreach (i; 0 .. 2)
    {
        assert(exchange(DhcpMessageType.discover, client[i], IPAddr.any, IPAddr.any, yiaddr) == DhcpMessageType.offer && yiaddr == leased[i]);
        assert(exchange(DhcpMessageType.request, client[i], leased[i], IPAddr.any, yiaddr) == DhcpMessageType.ack && yiaddr == leased[i]);
        DHCPLease lease = server.find_lease_for_mac(client[i]);
        assert(lease && lease.address == leased[i] && lease.pool is (i ? b : a) && lease.deadline > getTime() + 3600.seconds);

        // a renewal extends the binding
        lease.expire_in(60.seconds);
        assert(exchange(DhcpMessageType.request, client[i], IPAddr.any, leased[i], yiaddr) == DhcpMessageType.ack && yiaddr == leased[i]);
        assert(lease.deadline > getTime() + 3600.seconds);
    }
    exchange(DhcpMessageType.discover, client[2], IPAddr.any, IPAddr.any, yiaddr);
    assert(link.sent.length == 0 && a.used == 1 && b.used == 1);

    // startup marks the leases of every pool again after the pools lose their reservations
    assert(a.start(first) is null && b.start(second) is null && a.used == 0 && b.used == 0);
    server.restart();
    settle();
    assert(server.running && a.is_allocated(first) && b.is_allocated(second) && a.used == 1 && b.used == 1);

    // a release returns each address to its own pool, where the next client finds it
    foreach (i; 0 .. 2)
    {
        exchange(DhcpMessageType.release, client[i], IPAddr.any, leased[i], yiaddr);
        assert(link.sent.length == 0 && (i ? b : a).used == 0 && (i ? a : b).used == 1 - i);
    }
    assert(exchange(DhcpMessageType.discover, client[2], second, IPAddr.any, yiaddr) == DhcpMessageType.offer && yiaddr == second);
    assert(server.find_lease_for_mac(client[2]).pool is b && a.used == 0);

    // a range edited over a pool that holds a lease stops the running server before it issues from either
    assert(a.end(second) is null);
    exchange(DhcpMessageType.discover, client[0], IPAddr.any, IPAddr.any, yiaddr);
    assert(link.sent.length == 0 && a.used == 0 && !server.find_lease_for_mac(client[0]));
    settle();
    assert(!server.running && server.get("status").asString == "pool dhcp-test-b overlaps an earlier pool");
    assert(a.end(first) is null);
    settle();
    assert(server.running);
    assert(exchange(DhcpMessageType.discover, client[0], IPAddr.any, IPAddr.any, yiaddr) == DhcpMessageType.offer && yiaddr == first);

    server.find_lease_for_mac(client[0]).destroy();
    server.find_lease_for_mac(client[2]).destroy();
    server.destroy();
    beyond.destroy();
    outside.destroy();
    b.destroy();
    a.destroy();
    address.destroy();
    link.destroy();
}
