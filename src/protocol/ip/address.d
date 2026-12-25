module protocol.ip.address;

version (ip_stack):

import urt.inet;
import urt.lifetime;
import urt.string;

import manager;
import manager.base;
import manager.collection;
import manager.features : has;

import protocol.ip.route;
import router.iface;

nothrow @nogc:


final class IPAddress : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("address", address),
                                 Prop!("interface", iface));
nothrow @nogc:

    enum type_name = "ip-address";
    enum path = "/protocol/ip/address";
    enum collection_id = CollectionType.ip_address;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!IPAddress, id, flags);
    }

    ~this()
    {
        address_changed();
    }

    IPNetworkAddress address() const pure
    {
        return _address;
    }
    const(char)[] address(IPNetworkAddress value)
    {
        bool subnet_changed = !_address.addr || !value.addr || _address.prefix_len != value.prefix_len || _address.get_network != value.get_network;
        _address = value;
        mark_set!(typeof(this), "address")();
        address_changed();
        if (subnet_changed)
            restart();
        return null;
    }

    inout(BaseInterface) iface() inout pure
    {
        return _iface;
    }
    const(char)[] iface(BaseInterface value)
    {
        if (!value)
            return "interface cannot be null";
        if (_iface is value)
            return null;
        unsubscribe_iface();
        _iface = value;
        mark_set!(typeof(this), "interface")();
        mark_set!(typeof(this), [ "flags" ])();
        address_changed();
        restart();
        return null;
    }

protected:

    override bool validate() const pure nothrow @nogc
        => _iface !is null;

    override CompletionStatus startup()
    {
        BaseInterface link = _iface.get;
        if (!link || !link.link_up)
            return CompletionStatus.continue_;

        if (_address.addr && _address.prefix_len < 32)
        {
            IPNetworkAddress subnet = IPNetworkAddress(_address.get_network, _address.prefix_len);
            foreach (other; Collection!IPAddress().values)
            {
                IPRoute route = other._connected_route.get;
                if (route && route.connected && route.out_interface is link && route.destination == subnet)
                {
                    _connected_route = route;
                    break;
                }
            }
            if (!_connected_route)
                _connected_route = IPRoute.create_connected(subnet, link);
            if (!_connected_route)
            {
                _fail_reason = "Cannot create connected route";
                return CompletionStatus.error;
            }
        }

        link.subscribe(&iface_state_change);
        _subscribed = true;
        return CompletionStatus.complete;
    }

    override void offline()
    {
        IPRoute route = _connected_route.get;
        _connected_route = null;
        if (!route || !route.connected)
            return;
        foreach (other; Collection!IPAddress().values)
            if (other._connected_route.get is route)
                return;
        route.destroy();
        address_changed();
    }

    override CompletionStatus shutdown()
    {
        unsubscribe_iface();
        return CompletionStatus.complete;
    }

private:
    IPNetworkAddress _address;
    ObjectRef!BaseInterface _iface;
    ObjectRef!IPRoute _connected_route;
    bool _subscribed;

    void unsubscribe_iface()
    {
        if (_subscribed)
        {
            _iface.unsubscribe(&iface_state_change);
            _subscribed = false;
        }
    }

    void iface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.link_down)
            restart();
    }
}


BaseInterface interface_for_address(IPAddr address)
{
    if (!address)
        return null;
    foreach (configured; Collection!IPAddress().values)
        if (configured.address.addr == address)
            return configured.iface;
    return null;
}

bool interface_has_address(BaseInterface iface, IPAddr address)
{
    if (!iface || !address)
        return false;
    foreach (configured; Collection!IPAddress().values)
        if (configured.iface is iface && configured.address.addr == address)
            return true;
    return false;
}

IPAddr source_on_interface(BaseInterface iface, IPAddr remote)
{
    IPAddr source;
    foreach (configured; Collection!IPAddress().values)
    {
        if (configured.iface !is iface)
            continue;
        if (configured.address.contains(remote))
            return configured.address.addr;
        if (!source)
            source = configured.address.addr;
    }
    return source;
}

bool is_broadcast_for_interface(BaseInterface iface, IPAddr address)
{
    if (!iface)
        return false;
    if (address == IPAddr.broadcast)
        return true;
    foreach (configured; Collection!IPAddress().values)
    {
        if (configured.iface !is iface)
            continue;
        if (is_broadcast_for_subnet(configured.address, address))
            return true;
    }
    return false;
}

static if (has!"inet6")
BaseInterface interface_for_address6(IPv6Addr address)
{
    if (!address)
        return null;
    foreach (configured; Collection!IPv6Address().values)
        if (configured.address.addr == address)
            return configured.iface;
    return null;
}

static if (has!"inet6")
final class IPv6Address : BaseObject
{
    alias Properties = AliasSeq!(Prop!("address", address),
                                 Prop!("interface", iface),
                                 Prop!("deprecated", deprecated_));
nothrow @nogc:

    enum type_name = "ipv6-address";
    enum path = "/protocol/ip/address6";
    enum collection_id = CollectionType.ip_address6;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!IPv6Address, id, flags);
    }

    ~this()
    {
        address_changed();
    }

    // Properties
    IPv6NetworkAddress address() const pure
    {
        return _address;
    }
    const(char)[] address(IPv6NetworkAddress value)
    {
        _address = value;
        mark_set!(typeof(this), "address")();
        address_changed();
        return null;
    }

    inout(BaseInterface) iface() inout pure
    {
        return _iface;
    }
    const(char)[] iface(BaseInterface value)
    {
        if (!value)
            return "interface cannot be null";
        if (_iface is value)
            return null;
        _iface = value;
        mark_set!(typeof(this), "interface")();
        mark_set!(typeof(this), [ "flags" ])();
        address_changed();
        return null;
    }

    bool deprecated_() const pure
        => _deprecated;
    void deprecated_(bool value)
    {
        if (_deprecated == value)
            return;
        _deprecated = value;
        mark_set!(typeof(this), "deprecated")();
        ++_address_generation;
    }

protected:

    override bool validate() const pure nothrow @nogc
        => _iface !is null && _address.addr;

private:
    IPv6NetworkAddress _address;
    ObjectRef!BaseInterface _iface;
    bool _deprecated;
}


// Differs after any address is added, changed or removed.
uint address_generation()
    => _address_generation;


private:

__gshared uint _address_generation;

bool is_broadcast_for_subnet(IPNetworkAddress subnet, IPAddr address) pure
    => subnet.prefix_len < 31 && (subnet.get_network() | ~subnet.net_mask()) == address;

void address_changed()
{
    ++_address_generation;
    version (UseInternalIPStack)
    {
        import protocol.ip.stack : bump = bump_route_generation;
        bump();
    }
}


unittest
{
    assert(is_broadcast_for_subnet(IPNetworkAddress(IPAddr(192, 168, 1, 20), 24), IPAddr(192, 168, 1, 255)));
    assert(!is_broadcast_for_subnet(IPNetworkAddress(IPAddr(192, 168, 1, 20), 24), IPAddr(192, 168, 1, 20)));
    assert(!is_broadcast_for_subnet(IPNetworkAddress(IPAddr(192, 168, 1, 20), 31), IPAddr(192, 168, 1, 21)));
}
