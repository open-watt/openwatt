module protocol.ip.nd;

version (ip_stack):
version (inet6):
version (UseInternalIPStack):

import urt.array;
import urt.endian;
import urt.hash;
import urt.inet;
import urt.log;
import urt.mem.temp : tconcat;
import urt.time;

import manager.base;
import manager.collection;
import manager.expression : NamedArgument;
import manager.features : has;

import router.iface;
import router.iface.endpoint : foreach_ether_station;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;

import protocol.ip : IPv6Header, IPProtocol, ipv6_multicast_mac, load_ipv6_address, pseudo_header_checksum_v6, store_ipv6_address;
import protocol.ip.address;
import protocol.ip.icmp6 : Icmp6Type;
import protocol.ip.mld;
import protocol.ip.neighbour;
import protocol.ip.pool : no_expiry;
import protocol.ip.route;
import protocol.ip.stack;

//version = DebugND;

private alias log = Log!"nd";

nothrow @nogc:


enum NDOption : ubyte
{
    none             = 0,
    source_link_addr = 1,
    target_link_addr = 2,
    prefix_info      = 3,
    redirected_hdr   = 4,
    mtu              = 5,
    rdnss            = 25,
}


IPv6Addr solicited_node(IPv6Addr address) pure
    => IPv6Addr(0xFF02, 0, 0, 0, 0, 1, 0xFF00 | (address.s[6] & 0xFF), address.s[7]);

IPv6Addr link_local_for(MACAddress mac) pure
{
    IPv6Addr address;
    address.s[0] = 0xFE80;
    address.s[4] = cast(ushort)((mac.b[0] ^ 0x02) << 8 | mac.b[1]);
    address.s[5] = cast(ushort)(mac.b[2] << 8 | 0xFF);
    address.s[6] = cast(ushort)(0xFE00 | mac.b[3]);
    address.s[7] = cast(ushort)(mac.b[4] << 8 | mac.b[5]);
    return address;
}

IPv6Addr link_local_of(BaseInterface iface)
{
    foreach (address; Collection!IPv6Address().values)
        if (address.iface is iface && address.address.addr.is_link_local)
            return address.address.addr;
    return IPv6Addr.any;
}

bool is_our_ip_v6(IPv6Addr ip, BaseInterface iface)
{
    foreach (address; Collection!IPv6Address().values)
        if (address.iface is iface && address.address.addr == ip)
            return true;
    return false;
}

void send_neighbour_solicit(ref IPStack stack, IPv6Addr target, EthernetStation iface)
{
    IPv6Addr source = stack.select_source_v6_on_iface(target, iface);
    if (source == IPv6Addr.any)
        return;
    IPv6Addr destination = solicited_node(target);

    align(size_t.sizeof) ubyte[IPv6Header.sizeof + 32] buffer = void;
    size_t message_length = build_ns_na(buffer[], Icmp6Type.neighbour_solicit, 0, source, destination, target, iface.mac, NDOption.source_link_addr);

    version (DebugND)
        write_log(Severity.debug_, "nd", null, "solicit who-has ", target, " on ", iface.name, " (src=", source, ")");

    iface.send(ipv6_multicast_mac(destination), buffer[0 .. IPv6Header.sizeof + message_length], EtherType.ip6);
}

void on_neighbour_solicit(ref IPStack stack, ref const IPv6Header ip, const(ubyte)[] message, BaseInterface iface, const(Packet)* packet)
{
    EthernetStation station = dyn_cast!EthernetStation(iface);
    if (!station || packet.type != PacketType.ethernet || message.length < 24 || ip.hop_limit != 255 || message[1] != 0)
        return;
    const(ubyte)[] options = message[24 .. $];
    if (!valid_options(options))
        return;

    IPv6Addr target = load_ipv6_address(message.ptr + 8);
    if (target.is_multicast)
        return;
    IPv6Addr source = ip.src_addr;
    const(ubyte)[] source_link_address = find_option(options, NDOption.source_link_addr);
    if (source_link_address.length != 0 && source_link_address.length != 6)
        return;

    version (DebugND)
        write_log(Severity.trace, "nd", null, "rx solicit for ", target, " from ", source, " on ", iface.name);

    if (source == IPv6Addr.any)
    {
        if (ip.dst_addr != solicited_node(target) || source_link_address.length != 0)
            return;
        if (packet.hdr!Ethernet.src == station.mac)
            return;
        if (defeat_dad(stack, target, iface) || slaac_dad_defeat(stack, target, iface))
            return;
        if (is_our_ip_v6(target, iface))
            send_neighbour_advert(stack, target, IPv6Addr.linkLocal_allNodes, station, false, null);
        return;
    }

    if (ip.dst_addr.is_multicast && ip.dst_addr != solicited_node(target))
        return;
    if (ip.dst_addr.is_multicast && source_link_address.length == 0)
        return;
    if (!is_our_ip_v6(target, iface))
        return;
    if (source_link_address.length)
        stack.neighbour_v6_cache.observe(source, iface, source_link_address);

    MACAddress destination = packet.hdr!Ethernet.src;
    send_neighbour_advert(stack, target, source, station, true, &destination);
}

