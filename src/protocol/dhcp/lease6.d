module protocol.dhcp.lease6;

version (dhcp_server):
version (inet6):

import urt.inet;
import urt.lifetime;
import urt.string;

import manager;
import manager.base;
import manager.collection;

import protocol.dhcp.lease;
import protocol.ip.pool;

nothrow @nogc:


final class DHCP6Lease : LeaseBase
{
    alias Properties = AliasSeq!(Prop!("address", address),
                                 Prop!("prefix-length", prefix_length),
                                 Prop!("duid", duid),
                                 Prop!("iaid", iaid),
                                 Prop!("pool", pool));
nothrow @nogc:

    ~this() {}

    enum type_name = "dhcp6-lease";
    enum path = "/protocol/dhcp/lease6";
    enum collection_id = CollectionType.dhcp6_lease;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DHCP6Lease, id, flags);
    }

    IPv6Addr address() const pure
        => _address;
    const(char)[] address(IPv6Addr value)
    {
        if (value == IPv6Addr.any)
            return "address cannot be ::";
        if (in_use)
            return in_use_error;
        release();
        _address = value;
        mark_set!(typeof(this), "address")();
        return null;
    }

    ubyte prefix_length() const pure
        => _prefix_length;
    const(char)[] prefix_length(ubyte value)
    {
        if (value == 0 || value > 128)
            return "prefix-length must be 1-128";
        if (in_use)
            return in_use_error;
        release();
        _prefix_length = value;
        mark_set!(typeof(this), "prefix-length")();
        return null;
    }

    ref const(String) duid() const pure
        => _duid;
    const(char)[] duid(String value)
    {
        if (in_use)
            return in_use_error;
        _duid = value.move;
        mark_set!(typeof(this), "duid")();
        return null;
    }

    uint iaid() const pure
        => _iaid;
    const(char)[] iaid(uint value)
    {
        if (in_use)
            return in_use_error;
        _iaid = value;
        mark_set!(typeof(this), "iaid")();
        return null;
    }

    inout(IPv6Pool) pool() inout pure
        => _pool;
    const(char)[] pool(IPv6Pool value)
    {
        if (in_use)
            return in_use_error;
        release();
        _pool = value;
        mark_set!(typeof(this), "pool")();
        return null;
    }

    IPv6NetworkAddress network() const
        => IPv6NetworkAddress(_address, _prefix_length);

    bool is_prefix() const pure
        => _prefix_length < 128;

    // false if someone else has the address or prefix
    bool reserve(IPv6Pool pool)
    {
        if (_epoch == pool.epoch)
            return true;
        release();
        if (!pool.reserve(network))
            return false;
        hold(pool);
        return true;
    }

    void hold(IPv6Pool pool)
    {
        _holder = pool;
        _epoch = pool.epoch;
    }

protected:

    override bool validate() const pure
        => _address != IPv6Addr.any && !_duid.empty;

    override void release()
    {
        IPv6Pool p = _holder.get;
        if (p && _epoch == p.epoch)
            p.release(network);
        _holder = null;
        _epoch = 0;
    }

private:
    enum in_use_error = "a client holds this lease; add a static one to change it";

    IPv6Addr _address;
    ubyte _prefix_length = 128;
    uint _iaid;
    String _duid;
    uint _epoch;
    ObjectRef!IPv6Pool _pool;
    ObjectRef!IPv6Pool _holder;

    bool in_use() const pure
        => !is_static_lease && _epoch != 0;
}
