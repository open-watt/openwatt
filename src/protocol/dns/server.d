module protocol.dns.server;

version (dns_server):

import urt.array;
import urt.inet;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.meta.enuminfo;
import urt.socket;
import urt.string;
import urt.string.format;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.features : has;
import manager.system;

import protocol.dns.message;
static if (has!"inet6")
    import protocol.ip : set_ipv6_only;
static if (has!"tcp")
{
    import protocol.ip : tcp_listen_family;
    import protocol.ip.tcp_stream;

    private enum tcp_available = tcp_listen_family != AddressFamily.unspecified;
}
else
    private enum tcp_available = false;

version (http_server)
{
    import protocol.http.message;
    import protocol.http.server;
}
version (tls)
    import protocol.tls;

import router.iface;

version = DebugDNSMessageFlow;

nothrow @nogc:


enum IPAddr LLMNRMulticastAddress = IPAddrLit!"224.0.0.252";
enum IPv6Addr LLMNRv6MulticastAddress = IPv6AddrLit!"ff02::1:3";

enum ushort DNSPort = 53;
enum ushort DoTPort = 853;
enum ushort LLMNRPort = 5355;
enum ushort NBNSPort = 137;

enum NSProtocol : ubyte
{
    dns,
    dot,
    doh,
    llmnr,
    nbns, // TODO: respond to old netbios requests?
    wins, //       ""
}

final class DNSServer : ActiveObject
{
    version (http_server)
        alias Properties = AliasSeq!(Prop!("interface", iface),
                                     Prop!("protocols", protocols),
                                     Prop!("doh-server", doh_server),
                                     Prop!("doh-uri", doh_uri));
    else
        alias Properties = AliasSeq!(Prop!("interface", iface),
                                     Prop!("protocols", protocols));
nothrow @nogc:

    ~this() {}

    enum type_name = "dns-server";
    enum path = "/protocol/dns/server";
    enum collection_id = CollectionType.dns_server;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DNSServer, id, flags);
    }

    final inout(BaseInterface) iface() inout pure
        => _interface;
    final const(char)[] iface(BaseInterface value)
    {
        if (!value)
            return "interface cannot be null";
        if (_interface is value)
            return null;
        if (_interface)
            _interface.unsubscribe(&incoming_packet);

        _interface = value;
        _interface.subscribe(&incoming_packet, PacketFilter(ether_type: EtherType.ip4, ether_type_2: EtherType.ip6), null);
        mark_set!(typeof(this), "interface")();

        restart();
        return null;
    }

    const(char)[][] protocols() const
    {
        import urt.mem.temp : talloc_array;

        auto buf = talloc_array!(const(char)[])(NSProtocol.max + 1);
        size_t n = 0;
        foreach (i; 0 .. NSProtocol.max + 1)
        {
            if (_protocols & (1 << i))
                buf[n++] = enum_key_by_decl_index!NSProtocol(i);
        }
        return buf[0 .. n];
    }
    void protocols(String[] value)
    {
        ubyte set = 0;
        foreach (ref v; value)
        {
            const NSProtocol* p = enum_from_key!NSProtocol(v[]);
            if (p)
                set |= 1 << *p;
        }
        _protocols = set & built_protocols;
        mark_set!(typeof(this), "protocols")();
    }
    void protocols(ref Array!String value)
        => protocols(value[]);

    version (http_server)
    {
        inout(HTTPServer) doh_server() inout pure
            => _doh_server;
        const(char)[] doh_server(HTTPServer value)
        {
            if (!value)
                return "doh_server cannot be null";
            if (_doh_server is value)
                return null;

            doh_subscribe(_doh_server, value);
            _doh_server = value;
            mark_set!(typeof(this), "doh-server")();

            return null;
        }

        const(char)[] doh_uri() const pure
            => _doh_uri[];
        const(char)[] doh_uri(const(char)[] value)
        {
            // TODO: property should just accept a String!
            _doh_uri = value.make_string();
            doh_subscribe(_doh_server, _doh_server);
            mark_set!(typeof(this), "doh-uri")();
            return null;
        }
    }