void on_neighbour_advert(ref IPStack stack, ref const IPv6Header ip, const(ubyte)[] message, BaseInterface iface)
{
    if (!iface || message.length < 24 || ip.hop_limit != 255 || message[1] != 0 || ip.src_addr == IPv6Addr.any)
        return;
    const(ubyte)[] options = message[24 .. $];
    if (!valid_options(options))
        return;

    IPv6Addr target = load_ipv6_address(message.ptr + 8);
    if (target.is_multicast)
        return;
    uint flags = bigEndianToNative!uint(message[4 .. 8]);
    bool router = (flags & 0x8000_0000) != 0;
    bool solicited = (flags & 0x4000_0000) != 0;
    bool override_ = (flags & 0x2000_0000) != 0;
    if (solicited && ip.dst_addr.is_multicast)
        return;

    const(ubyte)[] target_link_address = find_option(options, NDOption.target_link_addr);
    if (target_link_address.length != 0 && target_link_address.length != 6)
        return;
    if (defeat_dad(stack, target, iface) || slaac_dad_defeat(stack, target, iface))
        return;
    version (DebugND)
        write_log(Severity.debug_, "nd", null, "rx advert ", target, target_link_address.length == 6 ? " is-at tlla" : " (no tlla)", " on ", iface.name);

    stack.neighbour_v6_cache.advertise(target, iface, target_link_address, router, solicited, override_);
}

void on_router_solicit(ref IPStack stack, ref const IPv6Header ip, const(ubyte)[] message, BaseInterface iface)
{
    EthernetStation station = dyn_cast!EthernetStation(iface);
    if (!station || ip.hop_limit != 255 || message.length < 8 || message[1] != 0)
        return;
    const(ubyte)[] options = message[8 .. $];
    if (!valid_options(options))
        return;

    IPv6Addr source = ip.src_addr;
    const(ubyte)[] source_link_address = find_option(options, NDOption.source_link_addr);
    if (source_link_address.length != 0 && source_link_address.length != 6)
        return;
    if (source == IPv6Addr.any && source_link_address.length)
        return;
    if (source == IPv6Addr.any && ip.dst_addr != IPv6Addr.linkLocal_routers)
        return;
    if (source != IPv6Addr.any && source_link_address.length)
        stack.neighbour_v6_cache.observe(source, iface, source_link_address);

    version (DebugND)
        write_log(Severity.debug_, "nd", null, "rx router-solicit from ", source, " on ", iface.name);

    static if (has!"ipv6_ra")
    {
        import protocol.ip.ra : RAService;
        foreach (service; Collection!RAService().values)
            if (service.iface is iface)
                service.solicited();
    }
}

void on_router_advert(ref IPStack stack, ref const IPv6Header ip, const(ubyte)[] message, BaseInterface iface)
{
    EthernetStation station = dyn_cast!EthernetStation(iface);
    if (!station || !station.link_up || message.length < 16 || message[1] != 0 || ip.hop_limit != 255 || !ip.src_addr.is_link_local)
        return;
    const(ubyte)[] options = message[16 .. $];
    if (!valid_options(options))
        return;
    IPv6Addr router = ip.src_addr;

    version (DebugND)
        write_log(Severity.debug_, "nd", null, "rx router-advert from ", router, " on ", iface.name);

    MonoTime now = getTime();
    SlaacIface* state = slaac_iface_state(station);
    state.ra_seen = link_local_of(station) != IPv6Addr.any;

    ra_route(station, IPv6NetworkAddress(IPv6Addr.any, 0), router, bigEndianToNative!ushort(message[6 .. 8]), now);

    while (options.length)
    {
        size_t length = options[1] * 8;
        switch (options[0])
        {
            case NDOption.source_link_addr:
                if (length == 8)
                    stack.neighbour_v6_cache.observe(router, iface, options[2 .. 8]);
                break;
            case NDOption.prefix_info:
                if (length == 32)
                    ra_prefix(stack, station, options[0 .. 32], now);
                break;
            version (dns_client)
            {
            case NDOption.rdnss:
                ra_dns(station, options[0 .. length], now);
                break;
            }
            default:
                break;
        }
        options = options[length .. $];
    }
}

version (dns_client)
size_t ra_dns_servers(InetAddress[] servers)
{
    MonoTime now = getTime();
    size_t n;
    foreach (ref s; _ra_dns)
        if (n < servers.length && s.live(now))
            servers[n++] = InetAddress(s.address, 53, 0, s.address.is_link_local ? s.iface.scope_id : 0);
    return n;
}

