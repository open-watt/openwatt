module protocol.dhcp.lease;

version (dhcp_server):

import urt.inet;
import urt.lifetime;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;

import protocol.ip.pool;

import router.iface.mac;

nothrow @nogc:


abstract class LeaseBase : BaseObject
{
    alias Properties = AliasSeq!(Prop!("hostname", hostname),
                                 Prop!("expires", expires),
                                 Prop!("declined", declined, "status", "d"));
nothrow @nogc:

    ~this() {}

    this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags)
    {
        super(type_info, id, flags);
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

    // the client reported the address in use elsewhere; the reservation is held in quarantine until expiry
    bool declined() const pure
        => _declined;
    void declined(bool value)
    {
        _declined = value;
        mark_set!(typeof(this), "declined")();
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
        release();
        super.destroy();
    }

protected:

    abstract void release();

private:
    bool _armed;
    bool _declined;
    String _hostname;
    SysTime _expires;
    MonoTime _deadline;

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
        destroy();
    }
}


final class DHCPLease : LeaseBase
{
    alias Properties = AliasSeq!(Prop!("address", address),
                                 Prop!("mac", mac),
                                 Prop!("pool", pool));
nothrow @nogc:

    ~this() {}

    enum type_name = "dhcp-lease";
    enum path = "/protocol/dhcp/lease";
    enum collection_id = CollectionType.dhcp_lease;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DHCPLease, id, flags);
    }

    IPAddr address() const pure
        => _address;
    const(char)[] address(IPAddr value)
    {
        if (value == IPAddr.any)
            return "address cannot be 0.0.0.0";
        _address = value;
        mark_set!(typeof(this), "address")();
        return null;
    }

    MACAddress mac() const pure
        => _mac;
    void mac(MACAddress value)
    {
        _mac = value;
        mark_set!(typeof(this), "mac")();
    }

    inout(IPPool) pool() inout pure
        => _pool;
    void pool(IPPool value)
    {
        _pool = value;
        mark_set!(typeof(this), "pool")();
    }

protected:

    override bool validate() const pure
        => _address != IPAddr.any && cast(bool)_mac;

    override void release()
    {
        if (IPPool p = _pool.get)
            p.release(_address);
    }

private:
    IPAddr _address;
    MACAddress _mac;
    ObjectRef!IPPool _pool;
}


unittest
{
    import manager.expression : NamedArgument;

    auto pool = Collection!IPPool().create("dhcp-lease-test-pool", ObjectFlags.none,
        NamedArgument("start", IPAddr(10, 9, 8, 1)), NamedArgument("end", IPAddr(10, 9, 8, 4)));

    DHCPLease lease_out(const(char)[] name, ObjectFlags flags)
        => Collection!DHCPLease().create(name, flags, NamedArgument("address", pool.allocate()),
            NamedArgument("mac", MACAddress(2, 0, 0, 0, 0, 1)), NamedArgument("pool", pool));

    // the timer frees the address, and the name once the collection is swept
    auto lease = lease_out("dhcp-lease-test", ObjectFlags.dynamic);
    IPAddr address = lease.address;
    lease.expire_in(60.seconds);
    assert(!lease.is_static_lease && lease.deadline > getTime() + 50.seconds && lease.deadline <= getTime() + 60.seconds);
    lease.expire_in(10.seconds);
    assert(lease.deadline <= getTime() + 10.seconds && pool.is_allocated(address));
    lease.expire(lease.deadline);
    assert(!pool.is_allocated(address) && pool.used == 0);
    Collection!DHCPLease().update_all();
    assert(!Collection!DHCPLease().get("dhcp-lease-test"));

    // a declined address stays reserved until its quarantine ends
    lease = lease_out("dhcp-lease-test", ObjectFlags.dynamic);
    address = lease.address;
    lease.declined = true;
    lease.expire_in(600.seconds);
    assert(pool.is_allocated(address) && pool.allocate(address) != address);
    lease.expire(lease.deadline);
    assert(!pool.is_allocated(address) && pool.used == 1);

    // a static lease never expires, and gives its address back when removed
    lease = lease_out("dhcp-lease-test-static", ObjectFlags.none);
    lease.expire_in(1.seconds);
    assert(lease.is_static_lease && !lease._armed && pool.used == 2);
    lease.destroy();
    assert(pool.used == 1);

    pool.destroy();
    Collection!DHCPLease().update_all();
}
