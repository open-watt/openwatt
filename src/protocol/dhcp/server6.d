module protocol.dhcp.server6;

version (dhcp_server):
version (inet6):
version (UseInternalIPStack):

import urt.array;
import urt.inet;
import urt.lifetime;
import urt.log;
import urt.mem.temp : tconcat;
import urt.string;
import urt.time;
import urt.util : min;

import manager;
import manager.base;
import manager.collection;
import manager.expression : NamedArgument;

import protocol.dhcp.lease6;
import protocol.dhcp.message6;
import protocol.ip.nd : link_local_of;
import protocol.ip.pool;

import router.iface;
import router.iface.endpoint : UDPEndpoint, UDPReceiveInfo, udp_open;
import router.iface.ethernet;

nothrow @nogc:


final class DHCP6Server : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("pool", pool),
                                 Prop!("lease-time", lease_time),
                                 Prop!("delegation-length", delegation_length),
                                 Prop!("dns", dns));
nothrow @nogc:

    ~this() {}

    enum type_name = "dhcp6-server";
    enum path = "/protocol/dhcp/server6";
    enum collection_id = CollectionType.dhcp6_server;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DHCP6Server, id, flags);
        _lease_time = (24 * 60 * 60).seconds;
    }

    inout(BaseInterface) iface() inout pure
        => _iface;
    const(char)[] iface(BaseInterface value)
    {
        if (!value)
            return "interface cannot be null";
        if (!dyn_cast!EthernetStation(value))
            return "interface must be an ethernet interface";
        if (_iface is value)
            return null;
        unsubscribe_state();
        _iface = value;
        mark_set!(typeof(this), "interface")();
        restart();
        return null;
    }

    inout(IPv6Pool) pool() inout pure
        => _pool;
    void pool(IPv6Pool value)
    {
        if (_pool is value)
            return;
        unsubscribe_state();
        _pool = value;
        mark_set!(typeof(this), "pool")();
        restart();
    }

    ubyte delegation_length() const pure
        => _delegation_length;
    const(char)[] delegation_length(ubyte value)
    {
        if (value > 64)
            return "delegation-length must be <= 64";
        _delegation_length = value;
        mark_set!(typeof(this), "delegation-length")();
        return null;
    }

    Duration lease_time() const pure
        => _lease_time;
    const(char)[] lease_time(Duration value)
    {
        if (value < 1.seconds || value >= uint.max.seconds)
            return "lease-time must be at least 1s and fit the 32-bit second field";
        _lease_time = value;
        mark_set!(typeof(this), "lease-time")();
        return null;
    }

    IPv6Addr[] dns() pure
        => _dns[];
    void dns(IPv6Addr[] value...)
    {
        _dns.clear();
        _dns ~= value;
        mark_set!(typeof(this), "dns")();
    }

protected:

    override bool validate() const pure
        => _iface !is null && _pool !is null;

    override CompletionStatus startup()
    {
        if (!_iface || !_iface.running || !_pool || !_pool.running)
            return CompletionStatus.continue_;

        IPv6Addr link_local = link_local_of(_iface);
        if (link_local == IPv6Addr.any)
            return CompletionStatus.continue_;
        _duid = duid_ll(dyn_cast!EthernetStation(_iface.get).mac);

        InetAddress local = InetAddress(link_local, dhcp6_server_port, 0, _iface.scope_id);
        _udp = udp_open(&local, null, &on_datagram);
        if (!_udp)
        {
            log.error("cannot bind ", local);
            return CompletionStatus.error;
        }
        if (!_udp.join(dhcp6_multicast, _iface))
        {
            log.error("cannot join ", dhcp6_multicast, " on ", _iface.name);
            return CompletionStatus.error;
        }

        reclaim_leases();

        _iface.subscribe(&state_change);
        _pool.subscribe(&state_change);
        _subscribed = true;
        log.info("serving DHCPv6 on ", _iface.name, " from pool ", _pool.name[]);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        unsubscribe_state();
        if (_udp)
        {
            _udp.close();
            _udp = null;
        }
        return CompletionStatus.complete;
    }