void slaac_update(ref IPStack stack, MonoTime now)
{
    foreach_ether_station((EthernetStation station) {
        SlaacIface* state = slaac_iface_state(station);
        if (!station.running)
        {
            if (state.online)
                retire_slaac(stack, station);
            state.online = false;
            state.rs_sent = 0;
            state.ra_seen = false;
            return;
        }
        if (!state.online || state.mac != station.mac)
        {
            if (state.online)
                retire_slaac(stack, station);
            state.online = true;
            state.mac = station.mac;
            state.rs_sent = 0;
            state.ra_seen = false;
        }
        if (!station.link_up)
            return;
        IPv6Addr source = link_local_of(station);
        if (source == IPv6Addr.any || state.ra_seen || state.rs_sent >= max_rtr_solicitations)
            return;
        if (state.rs_sent != 0 && now - state.last_rs < rtr_solicitation_interval)
            return;
        ++state.rs_sent;
        state.last_rs = now;
        send_router_solicit(station, source);
    });

    for (size_t i = _slaac_prefixes.length; i > 0; --i)
    {
        ref prefix = _slaac_prefixes[i - 1];
        BaseInterface iface = prefix.iface.get;
        if (!iface || (iface.flags & ObjectFlags.slave) || now >= prefix.valid_until)
        {
            remove_slaac_prefix(stack, i - 1);
            continue;
        }
        if (iface.running && prefix.dad_in_flight && now - prefix.dad_sent >= dad_window)
        {
            prefix.dad_in_flight = false;
            create_slaac_address(prefix);
        }
        if (IPv6Address address = prefix.address.get)
            address.deprecated_ = now >= prefix.preferred_until;
    }

    for (size_t i = _slaac_routes.length; i > 0; --i)
    {
        ref route = _slaac_routes[i - 1];
        BaseInterface iface = route.iface.get;
        if (!iface || (iface.flags & ObjectFlags.slave) || now >= route.expires)
            remove_slaac_route(i - 1);
    }

    for (size_t i = _slaac_ifaces.length; i > 0; --i)
    {
        EthernetStation station = _slaac_ifaces[i - 1].iface.get;
        if (!station)
            _slaac_ifaces.removeSwapLast(i - 1);
        else if ((station.flags & ObjectFlags.slave) && _slaac_ifaces[i - 1].online)
        {
            retire_slaac(stack, station);
            _slaac_ifaces[i - 1].online = false;
            _slaac_ifaces[i - 1].rs_sent = 0;
            _slaac_ifaces[i - 1].ra_seen = false;
        }
    }
}

// A locally advertised prefix is applied to the advertising link exactly as a received one would be
void slaac_apply(ref IPStack stack, EthernetStation iface, IPv6NetworkAddress prefix, uint valid, uint preferred, MonoTime now)
{
    ra_route(iface, prefix, IPv6Addr.any, valid, now);
    ra_autonomous(stack, iface, prefix, valid, preferred, now);
}

void slaac_withdraw(ref IPStack stack, EthernetStation iface, IPv6NetworkAddress prefix, MonoTime now)
{
    ra_route(iface, prefix, IPv6Addr.any, 0, now);
    foreach (i, ref state; _slaac_prefixes[])
    {
        if (state.iface.get !is iface || state.formed.s[0 .. 4] != prefix.addr.s[0 .. 4])
            continue;
        remove_slaac_prefix(stack, i);
        return;
    }
}

void nd_update(ref IPStack stack, MonoTime now)
{
    update_link_locals(stack, now);
    update_address_memberships(stack);
}


private:

enum ubyte max_rtr_solicitations     = 3;
enum Duration rtr_solicitation_interval = 4.seconds;
enum Duration dad_window             = 1.seconds;
enum uint max_lifetime_s             = 0x00FF_FFFF;     // clamp; routers re-advertise long before this
enum Duration valid_floor            = 7200.seconds;    // RFC 4862 5.5.3(e): unauthenticated RAs cannot cut below this

struct SlaacIface
{
    ObjectRef!EthernetStation iface;
    MonoTime last_rs;
    MACAddress mac;
    ubyte rs_sent;
    bool ra_seen;
    bool online;
}

struct SlaacLinks
{
nothrow @nogc:
    void changed(ActiveObject link, StateSignal signal)
    {
        if (signal != StateSignal.link_down && signal != StateSignal.destroyed)
            return;
        version (dns_client)
            drop_ra_dns(link);
        foreach (i, ref state; _slaac_ifaces[])
        {
            if (state.iface.get !is link)
                continue;
            state.rs_sent = 0;
            state.ra_seen = false;
            if (signal == StateSignal.destroyed)
                _slaac_ifaces.removeSwapLast(i);
            break;
        }
    }
}

