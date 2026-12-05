module protocol.dhcp.server6;

version (dhcp_server):
version (inet6):
version (UseInternalIPStack):

import urt.array;
import urt.inet;
import urt.lifetime;
import urt.log;
import urt.mem.temp : tconcat, talloc;
import urt.string;
import urt.time;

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

//version = DebugDHCP6;

nothrow @nogc:


class DHCP6Server : ActiveObject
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

    // Properties...

    final inout(BaseInterface) iface() inout pure
        => _iface;
    final const(char)[] iface(BaseInterface value)
    {
        if (!value)
            return "interface cannot be null";
        if (!cast(EthernetStation)value)
            return "interface must be an ethernet interface";
        if (_iface is value)
            return null;
        if (_subscribed)
        {
            _iface.unsubscribe(&iface_state_change);
            _subscribed = false;
        }
        _iface = value;
        mark_set!(typeof(this), "interface")();
        restart();
        return null;
    }

    final inout(IPv6Pool) pool() inout pure
        => _pool;
    final void pool(IPv6Pool value)
    {
        if (_pool is value)
            return;
        _pool = value;
        mark_set!(typeof(this), "pool")();
        restart();
    }

    final ubyte delegation_length() const pure
        => _delegation_length;
    final const(char)[] delegation_length(ubyte value)
    {
        if (value > 64)
            return "delegation-length must be <= 64";
        _delegation_length = value;
        mark_set!(typeof(this), "delegation-length")();
        return null;
    }

    final Duration lease_time() const pure
        => _lease_time;
    final void lease_time(Duration value)
    {
        _lease_time = value;
        mark_set!(typeof(this), "lease-time")();
    }

    final IPv6Addr[] dns() pure
        => _dns[];
    final void dns(IPv6Addr[] value...)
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
        if (!_iface || !_iface.running)
            return CompletionStatus.continue_;

        IPv6Addr link_local = link_local_of(_iface);
        if (link_local == IPv6Addr.any)
            return CompletionStatus.continue_;
        _duid = duid_ll(station.mac);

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

        foreach (l; Collection!DHCP6Lease().values)
        {
            DHCP6Lease lease = cast(DHCP6Lease)l;
            if (!_pool.contains(lease.address))
                continue;
            if (lease.is_prefix)
                _pool.reserve_prefix(IPv6NetworkAddress(lease.address, lease.prefix_length));
            else
                _pool.reserve_address(lease.address);
        }

        _iface.subscribe(&iface_state_change);
        _subscribed = true;
        log.info("serving DHCPv6 on ", _iface.name, " from pool ", _pool.name[]);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            _iface.unsubscribe(&iface_state_change);
            _subscribed = false;
        }
        if (_udp)
        {
            _udp.close();
            _udp = null;
        }
        return CompletionStatus.complete;
    }

    override void update()
    {
        super.update();

        SysTime now = getSysTime();
        foreach (l; Collection!DHCP6Lease().values)
        {
            DHCP6Lease lease = cast(DHCP6Lease)l;
            if (!lease.is_expired(now))
                continue;
            if (_pool && _pool.contains(lease.address))
            {
                if (lease.is_prefix)
                    _pool.release_prefix(IPv6NetworkAddress(lease.address, lease.prefix_length));
                else
                    _pool.release_address(lease.address);
            }
            version (DebugDHCP6)
                log.debug_("lease ", lease.address, "/", lease.prefix_length, " expired");
            lease.destroy();
        }
    }

