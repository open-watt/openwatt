module protocol.dhcp.server;

version (dhcp_server):

import urt.array;
import urt.lifetime;
import urt.log;
import urt.mem.temp : tconcat;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;

import protocol.dhcp.lease;
import protocol.dhcp.option;
import protocol.dhcp.server_ipv4 : ipv4_kind;
import protocol.ip.pool;

import router.iface;
import router.iface.ethernet;

version (unittest)
{
    import manager : Application;
    import manager.console : Session, StringSession;
    import manager.expression : NamedArgument;
    import manager.value : to_variant;
    import protocol.dhcp.message;
    import protocol.dhcp.server_ipv4;
    import protocol.ip : IPv4Header, parse_udp4;
    import protocol.ip.address;
    import router.iface.mac;
    import router.iface.packet;
    import urt.inet;
    import urt.mem.alloc : alloc, free;
    import urt.variant : Variant;
}

nothrow @nogc:


// Speaks one protocol to clients on the server's interface, and answers for the addresses it can serve there.
abstract class DHCPFrontEnd
{
nothrow @nogc:

    // false while the interface lacks what it needs to serve
    abstract bool start();
    abstract void stop();
    abstract bool on_network(ref const LeaseAddress address) const;
    // completes "pool <name>", or null for a pool it can serve or that belongs to another protocol
    abstract const(char)[] pool_fault(const BaseObject pool) const;
    abstract void dispose();

protected:
    DHCPServer server;

    // read settings through this: on a mutable server, an argumentless `pool` or `options` is the setter, and clears it
    const(DHCPServer) config() const pure
        => server;

private:
    DHCPFrontEnd next;
    bool started;
}

struct FrontEndType
{
    DHCPFrontEnd function() nothrow @nogc create;
    FrontEndType* next;
}

// servers created afterwards carry the front-end
void register_front_end(ref FrontEndType type)
{
    for (auto t = g_front_end_types; t; t = t.next)
        if (t is &type)
            return;
    type.next = g_front_end_types;
    g_front_end_types = &type;
}


final class DHCPServer : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("pool", pool),
                                 Prop!("lease-time", lease_time),
                                 Prop!("mac-limit", mac_limit),
                                 Prop!("add-default-gateway", add_default_gateway),
                                 Prop!("options", options));
nothrow @nogc:

    ~this()
    {
        while (_front_ends)
        {
            DHCPFrontEnd f = _front_ends;
            _front_ends = f.next;
            f.dispose();
        }
    }

    enum type_name = "dhcp-server";
    enum path = "/protocol/dhcp/server";
    enum collection_id = CollectionType.dhcp_server;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DHCPServer, id, flags);
        _lease_time = (24 * 60 * 60).seconds;
        for (auto type = g_front_end_types; type; type = type.next)
            if (DHCPFrontEnd f = type.create())
            {
                f.server = this;
                f.next = _front_ends;
                _front_ends = f;
            }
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
        unsubscribe();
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

    // Lease operations, for the front-ends...

    enum Duration decline_quarantine = 600.seconds;

    // each pool keeps its own reservations, so two pools sharing an address could both lease it
    const(char)[] pool_fault() const
    {
        foreach (i, ref r; _pools[])
        {
            const BaseObject p = r.get;
            if (!p)
                continue;
            const(char)[] fault;
            for (DHCPFrontEnd f = front_ends; f; f = f.next)
                if (const(char)[] reason = f.pool_fault(p))
                    fault = reason;
            foreach (j; 0 .. i)
                if (pool_at(i).overlaps(pool_at(j)))
                    fault = " overlaps an earlier pool";
            if (fault)
                return tconcat("pool ", p.name[], fault);
        }
        return null;
    }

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

        if (!start_front_ends())
            return CompletionStatus.continue_;

        _iface.subscribe(&iface_state_change);
        _subscribed = true;
        return CompletionStatus.complete;
    }

    // a front-end that could not start with the others joins once it can
    override void update()
    {
        start_front_ends();
    }

    override CompletionStatus shutdown()
    {
        unsubscribe();
        return CompletionStatus.complete;
    }