struct SlaacPrefix
{
    IPv6Addr formed;
    MonoTime valid_until;
    MonoTime preferred_until;
    MonoTime dad_sent;
    ObjectRef!BaseInterface iface;
    ObjectRef!IPv6Address address;
    bool dad_in_flight;
    bool duplicate;
    bool joined;
}

struct SlaacRoute
{
    IPv6NetworkAddress destination;
    IPv6Addr gateway;
    MonoTime expires;
    ObjectRef!BaseInterface iface;
    ObjectRef!IPv6Route route;
}

version (dns_client)
{
    struct RADNSServer
    {
    nothrow @nogc:
        IPv6Addr address;
        MonoTime expires;
        ObjectRef!BaseInterface iface;

        bool live(MonoTime now) const
            => expires > now && iface;
    }

    __gshared RADNSServer[4] _ra_dns;
}
__gshared SlaacLinks        _slaac_links;
__gshared Array!SlaacIface  _slaac_ifaces;
__gshared Array!SlaacPrefix _slaac_prefixes;
__gshared Array!SlaacRoute  _slaac_routes;

SlaacIface* slaac_iface_state(EthernetStation iface)
{
    foreach (ref state; _slaac_ifaces[])
        if (state.iface.get is iface)
            return &state;
    SlaacIface state;
    state.iface = iface;
    iface.subscribe(&_slaac_links.changed);
    _slaac_ifaces ~= state;
    return &_slaac_ifaces[$ - 1];
}

void send_router_solicit(EthernetStation iface, IPv6Addr source)
{
    enum size_t message_length = 16;
    align(size_t.sizeof) ubyte[IPv6Header.sizeof + message_length] buffer = void;

    auto header = cast(IPv6Header*)buffer.ptr;
    header.ver_tc_flow[] = 0;
    header.ver_tc_flow[0] = 0x60;
    storeBigEndian(cast(ushort*)header.payload_length.ptr, ushort(message_length));
    header.next_header = IPProtocol.icmp6;
    header.hop_limit = 255;
    header.src_addr = source;
    header.dst_addr = IPv6Addr.linkLocal_routers;

    ubyte* message = buffer.ptr + IPv6Header.sizeof;
    message[0 .. message_length] = 0;
    message[0] = Icmp6Type.router_solicit;
    message[8] = NDOption.source_link_addr;
    message[9] = 1;
    message[10 .. 16] = iface.mac.b[];

    ushort pseudo = pseudo_header_checksum_v6(header.src, header.dst, uint(message_length), IPProtocol.icmp6);
    storeBigEndian(cast(ushort*)(message + 2), internet_checksum(message[0 .. message_length], pseudo));

    version (DebugND)
        write_log(Severity.debug_, "nd", null, "solicit routers on ", iface.name);

    iface.send(ipv6_multicast_mac(IPv6Addr.linkLocal_routers), buffer[], EtherType.ip6);
}

version (dns_client)
void ra_dns(EthernetStation iface, const(ubyte)[] option, MonoTime now)
{
    if (option.length < 24 || option.length % 16 != 8)
        return;
    uint lifetime = bigEndianToNative!uint(option[4 .. 8]);
    MonoTime expires = lifetime == uint.max ? no_expiry : now + lifetime.seconds;
    for (option = option[8 .. $]; option.length; option = option[16 .. $])
    {
        IPv6Addr address = load_ipv6_address(option.ptr);
        RADNSServer* slot;
        foreach (ref s; _ra_dns)
        {
            if (s.address == address && s.iface.get is iface)
            {
                slot = &s;
                break;
            }
            if (!slot && !s.live(now))
                slot = &s;
        }
        if (!slot || address.is_multicast || address == IPv6Addr.any)
            continue;
        slot.address = address;
        slot.expires = expires;
        slot.iface = iface;
    }
}

void ra_route(EthernetStation iface, IPv6NetworkAddress destination, IPv6Addr gateway, uint lifetime, MonoTime now)
{
    foreach (i, ref state; _slaac_routes[])
    {
        if (state.destination != destination || state.gateway != gateway || state.iface.get !is iface)
            continue;
        if (lifetime == 0)
            remove_slaac_route(i);
        else
        {
            state.expires = now + lifetime.seconds;
            if (!state.route)
                state.route = create_slaac_route(iface, destination, gateway);
        }
        return;
    }
    if (lifetime == 0)
        return;

    SlaacRoute state;
    state.destination = destination;
    state.gateway = gateway;
    state.iface = iface;
    state.expires = now + lifetime.seconds;
    state.route = create_slaac_route(iface, destination, gateway);
    if (!state.route)
    {
        log.error("failed to create dynamic route ", destination);
        return;
    }
    _slaac_routes ~= state;
    if (gateway == IPv6Addr.any)
        log.info("on-link ", destination, " on ", iface.name, " (lifetime ", lifetime, "s)");
    else
        log.info("default route via ", gateway, " on ", iface.name, " (lifetime ", lifetime, "s)");
}

