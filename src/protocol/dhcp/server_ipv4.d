module protocol.dhcp.server_ipv4;

version (dhcp_server):

import urt.inet;
import urt.log;
import urt.mem.alloc;
import urt.mem.temp : tconcat;
import urt.string;
import urt.time;

import manager.base;
import manager.collection;

import protocol.dhcp.lease;
import protocol.dhcp.message;
import protocol.dhcp.option;
import protocol.dhcp.server;
import protocol.ip : IPv4Header, parse_udp4;
import protocol.ip.address;
import protocol.ip.pool;

import router.iface;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;

//version = DebugDHCP;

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

__gshared FrontEndType ipv4_front_end = FrontEndType(() => alloc!DHCPv4FrontEnd());


private:

final class DHCPv4FrontEnd : DHCPFrontEnd
{
nothrow @nogc:

    override bool start()
    {
        BaseInterface iface = server.iface;
        IPAddress server_addr = find_iface_address(iface);
        if (!server_addr)
        {
            if (!_waiting)
                server.log.warning("interface ", iface.name, " has no IP address; cannot serve");
            _waiting = true;
            return false;
        }
        _waiting = false;
        _network = server_addr.address;

        iface.subscribe(&incoming_packet, PacketFilter(ether_type: EtherType.ip4), null);

        size_t pools = config.pool.length;
        server.log.info("serving DHCP on ", iface.name, " as ", _network, pools ? tconcat(" from ", pools, pools == 1 ? " pool" : " pools") : " (static leases only)");
        return true;
    }

    override void stop()
    {
        server.iface.unsubscribe(&incoming_packet);
    }

    override bool on_network(ref const LeaseAddress address) const
        => address.kind is &ipv4_kind && _network.contains(to_ipv4(address));

    override const(char)[] pool_fault(const BaseObject pool) const
    {
        const IPPool p = dyn_cast!IPPool(pool);
        const BaseInterface iface = server.iface;
        if (!p || !iface)
            return null;
        IPAddress addr = find_iface_address(iface);
        if (addr && (!addr.address.contains(p.start) || !addr.address.contains(p.end)))
            return " lies outside the interface subnet";
        return null;
    }

    override void dispose()
    {
        free(this);
    }

private:
    IPNetworkAddress _network;
    bool _waiting;

    // TODO: remove this hack and promote the server's interface to EthernetStation...
    EthernetStation station()
        => dyn_cast!EthernetStation(server.iface);

    void incoming_packet(const(Packet)* pkt, BaseInterface, PacketDirection dir, void* user_data)
    {
        if (!server.running)
            return;
        if (pkt.type != PacketType.ethernet || pkt.eth.ether_type != EtherType.ip4)
            return;

        const(IPv4Header)* ip;
        ushort src_port, dst_port;
        const(ubyte)[] dgram;
        if (!parse_udp4(cast(const(ubyte)[])pkt.data, ip, src_port, dst_port, dgram, pkt.checksum_verified)
            || src_port != DhcpClientPort || dst_port != DhcpServerPort)
            return;
        if (dgram.length < DhcpHeader.sizeof)
            return;

        const dh = cast(const DhcpHeader*)dgram.ptr;
        if (dh.op != BootpRequest || dh.htype != HType_Ethernet || dh.hlen != 6)
            return;
        if (dh.magic[0] != 0x63 || dh.magic[1] != 0x82 || dh.magic[2] != 0x53 || dh.magic[3] != 0x63)
            return;

        DhcpParse p;
        p.options = dgram[DhcpHeader.sizeof .. $];

        DhcpMessageType msg_type;
        if (!p.message_type(msg_type))
            return;

        MACAddress client_mac;
        client_mac.b[] = dh.chaddr[0 .. 6];

        version (DebugDHCP)
            server.log.debug_("received ", msg_type, " from ", client_mac);

        switch (msg_type)
        {
            case DhcpMessageType.discover:
                handle_discover(*dh, client_mac, p);
                break;
            case DhcpMessageType.request:
                handle_request(*dh, client_mac, p, IPAddr(ip.dst) == _network.addr);
                break;
            case DhcpMessageType.decline:
                handle_decline(*dh, client_mac, p);
                break;
            case DhcpMessageType.release:
                handle_release(*dh, client_mac, p);
                break;
            case DhcpMessageType.inform:
                // TODO: respond with config-only ACK; needs ciaddr handling
                break;
            default:
                break;
        }
    }

