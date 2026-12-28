module protocol.dhcp.server_ipv4;

version (dhcp_server):

import urt.inet;

import manager.base : BaseObject;

import protocol.dhcp.lease;
import protocol.ip.pool;

nothrow @nogc:


immutable AddressKind ipv4_kind = AddressKind(&overlaps, &reserve, &release, &allocate);

LeaseAddress lease_address(IPAddr addr) pure
{
    LeaseAddress r;
    r.kind = &ipv4_kind;
    r.b[0 .. 4] = addr.b[];
    r.prefix_len = 32;
    return r;
}

IPAddr to_ipv4(ref const LeaseAddress address) pure
{
    IPAddr r;
    r.b = address.b[0 .. 4];
    return r;
}


private:

inout(IPPool) ip_pool(inout(BaseObject) pool) pure
    => cast(inout(IPPool))cast(inout(void)*)pool;

bool overlaps(const BaseObject a, const BaseObject b)
{
    const IPPool p = ip_pool(a), q = ip_pool(b);
    return p.start <= q.end && q.start <= p.end;
}

bool reserve(BaseObject pool, ref const LeaseAddress address)
    => ip_pool(pool).reserve(to_ipv4(address));

void release(BaseObject pool, ref const LeaseAddress address)
    => ip_pool(pool).release(to_ipv4(address));

bool allocate(BaseObject pool, ref LeaseAddress address)
{
    IPAddr addr = ip_pool(pool).allocate();
    address.b[0 .. 4] = addr.b[];
    return addr != IPAddr.any;
}