IPv6Route create_slaac_route(EthernetStation iface, IPv6NetworkAddress destination, IPv6Addr gateway)
{
    const(char)[] name = Collection!IPv6Route().generate_name(tconcat(iface.name[], ".ra"));
    if (gateway == IPv6Addr.any)
        return Collection!IPv6Route().create(name, ObjectFlags.dynamic, NamedArgument("destination", destination), NamedArgument("out-interface", cast(BaseInterface)iface));
    return Collection!IPv6Route().create(name, ObjectFlags.dynamic, NamedArgument("destination", destination), NamedArgument("gateway", gateway), NamedArgument("out-interface", cast(BaseInterface)iface));
}

void remove_slaac_route(size_t index)
{
    if (IPv6Route route = _slaac_routes[index].route.get)
        route.destroy();
    _slaac_routes.removeSwapLast(index);
}

void ra_prefix(ref IPStack stack, EthernetStation iface, const(ubyte)[] option, MonoTime now)
{
    ubyte prefix_length = option[2];
    ubyte flags = option[3];
    // Ethernet frames can leave these fields two bytes off a word boundary.
    uint valid = bigEndianToNative!uint(option[4 .. 8]);
    uint preferred = bigEndianToNative!uint(option[8 .. 12]);
    if (prefix_length > 128 || preferred > valid)
        return;
    IPv6NetworkAddress prefix = IPv6NetworkAddress(load_ipv6_address(option.ptr + 16), prefix_length);
    prefix.addr = prefix.get_network;
    if (prefix.addr.is_link_local || prefix.addr.is_multicast)
        return;
    if (valid > max_lifetime_s)
        valid = max_lifetime_s;
    if (preferred > max_lifetime_s)
        preferred = max_lifetime_s;

    if (flags & 0x80)
        ra_route(iface, prefix, IPv6Addr.any, valid, now);
    if (flags & 0x40)
        ra_autonomous(stack, iface, prefix, valid, preferred, now);
}

void ra_autonomous(ref IPStack stack, EthernetStation iface, IPv6NetworkAddress prefix, uint valid, uint preferred, MonoTime now)
{
    if (prefix.prefix_len != 64)
    {
        log.warning("ignoring RA prefix ", prefix, ": SLAAC needs a /64 for the interface identifier");
        return;
    }
    foreach (ref state; _slaac_prefixes[])
    {
        if (state.iface.get !is iface || state.formed.s[0 .. 4] != prefix.addr.s[0 .. 4])
            continue;
        Duration remaining = state.valid_until - now;
        if (valid.seconds > valid_floor || valid.seconds > remaining)
            state.valid_until = now + valid.seconds;
        else if (remaining > valid_floor)
            state.valid_until = now + valid_floor;
        state.preferred_until = now + preferred.seconds;
        return;
    }
    if (valid == 0)
        return;

    IPv6Addr link_local = link_local_of(iface);
    if (link_local == IPv6Addr.any)
        return;
    SlaacPrefix state;
    state.formed = prefix.addr;
    state.formed.s[4 .. 8] = link_local.s[4 .. 8];
    state.valid_until = now + valid.seconds;
    state.preferred_until = now + preferred.seconds;
    state.dad_sent = now;
    state.iface = iface;
    state.dad_in_flight = true;
    state.joined = mld_join(stack, solicited_node(state.formed), iface);
    if (!state.joined)
        return;
    _slaac_prefixes ~= state;
    send_slaac_dad(iface, state.formed);
}

void send_slaac_dad(EthernetStation iface, IPv6Addr address)
{
    align(size_t.sizeof) ubyte[IPv6Header.sizeof + 24] buffer = void;
    size_t message_length = build_ns_na(buffer[], Icmp6Type.neighbour_solicit, 0, IPv6Addr.any, solicited_node(address), address, MACAddress(), NDOption.none);
    iface.send(ipv6_multicast_mac(solicited_node(address)), buffer[0 .. IPv6Header.sizeof + message_length], EtherType.ip6);
}

void create_slaac_address(ref SlaacPrefix state)
{
    if (state.duplicate)
        return;
    BaseInterface iface = state.iface.get;
    if (!iface)
        return;
    const(char)[] name = Collection!IPv6Address().generate_name(tconcat(iface.name[], ".slaac"));
    state.address = Collection!IPv6Address().create(name, ObjectFlags.dynamic, NamedArgument("address", IPv6NetworkAddress(state.formed, 128)), NamedArgument("interface", iface));
    if (!state.address)
    {
        state.dad_sent = getTime();
        state.dad_in_flight = true;
        log.error("failed to create dynamic IPv6Address");
        return;
    }
    log.info("SLAAC address ", state.formed, " on ", iface.name);
}