private:
    enum Duration offer_hold = 60.seconds;
    enum Duration decline_quarantine = 600.seconds;

    ObjectRef!BaseInterface _iface;
    ObjectRef!IPv6Pool _pool;
    Duration _lease_time;
    ubyte _delegation_length;
    bool _subscribed;
    ubyte[duid_ll_size] _duid;
    Array!IPv6Addr _dns;
    UDPEndpoint* _udp;

    void unsubscribe_state()
    {
        if (!_subscribed)
            return;
        _iface.unsubscribe(&state_change);
        _pool.unsubscribe(&state_change);
        _subscribed = false;
    }

    void state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    // a restarted pool may have a different prefix, or have given a lease's place to someone else
    void reclaim_leases()
    {
        foreach (lease; Collection!DHCP6Lease().values)
        {
            if (!owns(lease) || lease.reserve(_pool))
                continue;
            if (lease.is_static_lease)
                log.warning("static lease ", lease.name[], " is in use elsewhere");
            else
                lease.destroy();
        }
    }

    void on_datagram(UDPEndpoint*, const(void)[] data, ref UDPReceiveInfo info)
    {
        Dhcp6Parse p;
        if (!running || info.source.port != dhcp6_client_port || !p.init(cast(const(ubyte)[])data))
            return;

        Dhcp6Build b;
        if (answer(p, b))
            _udp.sendto(b.payload, info.source);
    }

    bool answer(ref const Dhcp6Parse p, ref Dhcp6Build b)
    {
        const(ubyte)[] client = p.client_id();
        const(ubyte)[] server = p.server_id();
        if (client.length > max_duid_size)
            return false;

        switch (p.type) with (Dhcp6MsgType)
        {
            case solicit:
            case rebind:
                if (!client.length || server.length)
                    return false;
                break;
            case request:
            case renew:
            case release_:
            case decline:
                if (!client.length || server != _duid[])
                    return false;
                break;
            case info_request:
                if (server.length && server != _duid[])
                    return false;
                break;
            default:
                return false;
        }

        b.start(p.type == Dhcp6MsgType.solicit ? Dhcp6MsgType.advertise : Dhcp6MsgType.reply, p.txid);
        b.add_option(Dhcp6Option.server_id, _duid[]);
        if (client.length)
            b.add_option(Dhcp6Option.client_id, client);

        bool giving_up = p.type == Dhcp6MsgType.release_ || p.type == Dhcp6MsgType.decline;
        if (giving_up)
            b.add_status(Dhcp6Status.success);
        else if (_dns.length)
        {
            size_t body_ = b.begin_option(Dhcp6Option.dns_servers);
            foreach (a; _dns[])
                b.put_addr(a);
            b.end_option(body_);
        }
        if (p.type == Dhcp6MsgType.info_request)
            return b.complete;

        // read once, as every IA in a reply must carry the same T1 and T2
        MonoTime preferred_until, valid_until;
        _pool.bounds(preferred_until, valid_until);
        uint valid = seconds_until(valid_until, _lease_time);
        uint preferred = min(seconds_until(preferred_until, _lease_time), valid);

        const(char)[] duid = toHexString(client);
        bool answered = p.type != Dhcp6MsgType.rebind;
        auto options = Dhcp6Options(p.options);
        Dhcp6Option code;
        const(ubyte)[] value;
        while (options.next(code, value))
        {
            Ia ia;
            if (!Dhcp6Parse.parse_ia(code, value, ia))
                continue;
            // a lease must not change for a reply that is never sent
            if (b.room < max_ia_reply + ia.options.length)
                break;
            if (giving_up)
                give_up(b, p.type, code, ia, duid, valid);
            else if (grant(b, p.type, code, ia, duid, preferred, valid))
                answered = true;
        }
        return answered && b.complete;
    }

    bool grant(ref Dhcp6Build b, Dhcp6MsgType type, Dhcp6Option code, ref const Ia ia, const(char)[] duid, uint preferred, uint valid)
    {
        bool is_prefix = code == Dhcp6Option.ia_pd;
        IPv6NetworkAddress held;
        auto entries = Dhcp6Options(ia.options);
        next_entry(entries, code, held);

        DHCP6Lease lease;
        if (valid)
            lease = bind_lease(duid, ia.iaid, is_prefix, type != Dhcp6MsgType.solicit);
        else
        {
            lease = find_lease(duid, ia.iaid, is_prefix, false);
            if (!lease)
                lease = find_lease(duid, ia.iaid, is_prefix, true);
        }
        // a Rebind reaches every server on the link, so one we don't know may be another server's
        if (!lease && type == Dhcp6MsgType.rebind)
        {
            if (!_pool.contains(held.addr))
                return false;
            refuse(b, code, ia.iaid, Dhcp6Status.no_binding);
            return true;
        }

        if (!valid)
            lease = null;
        else if (!lease)
            lease = make_lease(IPv6NetworkAddress(held.addr, is_prefix ? _delegation_length : 128), duid, ia.iaid);

        size_t body_ = b.begin_ia(code, ia.iaid, lease ? preferred / 2 : 0, lease ? preferred / 5 * 4 : 0);
        IPv6NetworkAddress granted;
        if (lease)
        {
            granted = lease.network;
            add_entry(b, granted, preferred, valid);
        }
        bool withdrawn;
        if (type == Dhcp6MsgType.renew || type == Dhcp6MsgType.rebind)
        {
            entries = Dhcp6Options(ia.options);
            while (next_entry(entries, code, held))
            {
                if (held == granted || (type == Dhcp6MsgType.rebind && !_pool.contains(held.addr)))
                    continue;
                add_entry(b, held, 0, 0);
                withdrawn = true;
            }
        }
        if (!lease && !withdrawn)
            b.add_status(is_prefix ? Dhcp6Status.no_prefix_avail : Dhcp6Status.no_addrs_avail);
        b.end_option(body_);
        if (!lease)
            return true;

        if (type != Dhcp6MsgType.solicit)
        {
            if (!lease.is_static_lease)
                lease.expire_in(valid.seconds);
            log.info("leased ", granted, " to ", duid, " iaid=", ia.iaid);
        }
        else if (!lease.is_static_lease && !lease.deadline)
            lease.expire_in(min(offer_hold, valid.seconds));
        return true;
    }

    void give_up(ref Dhcp6Build b, Dhcp6MsgType type, Dhcp6Option code, ref const Ia ia, const(char)[] duid, uint valid)
    {
        bool is_prefix = code == Dhcp6Option.ia_pd;
        DHCP6Lease lease = find_lease(duid, ia.iaid, is_prefix, false);
        if (!lease)
        {
            if (!find_lease(duid, ia.iaid, is_prefix, true))
                refuse(b, code, ia.iaid, Dhcp6Status.no_binding);
            return;
        }

        IPv6NetworkAddress held;
        auto entries = Dhcp6Options(ia.options);
        while (next_entry(entries, code, held))
        {
            if (held != lease.network)
                continue;
            if (type == Dhcp6MsgType.decline)
            {
                log.warning(duid, " declined ", held);
                lease.declined = true;
                lease.expire_in(min(decline_quarantine, valid.seconds));
            }
            else
            {
                log.info(duid, " released ", held);
                lease.destroy();
            }
            return;
        }
    }

    bool owns(const DHCP6Lease lease) const
        => lease.is_static_lease ? _pool.contains(lease.address) : lease.pool is _pool.get;

    DHCP6Lease find_lease(const(char)[] duid, uint iaid, bool is_prefix, bool is_static)
    {
        foreach (lease; Collection!DHCP6Lease().values)
        {
            if (lease.iaid == iaid && lease.is_prefix == is_prefix && lease.is_static_lease == is_static && !lease.declined && ieq(lease.duid[], duid) && owns(lease))
                return lease;
        }
        return null;
    }

    DHCP6Lease bind_lease(const(char)[] duid, uint iaid, bool is_prefix, bool commit)
    {
        DHCP6Lease fixed = find_lease(duid, iaid, is_prefix, true);
        DHCP6Lease dynamic = find_lease(duid, iaid, is_prefix, false);
        bool same = fixed && dynamic && dynamic.network == fixed.network;
        // an offer leaves the client's own lease alone, as it may still be using it
        if (fixed && (commit || !same))
        {
            if (same)
            {
                dynamic.destroy();
                dynamic = null;
            }
            if (fixed.reserve(_pool))
            {
                if (dynamic && commit)
                    dynamic.destroy();
                return fixed;
            }
            log.warning("static lease ", fixed.name[], " is in use elsewhere");
        }
        if (dynamic && !dynamic.reserve(_pool))
        {
            dynamic.destroy();
            return null;
        }
        return dynamic;
    }

    DHCP6Lease make_lease(IPv6NetworkAddress wanted, const(char)[] duid, uint iaid)
    {
        // a static lease added since startup must not have its address given away
        reclaim_leases();

        IPv6NetworkAddress network = _pool.allocate(wanted);
        if (network.addr == IPv6Addr.any)
        {
            if (wanted.prefix_len)
                log.warning("pool ", _pool.name[], " exhausted; nothing to lease to ", duid);
            return null;
        }

        DHCP6Lease lease = Collection!DHCP6Lease().create(
            Collection!DHCP6Lease().generate_name(tconcat(name[], ".lease")),
            ObjectFlags.dynamic,
            NamedArgument("address", network.addr),
            NamedArgument("prefix-length", network.prefix_len),
            NamedArgument("duid", duid),
            NamedArgument("iaid", iaid),
            NamedArgument("pool", _pool.get));
        if (lease)
            lease.hold(_pool);
        else
        {
            _pool.release(network);
            log.error("failed to create lease for ", duid);
        }
        return lease;
    }
}