protected:

    override CompletionStatus startup()
    {
        static Socket create_listener(AddressFamily af, ushort port, IPAddr ipv4_group = IPAddr.any, IPv6Addr ipv6_group = IPv6Addr.any)
        {
            Socket socket;
            Result r = create_socket(af, SocketType.datagram, Protocol.udp, socket);
            if (!r)
                return Socket.invalid;

            static if (udp6)
            {
                if (af == AddressFamily.ipv6 && !set_ipv6_only(socket))
                {
                    socket.close();
                    return Socket.invalid;
                }
            }
            r = socket.set_socket_option(SocketOption.non_blocking, true);
            if (r)
                socket.set_socket_option(SocketOption.reuse_address, true);
            if (r && ipv4_group != IPAddr.any)
                r = socket.set_socket_option(SocketOption.multicast, MulticastGroup(ipv4_group, IPAddr.any));
            if (r && ipv6_group != IPv6Addr.any)
                r = socket.set_socket_option(SocketOption.multicast6, MulticastGroup6(ipv6_group, 0));
            if (r)
                r = socket.bind(af == AddressFamily.ipv6 ? InetAddress(IPv6Addr.any, port) : InetAddress(IPAddr.any, port));
            if (!r)
            {
                socket.close();
                return Socket.invalid;
            }
            return socket;
        }

        if (_protocols & (1 << NSProtocol.dns) && !((_active | _failed) & (1 << NSProtocol.dns)))
        {
            bool listening;
            static if (udp4)
            {
                _udp4_socket = create_listener(AddressFamily.ipv4, DNSPort);
                listening = cast(bool)_udp4_socket;
            }
            static if (udp6)
            {
                _udp6_socket = create_listener(AddressFamily.ipv6, DNSPort);
                listening = listening || _udp6_socket;
            }
            static if (tcp_available)
            {
                _tcp_server = open_server!TCPServer(DNSPort);
                listening = listening || _tcp_server !is null;
            }
            if (listening)
                _active |= 1 << NSProtocol.dns;
            else
                _failed |= 1 << NSProtocol.dns;
        }

        static if (tcp_available && has!"tls")
        {
            if (_protocols & (1 << NSProtocol.dot) && !((_active | _failed) & (1 << NSProtocol.dot)))
            {
                _dot_server = open_server!TLSServer(DoTPort);
                if (_dot_server)
                    _active |= 1 << NSProtocol.dot;
                else
                    _failed |= 1 << NSProtocol.dot;
            }
        }

        version (http_server)
        {
            if (_protocols & (1 << NSProtocol.doh) && !((_active | _failed) & (1 << NSProtocol.doh)))
            {
                if (_doh_server)
                {
                    _active |= 1 << NSProtocol.doh;
                    doh_subscribe(null, _doh_server);
                }
                else
                    _failed |= 1 << NSProtocol.doh;
            }
        }

        if (_protocols & (1 << NSProtocol.llmnr) && !((_active | _failed) & (1 << NSProtocol.llmnr)))
        {
            bool listening;
            static if (udp4)
            {
                _llmnr4_socket = create_listener(AddressFamily.ipv4, LLMNRPort, ipv4_group: LLMNRMulticastAddress);
                listening = cast(bool)_llmnr4_socket;
            }
            static if (udp6)
            {
                _llmnr6_socket = create_listener(AddressFamily.ipv6, LLMNRPort, ipv6_group: LLMNRv6MulticastAddress);
                listening = listening || _llmnr6_socket;
            }
            if (listening)
                _active |= 1 << NSProtocol.llmnr;
            else
                _failed |= 1 << NSProtocol.llmnr;
        }

        static if (udp4)
        {
            ubyte nbns_or_wins = _protocols & nbns_and_wins;
            if (nbns_or_wins && ((_active | _failed) & nbns_or_wins) != nbns_or_wins)
            {
                _nbns_socket = create_listener(AddressFamily.ipv4, NBNSPort);
                if (_nbns_socket)
                    _active |= nbns_or_wins;
                else
                    _failed |= nbns_or_wins;
            }
        }

        if (_failed == _protocols)
        {
            writeError("DNS server '", name, "' failed to start");
            return CompletionStatus.error;
        }
        return (_active | _failed) == _protocols ? CompletionStatus.complete : CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        version (http_server)
            if (_doh_server)
                doh_subscribe(_doh_server, null);

        static if (tcp_available)
        {
            if (_tcp_server)
            {
                _tcp_server.destroy();
                _tcp_server = null;
            }
            static if (has!"tls")
            {
                if (_dot_server)
                {
                    _dot_server.destroy();
                    _dot_server = null;
                }
            }

            foreach (ref c; _clients)
                if (c.stream)
                    c.stream.destroy();
            _clients.clear();
        }

        static void close_listener(ref Socket socket)
        {
            if (socket)
            {
                socket.close();
                socket = null;
            }
        }

        static if (udp4)
        {
            close_listener(_udp4_socket);
            close_listener(_llmnr4_socket);
            close_listener(_nbns_socket);
        }
        static if (udp6)
        {
            close_listener(_udp6_socket);
            close_listener(_llmnr6_socket);
        }

        _active = 0;
        _failed = 0;

        return CompletionStatus.complete;
    }

    override void update()
    {
        version (http_server)
        {
            if (_doh_server.detached)
            {
                if (HTTPServer srv = Collection!HTTPServer().get(_doh_server.name[]))
                {
                    _doh_server = srv;
                    doh_subscribe(null, _doh_server);
                }
            }
        }

        static if (udp4 || udp6)
        {
            ubyte[1500] buffer = void;
            void poll(Socket socket, NSProtocol protocol)
            {
                InetAddress sender;
                size_t bytes;
                if (socket && socket.recvfrom(buffer, MsgFlags.none, &sender, &bytes))
                    incoming_request(buffer[0 .. bytes], sender, protocol);
            }

            static if (udp4)
            {
                poll(_udp4_socket, NSProtocol.dns);
                poll(_llmnr4_socket, NSProtocol.llmnr);
                poll(_nbns_socket, NSProtocol.nbns);
            }
            static if (udp6)
            {
                poll(_udp6_socket, NSProtocol.dns);
                poll(_llmnr6_socket, NSProtocol.llmnr);
            }
        }

        static if (tcp_available)
        {
            MonoTime now = getTime();
            for (size_t i = 0; i < _clients.length; )
            {
                ref client = _clients[i];

                if (client.stream && now - client.last_activity >= 30.seconds)
                    client.stream.destroy();
                if (!client.stream)
                {
                    _clients.remove(i);
                    continue;
                }
                ++i;
            }
        }
    }