bool slaac_dad_defeat(ref IPStack stack, IPv6Addr target, BaseInterface iface)
{
    foreach (ref state; _slaac_prefixes[])
    {
        if (!state.dad_in_flight || state.formed != target || state.iface.get !is iface)
            continue;
        state.dad_in_flight = false;
        state.duplicate = true;
        if (state.joined)
            mld_leave(stack, solicited_node(target), iface);
        state.joined = false;
        log.warning("DAD: ", target, " already in use on ", iface.name, "; address suppressed");
        return true;
    }
    return false;
}

void remove_slaac_prefix(ref IPStack stack, size_t index)
{
    ref state = _slaac_prefixes[index];
    BaseInterface iface = state.iface.get;
    if (IPv6Address address = state.address.get)
        address.destroy();
    if (state.joined && iface)
        mld_leave(stack, solicited_node(state.formed), iface);
    _slaac_prefixes.removeSwapLast(index);
}

void retire_slaac(ref IPStack stack, EthernetStation iface)
{
    for (size_t i = _slaac_prefixes.length; i > 0; --i)
        if (_slaac_prefixes[i - 1].iface.get is iface)
            remove_slaac_prefix(stack, i - 1);
    for (size_t i = _slaac_routes.length; i > 0; --i)
        if (_slaac_routes[i - 1].iface.get is iface)
            remove_slaac_route(i - 1);
    version (dns_client)
        drop_ra_dns(iface);
}

version (dns_client)
void drop_ra_dns(const ActiveObject iface)
{
    foreach (ref s; _ra_dns)
        if (s.iface.get is iface)
            s.expires = MonoTime();
}

enum LinkLocalPhase : ubyte
{
    down,
    tentative,
    duplicate,
    assigned,
}

struct LinkLocalState
{
    ObjectRef!EthernetStation iface;
    ObjectRef!IPv6Address address;
    MonoTime dad_started;
    IPv6Addr candidate;
    MACAddress mac;
    LinkLocalPhase phase;
    bool joined;
}

struct AddressMembership
{
    IPv6Addr group;
    ObjectRef!IPv6Address address;
    ObjectRef!BaseInterface iface;
}

__gshared Array!LinkLocalState _link_locals;
__gshared Array!AddressMembership _address_memberships;

void update_link_locals(ref IPStack stack, MonoTime now)
{
    foreach_ether_station((EthernetStation station) {
        LinkLocalState* state = link_local_state(station);
        if (!station.running)
        {
            stop_link_local(stack, *state);
            return;
        }
        if (state.phase == LinkLocalPhase.down || state.mac != station.mac || (state.phase == LinkLocalPhase.assigned && !state.address))
        {
            stop_link_local(stack, *state);
            start_link_local(stack, *state, station, now);
            return;
        }
        if (state.phase == LinkLocalPhase.tentative && now - state.dad_started >= dad_window)
            assign_link_local(*state, station, now);
    });

    for (size_t i = _link_locals.length; i > 0; --i)
    {
        ref state = _link_locals[i - 1];
        EthernetStation station = state.iface.get;
        if (!station)
        {
            if (IPv6Address address = state.address.get)
                address.destroy();
            _link_locals.removeSwapLast(i - 1);
        }
        else if ((station.flags & ObjectFlags.slave) && state.phase != LinkLocalPhase.down)
            stop_link_local(stack, state);
    }
}

LinkLocalState* link_local_state(EthernetStation iface)
{
    foreach (ref state; _link_locals[])
        if (state.iface.get is iface)
            return &state;
    LinkLocalState state;
    state.iface = iface;
    _link_locals ~= state;
    return &_link_locals[$ - 1];
}

void start_link_local(ref IPStack stack, ref LinkLocalState state, EthernetStation iface, MonoTime now)
{
    state.mac = iface.mac;
    state.candidate = link_local_for(iface.mac);
    state.phase = LinkLocalPhase.tentative;
    state.dad_started = now;
    state.joined = mld_join(stack, solicited_node(state.candidate), iface);

    align(size_t.sizeof) ubyte[IPv6Header.sizeof + 24] buffer = void;
    size_t message_length = build_ns_na(buffer[], Icmp6Type.neighbour_solicit, 0, IPv6Addr.any, solicited_node(state.candidate), state.candidate, MACAddress(), NDOption.none);
    iface.send(ipv6_multicast_mac(solicited_node(state.candidate)), buffer[0 .. IPv6Header.sizeof + message_length], EtherType.ip6);
}

void stop_link_local(ref IPStack stack, ref LinkLocalState state)
{
    EthernetStation iface = state.iface.get;
    if (IPv6Address address = state.address.get)
        address.destroy();
    if (state.joined && iface)
        mld_leave(stack, solicited_node(state.candidate), iface);
    state.address = null;
    state.candidate = IPv6Addr.any;
    state.phase = LinkLocalPhase.down;
    state.joined = false;
}