private:

// an IA option holding one prefix, the larger of the two kinds of entry
enum size_t max_ia_reply = (4 + 12) + (4 + 25);

uint seconds_until(MonoTime until, Duration most)
{
    MonoTime now = getTime();
    if (until <= now)
        return 0;
    if (until != no_expiry)
        most = min(most, until - now);
    return cast(uint)most.as!"seconds";
}

bool next_entry(ref Dhcp6Options entries, Dhcp6Option code, out IPv6NetworkAddress network)
{
    Dhcp6Option option;
    const(ubyte)[] value;
    uint preferred, valid;
    while (entries.next(option, value))
    {
        if (Dhcp6Parse.decode_entry(code, option, value, network, preferred, valid))
            return true;
    }
    return false;
}

void refuse(ref Dhcp6Build b, Dhcp6Option code, uint iaid, Dhcp6Status status)
{
    size_t body_ = b.begin_ia(code, iaid, 0, 0);
    b.add_status(status);
    b.end_option(body_);
}

void add_entry(ref Dhcp6Build b, IPv6NetworkAddress network, uint preferred, uint valid)
{
    if (network.prefix_len == 128)
        b.add_ia_addr(network.addr, preferred, valid);
    else
        b.add_ia_prefix(network.addr, network.prefix_len, preferred, valid);
}