    // ---- handlers ----

    void handle_discover(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p)
    {
        // an existing binding, static or dynamic, is offered again
        DHCPLease lease = server.find_lease(&ipv4_kind, client_mac.b[]);
        if (!lease)
        {
            if (config.pool.length == 0)
            {
                version (DebugDHCP)
                    server.log.debug_("no pool configured; ignoring discovery from ", client_mac);
                return;
            }
            if (server.over_client_limit(&ipv4_kind, client_mac.b[]))
            {
                server.log.info("refused ", client_mac, ": at mac-limit of ", config.mac_limit);
                return;
            }

            // a pool edited into a fault since startup must not issue; revalidation takes the server down
            if (server.pool_fault().length)
            {
                server.restart_deferred();
                return;
            }

            IPAddr requested;
            p.requested_address(requested);
            LeaseAddress offer = lease_address(requested);
            LeasePool from;
            if (!server.allocate(offer, from))
            {
                server.log.warning("pools exhausted; cannot offer lease to ", client_mac);
                return;
            }

            lease = server.create_lease(tconcat(to_ipv4(offer)), offer, client_mac.b[], from);
            if (!lease)
            {
                server.log.error("failed to create lease for ", client_mac);
                return;
            }
        }

        server.hold_offer(lease);

        const(char)[] hostname = p.hostname();
        if (hostname.length > 0)
            lease.hostname = hostname.make_string();

        send_reply(req, client_mac, lease.address, DhcpMessageType.offer);
    }

    // RFC 2131 4.3.2: SELECTING names a server, INIT-REBOOT names an address, RENEWING/REBINDING carry ciaddr;
    // a client we hold no lease for is refused only when it addressed us, a stranger's INIT-REBOOT or REBINDING gets silence
    void handle_request(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p, bool unicast)
    {
        IPAddr requested;
        p.requested_address(requested);
        IPAddr server_id;
        bool has_server_id = p.server_id(server_id);
        IPAddr ciaddr;
        ciaddr.b = req.ciaddr;

        if (has_server_id && server_id != _network.addr)
        {
            version (DebugDHCP)
                server.log.debug_(client_mac, " chose another DHCP server (", server_id, "); ignoring");
            return;
        }

        IPAddr target = has_server_id || ciaddr == IPAddr.any ? requested : ciaddr;
        DHCPLease lease = server.find_lease(&ipv4_kind, client_mac.b[]);
        if (target == IPAddr.any || !lease)
        {
            if (has_server_id || (unicast && ciaddr != IPAddr.any))
                send_nak(req, client_mac, "no lease for client");
            return;
        }
        if (lease.address != target)
        {
            send_nak(req, client_mac, "wrong address");
            return;
        }

        server.extend(lease);

        server.log.info("issued lease ", target, " to ", client_mac,
                 lease.hostname[].length ? tconcat(" (", lease.hostname[], ")") : "",
                 lease.is_static_lease() ? " (static)" : tconcat(" for ", config.lease_time.as!"seconds", "s"));

        send_reply(req, client_mac, target, DhcpMessageType.ack);
    }

    void handle_decline(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p)
    {
        IPAddr declined;
        if (!p.requested_address(declined))
            return;

        if (server.quarantine(lease_address(declined), client_mac.b[]))
            server.log.warning(client_mac, " declined ", declined, "; quarantined for ", DHCPServer.decline_quarantine.as!"seconds", "s");
    }