void assign_link_local(ref LinkLocalState state, EthernetStation iface, MonoTime now)
{
    const(char)[] name = Collection!IPv6Address().generate_name(tconcat(iface.name[], ".ll"));
    state.address = Collection!IPv6Address().create(name, ObjectFlags.dynamic, NamedArgument("address", IPv6NetworkAddress(state.candidate, 64)), NamedArgument("interface", cast(BaseInterface)iface));
    if (!state.address)
    {
        state.dad_started = now;
        log.error("failed to create link-local IPv6Address for ", iface.name);
        return;
    }
    state.phase = LinkLocalPhase.assigned;
}

bool defeat_dad(ref IPStack stack, IPv6Addr target, BaseInterface iface)
{
    foreach (ref state; _link_locals[])
    {
        if (state.phase != LinkLocalPhase.tentative || state.candidate != target || state.iface.get !is iface)
            continue;
        state.phase = LinkLocalPhase.duplicate;
        if (state.joined)
            mld_leave(stack, solicited_node(target), iface);
        state.joined = false;
        log.warning("DAD: ", target, " already in use on ", iface.name, "; address suppressed");
        return true;
    }
    return false;
}

void update_address_memberships(ref IPStack stack)
{
    for (size_t i = _address_memberships.length; i > 0; --i)
    {
        ref membership = _address_memberships[i - 1];
        IPv6Address address = membership.address.get;
        BaseInterface iface = membership.iface.get;
        if (!address || !iface || !iface.running || (iface.flags & ObjectFlags.slave) || address.iface !is iface || solicited_node(address.address.addr) != membership.group)
        {
            if (iface)
                mld_leave(stack, membership.group, iface);
            _address_memberships.removeSwapLast(i - 1);
        }
    }

    foreach (address; Collection!IPv6Address().values)
    {
        BaseInterface iface = address.iface;
        if (!iface || !iface.running || (iface.flags & ObjectFlags.slave) || managed_link_local(address))
            continue;
        bool found;
        foreach (ref membership; _address_memberships[])
        {
            if (membership.address.get is address)
            {
                found = true;
                break;
            }
        }
        if (found)
            continue;

        AddressMembership membership;
        membership.group = solicited_node(address.address.addr);
        membership.address = address;
        membership.iface = iface;
        if (mld_join(stack, membership.group, iface))
            _address_memberships ~= membership;
    }
}

bool managed_link_local(IPv6Address address)
{
    foreach (ref state; _link_locals[])
        if (state.address.get is address)
            return true;
    return false;
}

size_t build_ns_na(ubyte[] buffer, Icmp6Type type, uint flags, IPv6Addr source, IPv6Addr destination, IPv6Addr target, MACAddress link_address, NDOption option)
{
    size_t message_length = option == NDOption.none ? 24 : 32;
    auto header = cast(IPv6Header*)buffer.ptr;
    header.ver_tc_flow[] = 0;
    header.ver_tc_flow[0] = 0x60;
    storeBigEndian(cast(ushort*)header.payload_length.ptr, cast(ushort)message_length);
    header.next_header = IPProtocol.icmp6;
    header.hop_limit = 255;
    header.src_addr = source;
    header.dst_addr = destination;

    ubyte* message = buffer.ptr + IPv6Header.sizeof;
    message[0 .. message_length] = 0;
    message[0] = type;
    storeBigEndian(cast(uint*)(message + 4), flags);
    store_ipv6_address(message + 8, target);
    if (option != NDOption.none)
    {
        message[24] = option;
        message[25] = 1;
        message[26 .. 32] = link_address.b[];
    }

    ushort pseudo = pseudo_header_checksum_v6(header.src, header.dst, cast(uint)message_length, IPProtocol.icmp6);
    storeBigEndian(cast(ushort*)(message + 2), internet_checksum(message[0 .. message_length], pseudo));
    return message_length;
}

void send_neighbour_advert(ref IPStack stack, IPv6Addr target, IPv6Addr destination, EthernetStation iface, bool solicited, const(MACAddress)* direct)
{
    enum uint flag_router = 0x8000_0000;
    enum uint flag_solicited = 0x4000_0000;
    enum uint flag_override = 0x2000_0000;
    uint flags = flag_override | (solicited ? flag_solicited : 0);
    static if (has!"ip_forward")
        flags |= flag_router;

    align(size_t.sizeof) ubyte[IPv6Header.sizeof + 32] buffer = void;
    size_t message_length = build_ns_na(buffer[], Icmp6Type.neighbour_advert, flags, target, destination, target, iface.mac, NDOption.target_link_addr);

    version (DebugND)
        write_log(Severity.debug_, "nd", null, "advert ", target, " is-at ", iface.mac, " on ", iface.name);

    if (destination.is_multicast)
        iface.send(ipv6_multicast_mac(destination), buffer[0 .. IPv6Header.sizeof + message_length], EtherType.ip6);
    else if (direct)
        iface.send(*direct, buffer[0 .. IPv6Header.sizeof + message_length], EtherType.ip6);
    else if (auto entry = stack.neighbour_v6_cache.find(destination, iface))
    {
        if (entry.link_addr_len < MACAddress.sizeof)
            return;
        MACAddress mac;
        mac.b[] = entry.link_addr[0 .. MACAddress.sizeof];
        iface.send(mac, buffer[0 .. IPv6Header.sizeof + message_length], EtherType.ip6);
    }
}