unittest
{
    static immutable ubyte[10] alice = [0, 3, 0, 1, 2, 0, 0, 0, 0, 1];
    static immutable ubyte[10] bob = [0, 3, 0, 1, 2, 0, 0, 0, 0, 2];
    static immutable ubyte[10] carol = [0, 3, 0, 1, 2, 0, 0, 0, 0, 3];

    auto pool = Collection!IPv6Pool().create("dhcp6-test-pool", ObjectFlags.none, NamedArgument("prefix", "fd00:77::/48"));
    auto other = Collection!IPv6Pool().create("dhcp6-test-other", ObjectFlags.none, NamedArgument("prefix", "fd00:88::/48"));
    auto server = Collection!DHCP6Server().create("dhcp6-test", ObjectFlags.disabled);
    server._pool = pool;
    server._duid = [0, 3, 0, 1, 2, 0, 0, 0, 0, 9];
    server.delegation_length = 56;

    Dhcp6Build b;
    Dhcp6Build answer;
    Dhcp6Parse reply;

    bool ask(Dhcp6MsgType type, const(ubyte)[] client, Dhcp6Option code, IPv6NetworkAddress[] held...)
    {
        b.start(type, 0x123456);
        b.add_option(Dhcp6Option.client_id, client);
        if (type != Dhcp6MsgType.solicit && type != Dhcp6MsgType.rebind)
            b.add_option(Dhcp6Option.server_id, server._duid[]);
        size_t ia = b.begin_ia(code, 7, 0, 0);
        foreach (n; held)
            b.add_entry(n, 0, 0);
        b.end_option(ia);

        Dhcp6Parse p;
        return p.init(b.payload) && server.answer(p, answer) && reply.init(answer.payload);
    }

    IPv6NetworkAddress granted(Dhcp6Option code, uint expect_valid)
    {
        Ia ia;
        assert(reply.ia(code, ia) && ia.iaid == 7);
        auto entries = Dhcp6Options(ia.options);
        Dhcp6Option option;
        const(ubyte)[] value;
        IPv6NetworkAddress network;
        uint preferred, valid;
        while (entries.next(option, value))
        {
            if (Dhcp6Parse.decode_entry(code, option, value, network, preferred, valid) && valid == expect_valid)
                return network;
        }
        return IPv6NetworkAddress.init;
    }

    bool refused(Dhcp6Option code, Dhcp6Status expect)
    {
        Ia ia;
        Dhcp6Status status;
        return reply.ia(code, ia) && Dhcp6Parse.status_of(ia.options, status) && status == expect;
    }

    DHCP6Lease pin(const(char)[] name, IPv6NetworkAddress network, const(char)[] duid)
        => Collection!DHCP6Lease().create(name, ObjectFlags.none, NamedArgument("address", network.addr),
            NamedArgument("prefix-length", network.prefix_len), NamedArgument("duid", duid), NamedArgument("iaid", 7u));

    DHCP6Lease lease_of(const(char)[] duid, bool is_prefix)
    {
        DHCP6Lease fixed = server.find_lease(duid, 7, is_prefix, true);
        return fixed ? fixed : server.find_lease(duid, 7, is_prefix, false);
    }

    enum na = Dhcp6Option.ia_na;
    enum pd = Dhcp6Option.ia_pd;
    enum uint day = 86_400;
    Ia ia;

    // an offer is held briefly, and committed for the full lease time
    assert(ask(Dhcp6MsgType.solicit, alice, na) && reply.type == Dhcp6MsgType.advertise);
    auto address = granted(na, day);
    enum duid = "00030001020000000001";
    auto lease = lease_of(duid, false);
    assert(address.prefix_len == 128 && pool.contains(address.addr) && lease.network == address);
    assert(lease.deadline <= getTime() + 60.seconds);
    assert(ask(Dhcp6MsgType.request, alice, na, address) && reply.type == Dhcp6MsgType.reply && granted(na, day) == address);
    assert(lease.deadline > getTime() + 3600.seconds);

    // a client that solicits again keeps its committed lease
    assert(ask(Dhcp6MsgType.solicit, alice, na) && granted(na, day) == address);
    assert(lease.deadline > getTime() + 3600.seconds);

    // another client is given another address, even when it asks for this one
    assert(ask(Dhcp6MsgType.request, bob, na, address));
    auto second = granted(na, day);
    assert(second.addr != IPv6Addr.any && second != address);

    // a renewal withdraws addresses the client no longer holds
    auto stale = IPv6NetworkAddress(IPv6Addr(0xfd00, 0x99, 0, 0, 0, 0, 0, 5), 128);
    assert(ask(Dhcp6MsgType.renew, alice, na, stale, address));
    assert(granted(na, day) == address && granted(na, 0) == stale);

    // giving up an address the client does not hold changes nothing
    assert(ask(Dhcp6MsgType.release_, alice, na, second) && lease_of(duid, false) is lease);
    assert(ask(Dhcp6MsgType.release_, alice, na, address) && !lease_of(duid, false));
    assert(pool.addresses_used == 1);

    // a rebind never creates a lease, and is ignored when the address may be another server's
    assert(!ask(Dhcp6MsgType.rebind, alice, na, stale));
    assert(ask(Dhcp6MsgType.rebind, alice, na, address) && refused(na, Dhcp6Status.no_binding));
    assert(ask(Dhcp6MsgType.rebind, alice, na, second) && refused(na, Dhcp6Status.no_binding));
    assert(pool.addresses_used == 1);
    assert(ask(Dhcp6MsgType.release_, alice, na, address) && refused(na, Dhcp6Status.no_binding));

    // a rebind extends our own lease and withdraws only what our pool covers
    assert(ask(Dhcp6MsgType.renew, alice, na, address) && granted(na, day) == address);
    assert(ask(Dhcp6MsgType.rebind, alice, na, stale, address));
    assert(granted(na, day) == address && granted(na, 0) == IPv6NetworkAddress.init);
    assert(ask(Dhcp6MsgType.rebind, alice, na, second, address));
    assert(granted(na, day) == address && granted(na, 0) == second);

    // a declined address stays reserved and the client is given another
    assert(ask(Dhcp6MsgType.decline, alice, na, address) && pool.addresses_used == 2);
    assert(ask(Dhcp6MsgType.request, alice, na, address));
    auto fresh = granted(na, day);
    assert(fresh.addr != IPv6Addr.any && fresh != address);

    assert(ask(Dhcp6MsgType.request, alice, pd));
    auto prefix = granted(pd, day);
    assert(prefix.prefix_len == 56 && lease_of(duid, true).network == prefix);

    // a reply that cannot hold the IA neither makes nor extends a lease
    lease = lease_of(duid, false);
    lease.expire_in(50.seconds);
    foreach (i; 0 .. 74)
        server._dns ~= IPv6Addr.loopback;
    assert(ask(Dhcp6MsgType.renew, alice, na, fresh) && !reply.ia(na, ia));
    assert(ask(Dhcp6MsgType.release_, bob, na, second) && pool.addresses_used == 2);
    assert(ask(Dhcp6MsgType.request, bob, na) && !reply.ia(na, ia));
    server._dns ~= IPv6Addr.loopback;
    server._dns ~= IPv6Addr.loopback;
    assert(!ask(Dhcp6MsgType.renew, alice, na, fresh) && !ask(Dhcp6MsgType.request, bob, na));
    assert(lease.deadline <= getTime() + 50.seconds && pool.addresses_used == 2);
    server._dns.clear();
    assert(ask(Dhcp6MsgType.request, bob, na, second) && granted(na, day) == second);

    // a restarted pool gets its reservations back
    pool.restart();
    Collection!IPv6Pool().update_all();
    assert(pool.running && pool.addresses_used == 0);
    server.reclaim_leases();
    assert(pool.addresses_used == 3 && !pool.reserve(prefix) && !pool.reserve(fresh));

    // a lease that lost its place in a restart goes, without freeing the new owner's reservation
    pool.restart();
    Collection!IPv6Pool().update_all();
    assert(pool.reserve(fresh));
    server.reclaim_leases();
    assert(!lease_of(duid, false) && pool.addresses_used == 3 && !pool.reserve(fresh));
    pool.release(fresh);
    assert(ask(Dhcp6MsgType.request, alice, na, fresh) && granted(na, day) == fresh);

    // nothing is granted past the pool's own expiry
    MonoTime now = getTime();
    pool.lifetimes(now, now + 100.seconds);
    assert(ask(Dhcp6MsgType.renew, alice, pd, prefix) && granted(pd, day).prefix_len == 0);
    assert(lease_of(duid, true).deadline <= getTime() + 100.seconds);
    pool.lifetimes(now, now + 20.seconds);
    assert(ask(Dhcp6MsgType.solicit, carol, na));
    lease = lease_of(toHexString(carol), false);
    auto offered = lease.network;
    assert(lease.deadline <= getTime() + 20.seconds);
    assert(ask(Dhcp6MsgType.decline, carol, na, offered) && lease.declined && lease.deadline <= getTime() + 20.seconds);
    assert(!pool.reserve(offered));
    lease.destroy();
    assert(pool.reserve(offered));
    pool.release(offered);
    pool.lifetimes(now, now);
    assert(ask(Dhcp6MsgType.request, alice, pd) && refused(pd, Dhcp6Status.no_prefix_avail));
    assert(ask(Dhcp6MsgType.renew, alice, pd, prefix) && granted(pd, 0) == prefix && !refused(pd, Dhcp6Status.no_prefix_avail));
    assert(ask(Dhcp6MsgType.rebind, alice, na, fresh) && granted(na, 0) == fresh);
    pool.lifetimes(no_expiry, no_expiry);

    server.delegation_length = 0;
    assert(ask(Dhcp6MsgType.request, bob, pd) && granted(pd, day).prefix_len == 0);

    // a lease in use cannot be edited, as its client would go on using what was given away
    foreach (is_prefix; 0 .. 2)
    {
        lease = lease_of(duid, is_prefix == 1);
        auto network = lease.network;
        assert(lease.address(second.addr) && lease.prefix_length(60) && lease.pool(other) && lease.iaid(8) && lease.duid(StringLit!"00"));
        assert(lease.network == network && lease_of(duid, is_prefix == 1) is lease && !pool.reserve(network));
    }
    assert(ask(Dhcp6MsgType.renew, alice, na, fresh) && granted(na, day) == fresh);

    // a pool that has expired withdraws the old address and leaves a new static lease alone
    auto pinned = pin("dhcp6-test-static", IPv6NetworkAddress(IPv6Addr(0xfd00, 0x77, 0, 0, 1, 0, 0, 9), 128), duid);
    lease = server.find_lease(duid, 7, false, false);
    pool.lifetimes(now, now);
    foreach (rebind; 0 .. 2)
    {
        assert(ask(rebind ? Dhcp6MsgType.rebind : Dhcp6MsgType.renew, alice, na, fresh) && granted(na, 0) == fresh && granted(na, day) == IPv6NetworkAddress.init);
        assert(server.find_lease(duid, 7, false, false) is lease && !pool.reserve(fresh));
        assert(pool.reserve(pinned.network));
        pool.release(pinned.network);
    }
    pool.lifetimes(no_expiry, no_expiry);

    // a static lease takes over once the client accepts it, survives release, and another server's lease is not ours
    assert(ask(Dhcp6MsgType.release_, alice, na, pinned.network) && ask(Dhcp6MsgType.decline, alice, na, pinned.network));
    assert(ask(Dhcp6MsgType.solicit, alice, na) && granted(na, day) == pinned.network);
    assert(server.find_lease(duid, 7, false, false) is lease && !lease.declined);
    assert(ask(Dhcp6MsgType.request, carol, na, fresh));
    auto given = granted(na, day);
    assert(given.addr != IPv6Addr.any && given != fresh);
    assert(ask(Dhcp6MsgType.release_, carol, na, given));
    assert(ask(Dhcp6MsgType.request, alice, na) && granted(na, day) == pinned.network);
    assert(!server.find_lease(duid, 7, false, false) && pool.reserve(fresh));
    pool.release(fresh);
    assert(ask(Dhcp6MsgType.release_, alice, na, pinned.network) && lease_of(duid, false) is pinned);
    assert(!pool.reserve(pinned.network));

    // one that takes over the client's own dynamic address keeps the reservation
    static immutable Dhcp6MsgType[4] answers = [Dhcp6MsgType.release_, Dhcp6MsgType.decline, Dhcp6MsgType.request, Dhcp6MsgType.renew];
    static immutable string[4] names = ["dhcp6-test-same0", "dhcp6-test-same1", "dhcp6-test-same2", "dhcp6-test-same3"];
    uint used;
    foreach (i, type; answers)
    {
        assert(ask(Dhcp6MsgType.request, bob, na, second) && granted(na, day) == second);
        used = pool.addresses_used;
        lease = server.find_lease(toHexString(bob), 7, false, false);
        lease.expire_in(20.seconds);
        MonoTime deadline = lease.deadline;
        assert(ask(Dhcp6MsgType.solicit, bob, na) && granted(na, day) == second && lease.deadline == deadline);
        auto adopted = pin(names[i], second, toHexString(bob));
        assert(ask(Dhcp6MsgType.solicit, bob, na) && granted(na, day) == second);
        assert(server.find_lease(toHexString(bob), 7, false, false) is lease && lease.deadline == deadline && !pool.reserve(second));

        assert(ask(type, bob, na, second));
        if (type == Dhcp6MsgType.decline)
        {
            assert(lease.declined && pool.addresses_used == used);
            lease.destroy();
        }
        assert(!server.find_lease(toHexString(bob), 7, false, false));
        if (i < 2)
            assert(pool.addresses_used == used - 1);
        else
            assert(granted(na, day) == second && lease_of(toHexString(bob), false) is adopted && pool.addresses_used == used);
        if (i < 3)
            adopted.destroy();
    }

    // one that names another client's address, or a child pool's, is passed over and frees nothing
    auto child = Collection!IPv6Pool().create("dhcp6-test-child", ObjectFlags.none, NamedArgument("prefix", "::/56"), NamedArgument("pool", pool));
    Collection!IPv6Pool().update_all();
    assert(child.running);
    IPv6NetworkAddress[2] takens = [second, IPv6NetworkAddress(child.prefix.addr, 128)];
    takens[1].addr.s[7] = 5;
    foreach (i, taken; takens)
    {
        used = pool.addresses_used;
        auto clash = pin(i ? "dhcp6-test-clash1" : "dhcp6-test-clash0", taken, toHexString(carol));
        assert(ask(Dhcp6MsgType.request, carol, na));
        given = granted(na, day);
        assert(given.addr != IPv6Addr.any && given != taken && pool.addresses_used == used + 1);
        clash.destroy();
        assert(!pool.reserve(taken) && pool.addresses_used == used + 1);
        assert(ask(Dhcp6MsgType.release_, carol, na, given) && pool.addresses_used == used);
    }
    child.destroy();

    // a renumbered pool drops the leases it no longer covers
    assert(ask(Dhcp6MsgType.request, carol, na));
    pool.prefix = IPv6NetworkAddress(IPv6Addr(0xfd00, 0x66, 0, 0, 0, 0, 0, 0), 48);
    Collection!IPv6Pool().update_all();
    server.reclaim_leases();
    assert(pool.running && !lease_of(toHexString(carol), false) && pool.addresses_used == 0);
    server._pool = other;
    assert(!lease_of(duid, false) && !lease_of(duid, true));

    foreach (l; Collection!DHCP6Lease().values)
        l.destroy();
    assert(pool.addresses_used == 0 && pool.prefixes_used == 0);
    server.destroy();
    pool.destroy();
    other.destroy();
    Collection!IPv6Pool().update_all();
    Collection!DHCP6Server().update_all();
}