    void handle_release(ref const DhcpHeader req, MACAddress client_mac, ref DhcpParse p)
    {
        IPAddr ciaddr;
        ciaddr.b = req.ciaddr;
        if (ciaddr == IPAddr.any)
            return;

        if (server.release(lease_address(ciaddr), client_mac.b[]))
            server.log.info(client_mac, " released ", ciaddr);
    }

    bool user_option_set(DhcpOption code) const
    {
        foreach (ref opt_ref; config.options)
        {
            const DHCPOption opt = opt_ref.get();
            if (opt && opt.code == cast(ubyte)code)
                return true;
        }
        return false;
    }

    // ---- reply build ----

    void send_reply(ref const DhcpHeader req, MACAddress client_mac, IPAddr yiaddr, DhcpMessageType type)
    {
        DhcpBuild b;
        b.start_reply_from(req);
        b.set_yiaddr(yiaddr);
        b.set_siaddr(_network.addr);

        b.add_message_type(type);
        b.add_addr_option(DhcpOption.server_id, _network.addr);
        b.add_addr_option(DhcpOption.subnet_mask, _network.mask);
        if (type == DhcpMessageType.ack || type == DhcpMessageType.offer)
            b.add_uint_option(DhcpOption.lease_time, cast(uint)config.lease_time.as!"seconds");

        // Auto-advertise ourselves as the gateway unless the user supplied an explicit option 3.
        if (config.add_default_gateway && !user_option_set(DhcpOption.router))
            b.add_addr_option(DhcpOption.router, _network.addr);

        // User-configured options (router, dns, domain, vendor-specific, ...).
        foreach (ref opt_ref; config.options)
        {
            const DHCPOption opt = opt_ref.get();
            if (!opt)
                continue;
            if (!opt.to_wire(b))
                server.log.warning("option '", opt.name[], "' (code=", opt.code, ") failed to encode");
        }

        if (!b.finish())
        {
            server.log.error(type, " to ", client_mac, " does not fit the frame; dropped");
            return;
        }
        if (!send_to_client(b, req, client_mac, yiaddr))
            server.log.warning("failed to transmit ", type, " to ", client_mac);
    }

    void send_nak(ref const DhcpHeader req, MACAddress client_mac, const(char)[] reason)
    {
        server.log.info("NAK to ", client_mac, ": ", reason);

        DhcpBuild b;
        b.start_reply_from(req);
        b.add_message_type(DhcpMessageType.nak);
        b.add_addr_option(DhcpOption.server_id, _network.addr);
        if (reason.length > 0)
            b.add_string_option(DhcpOption.message, reason);
        b.finish();

        // NAK always broadcast (RFC 2131 4.3.2).
        if (!b.transmit(station, _network.addr, IPAddr.broadcast, MACAddress.broadcast, DhcpServerPort, DhcpClientPort))
            server.log.warning("failed to transmit NAK to ", client_mac);
    }

    bool send_to_client(ref DhcpBuild b, ref const DhcpHeader req, MACAddress client_mac, IPAddr yiaddr)
    {
        // Honour the BROADCAST flag; otherwise unicast to chaddr.
        bool broadcast = (req.flags[0] & 0x80) != 0;

        IPAddr ciaddr;
        ciaddr.b = req.ciaddr;
        if (!broadcast && ciaddr == IPAddr.any)
        {
            // No IP yet on the client; we can still ethernet-unicast to chaddr,
            // but the IP must be the offered yiaddr so the client receives it.
            broadcast = false;
        }

        if (broadcast)
            return b.transmit(station, _network.addr, IPAddr.broadcast, MACAddress.broadcast, DhcpServerPort, DhcpClientPort);
        IPAddr ip_dst = ciaddr != IPAddr.any ? ciaddr : yiaddr;
        return b.transmit(station, _network.addr, ip_dst, client_mac, DhcpServerPort, DhcpClientPort);
    }
}

IPAddress find_iface_address(const BaseInterface iface)
{
    foreach (a; Collection!IPAddress().values)
    {
        IPAddress addr = a;
        if (addr.iface is iface)
            return addr;
    }
    return null;
}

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