bool valid_options(const(ubyte)[] options) pure
{
    while (options.length)
    {
        if (options.length < 8)
            return false;
        size_t length = options[1] * 8;
        if (length == 0 || length > options.length)
            return false;
        options = options[length .. $];
    }
    return true;
}

const(ubyte)[] find_option(const(ubyte)[] options, NDOption type) pure
{
    while (options.length >= 8)
    {
        size_t length = options[1] * 8;
        if (length == 0 || length > options.length)
            return null;
        if (options[0] == type)
            return options[2 .. length];
        options = options[length .. $];
    }
    return null;
}


unittest
{
    IPv6Addr address = IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0x1234, 0x5678);
    assert(solicited_node(address) == IPv6Addr(0xFF02, 0, 0, 0, 0, 1, 0xFF34, 0x5678));

    MACAddress mac = MACAddress(0x00, 0x11, 0x22, 0x33, 0x44, 0x55);
    assert(link_local_for(mac) == IPv6Addr(0xFE80, 0, 0, 0, 0x0211, 0x22FF, 0xFE33, 0x4455));

    ubyte[24] options;
    options[0] = 14;
    options[1] = 1;
    options[8] = NDOption.target_link_addr;
    options[9] = 1;
    options[10 .. 16] = mac.b[];
    options[16] = NDOption.source_link_addr;
    assert(!valid_options(options[]));
    assert(find_option(options[], NDOption.target_link_addr) == mac.b[]);
}

version (dns_client)
unittest
{
    static class Link : EthernetStation
    {
        enum type_name = "nd-test-link";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
            _status.link_status = LinkStatus.up;
        }
        override void medium_tx(Packet* packet) { packet_free(packet); }
        void plugged(bool up)
        {
            set_link(up);
            _status.link_status_change_time = SysTime();
        }
    }

    Link link = Collection!Link().create("nd-test");
    scope(exit) link.destroy();
    IPStack stack;
    IPv6Header ip;
    ip.src_addr = IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 1);
    ip.hop_limit = 255;
    ubyte[16 + 8 + 5 * 16] message = 0;
    message[16] = NDOption.rdnss;
    message[17] = 1 + 2 * 5;
    message[23] = 60;
    foreach (ubyte i; 0 .. 5)
    {
        message[24 + i * 16] = 0xfe;
        message[25 + i * 16] = 0x80;
        message[39 + i * 16] = i;
    }
    message[24] = 0x20;

    InetAddress[8] servers;
    on_router_advert(stack, ip, message[], link);
    on_router_advert(stack, ip, message[], link);
    size_t all = ra_dns_servers(servers[]);
    assert(all >= 1 && all <= _ra_dns.length);
    size_t at;
    while (servers[at]._a.ipv6.addr != load_ipv6_address(message.ptr + 24))
        ++at;
    assert(servers[at]._a.ipv6.port == 53 && servers[at]._a.ipv6.scope_id == 0);
    assert(at + 1 == all || servers[at + 1]._a.ipv6.scope_id == link.scope_id);

    size_t held()
    {
        size_t n;
        foreach (ref s; _ra_dns)
            n += s.iface.get is link && s.live(getTime());
        return n;
    }
    size_t kept = held();
    assert(kept);
    slaac_update(stack, getTime());
    slaac_iface_state(link).ra_seen = true;
    link.plugged(false);
    assert(ra_dns_servers(servers[]) == all - kept);
    on_router_advert(stack, ip, message[], link);
    assert(!held(), "one that arrives late, after the link went down, doesn't count");
    link.plugged(true);
    assert(!held(), "only a new advertisement brings them back");
    slaac_update(stack, getTime());
    assert(!slaac_iface_state(link).ra_seen, "so ask for one");

    message[20 .. 24] = 0xFF;
    on_router_advert(stack, ip, message[], link);
    foreach (ref s; _ra_dns)
        assert(s.iface.get !is link || s.expires == no_expiry);
    assert(held() == kept);
    message[20 .. 24] = 0;
    on_router_advert(stack, ip, message[], link);
    assert(!held());

    message[23] = 60;
    foreach (ubyte units; 1 .. 12)
    {
        ra_dns(link, message[16 .. 16 + units * 8], getTime());
        assert((held() != 0) == (units >= 3 && units % 2));
        drop_ra_dns(link);
    }
}