private:
    enum size_t offer_hold_seconds = 60;

    ObjectRef!BaseInterface _iface;
    ObjectRef!IPv6Pool _pool;
    Duration _lease_time;
    ubyte _delegation_length;
    Array!IPv6Addr _dns;
    bool _subscribed;

    UDPEndpoint* _udp;
    ubyte[duid_ll_size] _duid;

    EthernetStation station()
        => cast(EthernetStation)_iface.get;

    void iface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    void on_datagram(UDPEndpoint*, const(void)[] data, ref UDPReceiveInfo info)
    {
        if (!running || info.source.port != dhcp6_client_port)
            return;

        Dhcp6Parse p;
        if (!p.init(cast(const(ubyte)[])data))
            return;

        const(ubyte)[] client_duid = p.client_id();
        if (client_duid.length == 0 || client_duid.length > max_duid_size)
            return;

        // Messages carrying a server-id for a different server aren't for us.
        const(ubyte)[] sid = p.server_id();
        switch (p.type) with (Dhcp6MsgType)
        {
            case solicit:
            case rebind:
            case confirm:
                if (sid.length)
                    return;     // must not carry a server-id
                break;
            case request:
            case renew:
            case release_:
            case decline:
                if (sid != _duid[])
                    return;
                break;
            case info_request:
                if (sid.length && sid != _duid[])
                    return;
                break;
            default:
                return;         // server-originated or unknown; not ours to handle
        }

        version (DebugDHCP6)
            log.debug_("received ", p.type, " from ", info.source);

        switch (p.type) with (Dhcp6MsgType)
        {
            case solicit:
                handle_solicit_request(p, client_duid, info.source, advertise);
                break;
            case request:
            case renew:
            case rebind:
                handle_solicit_request(p, client_duid, info.source, reply);
                break;
            case release_:
                handle_release(p, client_duid, info.source);
                break;
            case decline:
                handle_decline(p, client_duid, info.source);
                break;
            case info_request:
                send_info_reply(p, info.source);
                break;
            default:
                break;
        }
    }

    // ---- handlers ----

    // Solicit offers, request/renew/rebind commit; the flow is identical apart
    // from the reply type and the lease duration applied.
    void handle_solicit_request(ref Dhcp6Parse p, const(ubyte)[] client_duid, ref const InetAddress client, Dhcp6MsgType reply_type)
    {
        bool committing = reply_type == Dhcp6MsgType.reply;
        Duration hold = committing ? _lease_time : offer_hold_seconds.seconds;
        uint valid_s = cast(uint)_lease_time.as!"seconds";

        Dhcp6Build b;
        b.start(reply_type, p.txid);
        b.add_option(Dhcp6Option.server_id, _duid[]);
        b.add_option(Dhcp6Option.client_id, client_duid);

        const(char)[] duid_str = duid_hex(client_duid);

        Ia ia;
        if (p.ia(Dhcp6Option.ia_na, ia))
        {
            IaAddr requested;
            bool has_hint = Dhcp6Parse.ia_addr(ia, requested);
            DHCP6Lease lease = find_lease(duid_str, ia.iaid, false);
            IPv6Addr addr = lease ? lease.address
                          : _pool.allocate_address(has_hint ? requested.addr : IPv6Addr.any);

            size_t body_ = b.begin_ia(Dhcp6Option.ia_na, ia.iaid, valid_s / 2, valid_s * 4 / 5);
            if (addr == IPv6Addr.any)
            {
                b.add_status(Dhcp6Status.no_addrs_avail, "pool exhausted");
                log.warning("pool ", _pool.name[], " out of addresses for ", client);
            }
            else
            {
                if (!lease)
                    lease = make_lease(addr, 128, duid_str, ia.iaid);
                if (lease)
                {
                    touch_lease(lease, hold);
                    b.add_ia_addr(addr, valid_s, valid_s);
                    if (committing)
                        log.info("issued ", addr, " to ", duid_str, " iaid=", ia.iaid);
                }
                else
                {
                    _pool.release_address(addr);
                    b.add_status(Dhcp6Status.unspec_fail);
                }
            }
            b.end_option(body_);
        }

        if (p.ia(Dhcp6Option.ia_pd, ia))
        {
            IaPrefix requested;
            bool has_hint = Dhcp6Parse.ia_prefix(ia, requested);
            DHCP6Lease lease = find_lease(duid_str, ia.iaid, true);
            IPv6NetworkAddress prefix = lease ? IPv6NetworkAddress(lease.address, lease.prefix_length)
                            : _pool.allocate_prefix(IPv6NetworkAddress(has_hint ? requested.prefix : IPv6Addr.any, _delegation_length));

            size_t body_ = b.begin_ia(Dhcp6Option.ia_pd, ia.iaid, valid_s / 2, valid_s * 4 / 5);
            if (prefix.addr == IPv6Addr.any)
            {
                b.add_status(Dhcp6Status.no_prefix_avail, "no prefixes available");
                log.warning("pool ", _pool.name[], " out of prefixes for ", client);
            }
            else
            {
                if (!lease)
                    lease = make_lease(prefix.addr, prefix.prefix_len, duid_str, ia.iaid);
                if (lease)
                {
                    touch_lease(lease, hold);
                    b.add_ia_prefix(prefix.addr, prefix.prefix_len, valid_s, valid_s);
                    if (committing)
                        log.info("delegated ", prefix.addr, "/", prefix.prefix_len, " to ", duid_str, " iaid=", ia.iaid);
                }
                else
                {
                    _pool.release_prefix(prefix);
                    b.add_status(Dhcp6Status.unspec_fail);
                }
            }
            b.end_option(body_);
        }

        add_dns(b);
        respond(b, client);
    }

    void handle_release(ref Dhcp6Parse p, const(ubyte)[] client_duid, ref const InetAddress client)
    {
        const(char)[] duid_str = duid_hex(client_duid);

        Ia ia;
        if (p.ia(Dhcp6Option.ia_na, ia))
        {
            if (DHCP6Lease lease = find_lease(duid_str, ia.iaid, false))
            {
                log.info(duid_str, " released ", lease.address);
                if (!lease.is_static_lease())
                {
                    _pool.release_address(lease.address);
                    lease.destroy();
                }
            }
        }
        if (p.ia(Dhcp6Option.ia_pd, ia))
        {
            if (DHCP6Lease lease = find_lease(duid_str, ia.iaid, true))
            {
                log.info(duid_str, " released ", lease.address, "/", lease.prefix_length);
                if (!lease.is_static_lease())
                {
                    _pool.release_prefix(IPv6NetworkAddress(lease.address, lease.prefix_length));
                    lease.destroy();
                }
            }
        }

        Dhcp6Build b;
        b.start(Dhcp6MsgType.reply, p.txid);
        b.add_option(Dhcp6Option.server_id, _duid[]);
        b.add_option(Dhcp6Option.client_id, client_duid);
        b.add_status(Dhcp6Status.success);
        respond(b, client);
    }

    void handle_decline(ref Dhcp6Parse p, const(ubyte)[] client_duid, ref const InetAddress client)
    {
        const(char)[] duid_str = duid_hex(client_duid);

        Ia ia;
        if (p.ia(Dhcp6Option.ia_na, ia))
        {
            if (DHCP6Lease lease = find_lease(duid_str, ia.iaid, false))
            {
                // Keep the pool slot reserved as a cheap quarantine; drop the binding.
                log.warning(duid_str, " declined ", lease.address, "; quarantining");
                if (!lease.is_static_lease())
                    lease.destroy();
            }
        }

        Dhcp6Build b;
        b.start(Dhcp6MsgType.reply, p.txid);
        b.add_option(Dhcp6Option.server_id, _duid[]);
        b.add_option(Dhcp6Option.client_id, client_duid);
        b.add_status(Dhcp6Status.success);
        respond(b, client);
    }

    void send_info_reply(ref Dhcp6Parse p, ref const InetAddress client)
    {
        Dhcp6Build b;
        b.start(Dhcp6MsgType.reply, p.txid);
        b.add_option(Dhcp6Option.server_id, _duid[]);
        const(ubyte)[] cid = p.client_id();
        if (cid.length)
            b.add_option(Dhcp6Option.client_id, cid);
        add_dns(b);
        respond(b, client);
    }

    void respond(ref const Dhcp6Build b, ref const InetAddress client)
    {
        if (b.complete)
            _udp.sendto(b.payload, client);
    }

    // ---- lease helpers ----

    DHCP6Lease find_lease(const(char)[] duid_str, uint iaid, bool prefix)
    {
        foreach (l; Collection!DHCP6Lease().values)
        {
            DHCP6Lease lease = cast(DHCP6Lease)l;
            if (lease.duid[] != duid_str || lease.iaid != iaid || lease.is_prefix != prefix)
                continue;
            if (!_pool.contains(lease.address))
                continue;       // another server's scope
            return lease;
        }
        return null;
    }

    DHCP6Lease make_lease(IPv6Addr addr, ubyte plen, const(char)[] duid_str, uint iaid)
    {
        const(char)[] lease_name = Collection!DHCP6Lease().generate_name(tconcat(addr));
        DHCP6Lease lease = Collection!DHCP6Lease().create(
            lease_name,
            ObjectFlags.dynamic,
            NamedArgument("address", addr),
            NamedArgument("prefix-length", plen),
            NamedArgument("duid", duid_str),
            NamedArgument("iaid", iaid),
            NamedArgument("pool", cast(IPv6Pool)_pool));
        if (!lease)
            log.error("failed to create lease for ", duid_str);
        return lease;
    }

    void touch_lease(DHCP6Lease lease, Duration hold)
    {
        if (!lease.is_static_lease())
            lease.expires = getSysTime() + hold;
    }

    void add_dns(ref Dhcp6Build b)
    {
        if (_dns.length == 0)
            return;
        size_t body_ = b.begin_option(Dhcp6Option.dns_servers);
        foreach (a; _dns[])
            b.put_addr(a);
        b.end_option(body_);
    }
}


// Render a DUID as lowercase hex in temp memory.
const(char)[] duid_hex(const(ubyte)[] d)
{
    char[] s = cast(char[])talloc(d.length * 2);
    static immutable char[16] hexd = "0123456789abcdef";
    foreach (i, b; d)
    {
        s[i*2] = hexd[b >> 4];
        s[i*2 + 1] = hexd[b & 15];
    }
    return s;
}