private:
    enum Duration offer_hold = 30.seconds;

    ObjectRef!BaseInterface _iface;
    Array!(ObjectRef!IPPool) _pools;
    Duration _lease_time;       // initialised in ctor; default = 1 day
    uint _mac_limit;        // 0 = unlimited
    bool _subscribed;
    bool _add_default_gateway = true;
    Array!(ObjectRef!DHCPOption) _options;

    DHCPFrontEnd _front_ends;
    String _config_reason;

    // true when any started
    bool start_front_ends()
    {
        bool any;
        for (DHCPFrontEnd f = _front_ends; f; f = f.next)
            if (!f.started && f.start())
                any = f.started = true;
        if (!any)
            return false;

        // Reconcile pool reservations with the leases this server answers for.
        foreach (l; Collection!DHCPLease().values)
        {
            DHCPLease lease = l;
            if (!owns(lease))
                continue;
            foreach (i; 0 .. _pools.length)
                pool_at(i).reserve(lease.leased);
        }
        return true;
    }

    void unsubscribe()
    {
        if (!_subscribed)
            return;
        for (DHCPFrontEnd f = _front_ends; f; f = f.next)
        {
            if (f.started)
                f.stop();
            f.started = false;
        }
        _iface.unsubscribe(&iface_state_change);
        _subscribed = false;
    }

    void iface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    // a static lease is ours when a started front-end finds it on its network; a dynamic one when one of our pools allocated it
    bool owns(const DHCPLease lease) const
    {
        if (lease.is_static_lease())
        {
            for (DHCPFrontEnd f = front_ends; f; f = f.next)
                if (f.started && f.on_network(lease.leased))
                    return true;
            return false;
        }
        if (const BaseObject pool = lease.source)
            foreach (ref r; _pools[])
                if (r.get is pool)
                    return true;
        return false;
    }

    // a quarantined lease still owns its reservation but answers to no client
    bool matches(const DHCPLease lease, const(AddressKind)* kind, const(ubyte)[] client) const
        => lease.leased.kind is kind && lease.client == client && !lease.declined && owns(lease);

    DHCPFrontEnd front_ends() const
        => cast(DHCPFrontEnd)_front_ends;

    LeasePool pool_at(size_t i) const
        => LeasePool(&ipv4_kind, cast(BaseObject)_pools[i].get);
}


private:

__gshared FrontEndType* g_front_end_types;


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

    register_front_end(ipv4_front_end);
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

unittest
{
    static class Port : EthernetStation
    {
        enum type_name = "dhcp-server-test-port";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Port, id, flags);
            _state = State.running;
        }
        override void medium_tx(Packet* packet)
        {
            packet_free(packet);
        }
    }

    static struct Probe
    {
        bool ready;
        uint starts, stops;
    }
    __gshared Probe[2] probes;
    __gshared FrontEndType[2] types;

    // the second answers for every address
    static class Fake : DHCPFrontEnd
    {
    nothrow @nogc:
        Probe* probe;

        override bool start()
        {
            if (probe.ready)
                ++probe.starts;
            return probe.ready;
        }
        override void stop()
        {
            ++probe.stops;
        }
        override bool on_network(ref const LeaseAddress) const
        {
            assert(probe.starts == probe.stops + 1, "asked while stopped");
            return probe is &probes[1];
        }
        override const(char)[] pool_fault(const BaseObject) const
            => null;
        override void dispose()
        {
            free(this);
        }
    }
    static DHCPFrontEnd fake(size_t i)() nothrow @nogc
    {
        Fake f = alloc!Fake();
        f.probe = &probes[i];
        return f;
    }

    FrontEndType* registered = g_front_end_types;
    g_front_end_types = null;
    scope(exit) g_front_end_types = registered;
    types[0].create = &fake!0;
    types[1].create = &fake!1;
    register_front_end(types[0]);
    register_front_end(types[1]);

    static void settle() nothrow @nogc
    {
        foreach (_; 0 .. 8)
            Collection!DHCPServer().update_all();
    }

    auto pool = Collection!IPPool().create("dhcp-start-pool", ObjectFlags.none, NamedArgument("start", IPAddr(10, 9, 6, 10)), NamedArgument("end", IPAddr(10, 9, 6, 13)));
    auto port = Collection!Port().create("dhcp-start-port");
    auto fixed = Collection!DHCPLease().create("dhcp-start-fixed", ObjectFlags.none, NamedArgument("address", IPAddr(10, 9, 6, 13)), NamedArgument("mac", MACAddress(2, 0, 0, 0, 6, 1)));
    auto server = Collection!DHCPServer().create("dhcp-start-server", ObjectFlags.none, NamedArgument("interface", cast(BaseInterface)port), NamedArgument("pool", pool));
    settle();
    assert(pool && port && fixed && server && !server.running);

    // the server runs once either can start, and its static leases wait for the front-end that answers for them
    probes[0].ready = true;
    settle();
    assert(server.running && probes[0] == Probe(true, 1, 0) && probes[1] == Probe(false, 0, 0) && pool.used == 0);

    // the other joins later without disturbing the first
    probes[1].ready = true;
    settle();
    assert(server.running && probes[0] == Probe(true, 1, 0) && probes[1] == Probe(true, 1, 0) && pool.used == 1);

    // a stop reaches only what started
    probes[1].ready = false;
    server.restart();
    settle();
    assert(server.running && probes[0] == Probe(true, 2, 1) && probes[1] == Probe(false, 1, 1));
    server.destroy();
    assert(probes[0] == Probe(true, 2, 2) && probes[1] == Probe(false, 1, 1));

    fixed.destroy();
    port.destroy();
    pool.destroy();
}
