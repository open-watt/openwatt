module protocol.ip.link6;

version (ip_stack):
version (inet6):
version (UseInternalIPStack):

import urt.inet;
import urt.time;

import manager.base : dyn_cast;

import router.iface;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;

import protocol.ip : ipv6_multicast_mac;
import protocol.ip.nd : send_neighbour_solicit;
import protocol.ip.neighbour : ResolvePolicy;
import protocol.ip.stack : IPStack, frame_and_send;

nothrow @nogc:


// Any of these may re-enter the stack or destroy interfaces.
struct IPv6LinkOps
{
    bool function(BaseInterface iface) nothrow @nogc accepts;
    const(ubyte)[] function(BaseInterface iface, IPv6Addr next_hop, ubyte[] scratch) nothrow @nogc derive;
    bool function(ref IPStack stack, BaseInterface iface, IPv6Addr target) nothrow @nogc solicit;
    // takes ownership of `pkt`; `link_addr` is null for multicast and is not valid after the call
    void function(Packet* pkt, BaseInterface iface, IPv6Addr next_hop, const(ubyte)[] link_addr) nothrow @nogc transmit;
    ResolvePolicy policy;
}

// The caller keeps `ops` alive until it is unregistered.
bool ipv6_link_register(const(IPv6LinkOps)* ops)
{
    if (!ops || !ops.accepts || !ops.transmit || _link_count == _links.length)
        return false;
    foreach (l; _links[0 .. _link_count])
    {
        if (l is ops)
            return false;
    }
    _links[_link_count++] = ops;
    return true;
}

void ipv6_link_unregister(const(IPv6LinkOps)* ops)
{
    foreach (i; 0 .. _link_count)
    {
        if (_links[i] !is ops)
            continue;
        _links[i] = _links[--_link_count];
        return;
    }
}

const(IPv6LinkOps)* ipv6_link_for(BaseInterface iface)
{
    if (!iface || iface.destroyed)
        return null;
    foreach (l; _links[0 .. _link_count])
    {
        bool accepted = l.accepts(iface);
        if (iface.destroyed)
            return null;
        if (accepted)
            return l;
    }
    return ethernet_link.accepts(iface) ? &ethernet_link : null;
}


private:

__gshared const(IPv6LinkOps)*[2] _links;
__gshared ubyte _link_count;

__gshared immutable IPv6LinkOps ethernet_link = IPv6LinkOps(&ether_accepts, null, &ether_solicit, &ether_transmit);

bool ether_accepts(BaseInterface iface)
    => dyn_cast!EthernetStation(iface) !is null;

bool ether_solicit(ref IPStack stack, BaseInterface iface, IPv6Addr target)
{
    send_neighbour_solicit(stack, target, dyn_cast!EthernetStation(iface));
    return true;
}

void ether_transmit(Packet* pkt, BaseInterface iface, IPv6Addr next_hop, const(ubyte)[] link_addr)
{
    if (link_addr is null)
    {
        MACAddress mac = ipv6_multicast_mac(next_hop);
        return frame_and_send(pkt, iface, mac.b[]);
    }
    frame_and_send(pkt, iface, link_addr);
}