private:
    enum udp4 = has!"udp" && has!"inet";
    enum udp6 = has!"udp" && has!"inet6";
    enum nbns_and_wins = (1 << NSProtocol.nbns) | (1 << NSProtocol.wins);
    enum ubyte built_protocols = !(has!"inet" || has!"inet6") ? 0 :
          (has!"udp" || tcp_available ? 1 << NSProtocol.dns : 0)
        | (tcp_available && has!"tls" ? 1 << NSProtocol.dot : 0)
        | (tcp_available && has!"http_server" ? 1 << NSProtocol.doh : 0)
        | (has!"udp" ? 1 << NSProtocol.llmnr : 0)
        | (udp4 ? nbns_and_wins : 0);

    static if (tcp_available)
    {
        struct Client
        {
            Stream stream;
            Array!ubyte buffer;
            MonoTime last_activity;
        }
    }

    BaseInterface _interface;
    ubyte _protocols;
    ubyte _active;
    ubyte _failed;

    static if (udp4)
    {
        Socket _udp4_socket;
        Socket _llmnr4_socket;
        Socket _nbns_socket;
    }
    static if (udp6)
    {
        Socket _udp6_socket;
        Socket _llmnr6_socket;
    }

    static if (tcp_available)
    {
        TCPServer _tcp_server;
        static if (has!"tls")
            TCPServer _dot_server;
        Array!Client _clients;
    }

    version (http_server)
    {
        ObjectRef!HTTPServer _doh_server;
        String _doh_uri;
    }

    // TODO: host cache...

    ptrdiff_t incoming_request(const(void)[] msg, ref InetAddress sender, NSProtocol protocol)
    {
        DNSReader rd;
        if (!rd.open(cast(const(ubyte)[])msg))
            return -1;
        DNSReader check = rd;
        ptrdiff_t r = check.validate();
        if (r <= 0)
            return r;

        if (protocol == NSProtocol.nbns && (rd.flags & 0x10))
            protocol = NSProtocol.wins;

        // TODO: we got a normal message
        // handle requests, collect responses...
        version (DebugDNSMessageFlow)
        {
            writeDebug(protocol, ": received message from ", sender, ": ID=", rd.id);
            foreach (i; 0 .. rd.count[DNSSection.question])
            {
                DNSQuestion q;
                rd.question(q);
                writeDebugf("    question {0}, type={1,04x}, class={2,04x}", request_name(rd, q.name, protocol), q.type, q.class_);
            }
            while (rd.more())
            {
                DNSRecord a;
                rd.record(a);
                if (a.section != DNSSection.answer)
                    break;
                writeDebugf("    answer {0}, type={1,04x}, class={2,04x}, ttl={3} - {4}", request_name(rd, a.name, protocol), a.type, a.class_, a.ttl, cast(const(void)[])rd.message[a.data .. a.data + a.length]);
            }
        }

        return r;
    }

    static if (tcp_available)
    {
        TCPServer open_server(T)(ushort port)
        {
            auto servers = Collection!T();
            auto server = servers.create(servers.generate_name(name[]), ObjectFlags.dynamic, NamedArgument("port", port));
            if (!server)
                return null;
            if (!server.running)
            {
                server.destroy();
                return null;
            }
            server.set_connection_callback(&new_client, null);
            return server;
        }

        void new_client(Stream client, ref const InetAddress remote, void* user_data)
        {
            _clients ~= Client(client, last_activity: getTime());
            client.subscribe(&client_state);
            client.rx_handler(&client_rx);
        }

        void client_state(ActiveObject object, StateSignal signal)
        {
            if (signal != StateSignal.destroyed)
                return;
            foreach (ref client; _clients[])
            {
                if (client.stream is object)
                {
                    client.stream = null;
                    return;
                }
            }
        }

        void client_rx(Stream stream, const(void)[] data, MonoTime rx_time)
        {
            foreach (ref client; _clients[])
            {
                if (client.stream !is stream)
                    continue;
                client.buffer ~= cast(const(ubyte)[])data;
                client.last_activity = rx_time;

                ptrdiff_t taken = incoming_request(client.buffer[], InetAddress(/+ TODO: PASS THROUGH! +/), NSProtocol.dns);
                if (taken < 0)
                    client.buffer.clear();
                else if (taken > 0)
                    client.buffer.remove(0, taken);
                return;
            }
        }
    }

    version (http_server)
    {
        void doh_subscribe(HTTPServer unsub, HTTPServer sub)
        {
            if (!(_active & (1 << NSProtocol.doh)))
                return;

            if (unsub)
            {
                // TODO: unsubscribe from `unsub`
            }
            if (sub)
            {
                sub.add_uri_handler(HTTPMethodSet.GET | HTTPMethodSet.POST, _doh_uri[], &doh_request_handler);
            }
        }

        int doh_request_handler(ref const HTTPMessage, ref Stream stream, const(ubyte)[] leftover)
        {
            assert(false, "TODO: incoming DoH request...");
            // TODO: handle requests with `Content-Type: application/dns-message` as a DNS request...
        }
    }

    void incoming_packet(const(Packet)* p, BaseInterface iface, PacketDirection dir, void* user_data) nothrow @nogc
    {
        if (!running)
            return;

        struct UDPHeader
        {
            ushort src_port;
            ushort dst_port;
            ushort length;
            ushort checksum;
        }

        if (p.eth.ether_type == EtherType.ip4)
        {
            struct IPv4Header
            {
                ubyte version_ihl;
                ubyte dscp_ecn;
                ushort total_length;
                ushort identification;
                ushort flags_fragment_offset;
                ubyte ttl;
                ubyte protocol;
                ushort header_checksum;
                IPAddr src_addr;
                IPAddr dst_addr;
            }

            ref IPv4Header ip4 = *cast(IPv4Header*)p.data.ptr;
            if (ip4.protocol != Protocol.udp)
                return;
            ref UDPHeader udp = *cast(UDPHeader*)(p.data.ptr + (ip4.version_ihl & 0x0F) * 4);

            if (ip4.dst_addr != LLMNRMulticastAddress)
            {
                // incoming LLMNR request...
            }
        }
        else
        {
            struct IPv6Header
            {
                ubyte[4] version_tc_flowlabel;
                ushort payload_length;
                ubyte next_header;
                ubyte hop_limit;
                IPv6Addr src_addr;
                IPv6Addr dst_addr;
            }

            ref IPv6Header ip6 = *cast(IPv6Header*)p.data.ptr;
            if (ip6.next_header != Protocol.udp)
                return;
            ref UDPHeader udp = *cast(UDPHeader*)(p.data.ptr + IPv6Header.sizeof);

            if (ip6.dst_addr != LLMNRv6MulticastAddress)
            {
            }
        }

        // check things...
        // if it unicast? multicast? maybe llnms? nbns?
    }
}


String request_name(ref const DNSReader rd, uint at, NSProtocol protocol)
{
    ubyte[max_name] wire = void;
    MutableString!0 text;
    name_text(wire[0 .. name_at(rd.message, at, wire[])], text);
    NBNSType type;
    return protocol == NSProtocol.nbns || protocol == NSProtocol.wins ? decode_nbns_name(text[], type) : text[].make_string();
}

String decode_nbns_name(const(char)[] name, out NBNSType type)
{
    char[16] tmp;
    if (name.length != 32)
        return String();
    for (size_t i = 0; i < 16; ++i)
        tmp[i] = cast(char)((name[i*2] - 'A') << 4 | (name[i*2 + 1] - 'A'));
    type = cast(NBNSType)tmp[15];
    size_t len = 15;
    while (len > 0 && tmp[len - 1] == ' ')
        --len;
    return tmp[0 .. len].make_string();
}
