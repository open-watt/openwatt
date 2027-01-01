module protocol.dhcp.lease;

version (dhcp_server):

import urt.array;
import urt.inet;
import urt.lifetime;
import urt.mem.temp : tconcat;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;

import protocol.dhcp.server_ipv4 : lease_address, to_ipv4;
import protocol.ip.pool;

import router.iface.mac;

nothrow @nogc:


// The pool operations of one kind of address; its instance identifies the kind.
struct AddressKind
{
nothrow @nogc:
    bool function(const BaseObject pool, const BaseObject other) overlaps;
    bool function(BaseObject pool, ref const LeaseAddress address) reserve;
    void function(BaseObject pool, ref const LeaseAddress address) release;
    bool function(BaseObject pool, ref LeaseAddress address) allocate; // address.prefix_len is the size wanted
}

struct LeaseAddress
{
nothrow @nogc:
    const(AddressKind)* kind;
    ubyte[16] b;
    ubyte prefix_len;

    bool opEquals(ref const LeaseAddress rh) const pure
        => kind is rh.kind && prefix_len == rh.prefix_len && b == rh.b;
}

struct LeasePool
{
nothrow @nogc:
    const(AddressKind)* kind;
    BaseObject object;

    bool overlaps(ref const LeasePool other) const
        => object && other.object && kind is other.kind && kind.overlaps(object, other.object);

    bool reserve(ref const LeaseAddress address)
        => object && kind is address.kind && kind.reserve(object, address);

    bool allocate(ref LeaseAddress address)
        => object && kind is address.kind && kind.allocate(object, address);
}


final class DHCPLease : BaseObject
{
    alias Properties = AliasSeq!(Prop!("address", address),
                                 Prop!("mac", mac),
                                 Prop!("hostname", hostname),
                                 Prop!("expires", expires),
                                 Prop!("pool", pool),
                                 Prop!("declined", declined, "status", "d"));
nothrow @nogc:

    ~this() {}

    enum type_name = "dhcp-lease";
    enum path = "/protocol/dhcp/lease";
    enum collection_id = CollectionType.dhcp_lease;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DHCPLease, id, flags);
    }

    // Properties
    IPAddr address() const pure
        => to_ipv4(_address);
    const(char)[] address(IPAddr value)
    {
        if (value == IPAddr.any)
            return "address cannot be 0.0.0.0";
        _address = lease_address(value);
        mark_set!(typeof(this), "address")();
        return null;
    }

    MACAddress mac() const pure
    {
        MACAddress r;
        if (_client.length == r.b.length)
            r.b = _client[][0 .. r.b.length];
        return r;
    }
    void mac(MACAddress value)
    {
        if (value)
            _client = value.b[];
        else
            _client.clear();
        mark_set!(typeof(this), "mac")();
    }

    ref const(String) hostname() const pure
        => _hostname;
    void hostname(String value)
    {
        _hostname = value.move;
        mark_set!(typeof(this), "hostname")();
    }

    // wall time for display; the deadline itself is armed on the monotonic clock when set
    SysTime expires() const pure
        => _expires;
    void expires(SysTime value)
    {
        Duration left = value - getSysTime();
        set_expiry(value, getTime() + (left > Duration.zero ? left : Duration.zero));
    }

    const(IPPool) pool() const
        => dyn_cast!IPPool(_pool.get);
    void pool(IPPool value)
    {
        _pool = value;
        mark_set!(typeof(this), "pool")();
    }

    // the client reported the address in use elsewhere; the reservation is held in quarantine until expiry
    bool declined() const pure
        => _declined;
    void declined(bool value)
    {
        _declined = value;
        mark_set!(typeof(this), "declined")();
    }

    ref const(LeaseAddress) leased() const pure
        => _address;

    const(ubyte)[] client() const pure
        => _client[];

    inout(BaseObject) source() inout pure
        => _pool.get;

    void bind(ref const LeaseAddress address, const(ubyte)[] client, BaseObject pool)
    {
        _address = address;
        _client = client;
        _pool = pool;
        mark_set!(typeof(this), [ "address", "mac", "pool" ])();
    }

    // an expired lease that holds keeps its address and client until it is renewed or removed
    void hold(bool value)
    {
        _hold = value;
    }

    // the operational deadline, on the monotonic clock
    MonoTime deadline() const pure
        => _deadline;

    void expire_in(Duration d)
        => set_expiry(getSysTime() + d, getTime() + d);

    bool is_static_lease() const pure
        => (_flags & ObjectFlags.dynamic) == 0;

    // the reservation goes back to the pool that made it, whoever destroys the lease
    override void destroy()
    {
        if (_armed)
        {
            g_app.cancel(&expire);
            _armed = false;
        }
        BaseObject pool = _pool.get;
        if (pool && _address.kind)
            _address.kind.release(pool, _address);
        super.destroy();
    }

protected:

    override bool validate() const pure
        => _address.kind && _client.length;

private:
    LeaseAddress _address;
    Array!ubyte _client;
    bool _armed;
    bool _declined;
    bool _hold;
    String _hostname;
    SysTime _expires;
    MonoTime _deadline;
    ObjectRef!BaseObject _pool;

    void set_expiry(SysTime wall, MonoTime deadline)
    {
        _expires = wall;
        _deadline = deadline;
        mark_set!(typeof(this), "expires")();
        if (_armed)
        {
            g_app.cancel(&expire);
            _armed = false;
        }
        if (is_static_lease() || !g_app)
            return;
        g_app.schedule(deadline, &expire);
        _armed = true;
    }

    void expire(MonoTime)
    {
        _armed = false;
        if (!_hold)
            destroy();
    }
}


unittest
{
    auto pool = Collection!IPPool().create("dhcp-lease-test-pool", ObjectFlags.none, NamedArgument("start", "10.9.4.10"), NamedArgument("end", "10.9.4.10"));
    LeaseAddress address = lease_address(IPAddr(10, 9, 4, 10));
    static immutable ubyte[8] client = [ 1, 2, 3, 4, 5, 6, 7, 8 ];

    DHCPLease bound(const(char)[] name) nothrow @nogc
    {
        assert(pool.reserve(IPAddr(10, 9, 4, 10)));
        DHCPLease lease = Collection!DHCPLease().alloc(name, ObjectFlags.dynamic);
        lease.bind(address, client[], pool);
        Collection!DHCPLease().add(lease);
        return lease;
    }

    // a lease that expires returns its address; one that holds keeps it until removed
    bound("dhcp-lease-test-free").expire(MonoTime());
    assert(pool.used == 0 && !Collection!DHCPLease().get("dhcp-lease-test-free"));
    DHCPLease held = bound("dhcp-lease-test-hold");
    held.hold(true);
    held.expire(MonoTime());
    assert(pool.used == 1 && held.leased == address && held.client == client[]);
    held.destroy();
    assert(pool.used == 0);

    // a reservation is configured by address and mac text, and reports back the same text
    auto fixed = Collection!DHCPLease().create("dhcp-lease-test-fixed", ObjectFlags.none, NamedArgument("address", "10.9.4.20"), NamedArgument("mac", "02:00:00:00:04:01"));
    assert(fixed && fixed.address == IPAddr(10, 9, 4, 20) && fixed.mac == MACAddress(2, 0, 0, 0, 4, 1));
    assert(tconcat(fixed.get("address")) == "10.9.4.20" && tconcat(fixed.get("mac")) == "02:00:00:00:04:01");
    assert(!(fixed.flags & ObjectFlags.invalid));

    fixed.destroy();
    pool.destroy();
}
