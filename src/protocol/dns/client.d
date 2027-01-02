module protocol.dns.client;

version (dns_client):

import urt.crypto.random : crypto_random_bytes;
import urt.inet;
import urt.mem;
import urt.rand : rand;
import urt.result;
import urt.time;

import manager;
import manager.collection;
import manager.features : has;

import protocol.dns.message;

import router.iface.endpoint;

nothrow @nogc:


enum size_t max_dns_servers = 4;

alias DNSHandler = void delegate(const(InetAddress)[] addresses) nothrow @nogc;

// `handler` never runs inside this call, and the request is already freed when it does.
DNSRequest* dns_resolve(const(char)[] name, AddressFamily family, DNSHandler handler)
{
    InetAddress[max_dns_servers] servers = void;
    if (!name.length || !dns_servers(servers))
        return null;
    if (name[$ - 1] == '.')
        name = name[0 .. $ - 1];

    DNSRequest* request = alloc!DNSRequest();
    ByteWriter w = ByteWriter(request._name[]);
    if (!put_labels(w, name) || w.length == max_name)
    {
        free(request);
        return null;
    }
    w.put(0);
    request._length = cast(ubyte)w.length;
    request._type = family == AddressFamily.ipv6 ? DNSType.AAAA : DNSType.A;
    request._handler = handler;
    g_app.schedule(getTime(), &request.next_attempt); // a server on this device replies from inside send
    return request;
}

void dns_cancel(DNSRequest* request)
{
    g_app.cancel(&request.next_attempt);
    request.release();
}

bool set_dns_servers(const(InetAddress)[] servers)
{
    if (servers.length > max_dns_servers)
        return false;
    _servers[0 .. servers.length] = servers[];
    _num_servers = cast(ubyte)servers.length;
    foreach (ref s; _servers[0 .. _num_servers])
        if (s.port == 0)
            s.port = dns_port;
    return true;
}

struct DNSRequest
{
nothrow @nogc:
private:

    DNSHandler _handler;
    UDPEndpoint* _endpoint;
    DNSType _type;
    ushort _id;
    ubyte _attempt;
    ubyte _length;
    ubyte[max_name] _name;

    void next_attempt(MonoTime)
    {
        close();

        InetAddress[max_dns_servers] servers = void;
        size_t count = dns_servers(servers);
        if (_attempt >= count * max_rounds)
            return finish(null);
        InetAddress server = servers[_attempt % count];
        g_app.schedule(getTime() + (first_timeout << (_attempt / count)).seconds, &next_attempt);
        ++_attempt;

        uint random;
        Result entropy = crypto_random_bytes((cast(ubyte*)&random)[0 .. 4]);
        if (entropy == InternalResult.unsupported)
            random = rand(); // TODO: skip the attempt here too once every target has a secure source
        else if (entropy.failed)
            return;
        _id = cast(ushort)random;
        ushort port = cast(ushort)(0xC000 | (random >> 16));
        InetAddress local = server.family == AddressFamily.ipv6 ? InetAddress(IPv6Addr.any, port) : InetAddress(IPAddr.any, port);
        _endpoint = udp_open(&local, &server, &receive);
        if (!_endpoint)
            return;

        ubyte[12 + max_name + 4] buffer = void;
        DNSWriter w = DNSWriter(buffer[], _id, DNSFlags.RD);
        w.question(_name[0 .. _length], _type, DNSClass.IN);
        _endpoint.send(w.message());
    }

    void receive(UDPEndpoint*, const(void)[] data, ref UDPReceiveInfo)
    {
        InetAddress[max_addresses] addresses = void;
        ptrdiff_t n = read_reply(cast(const(ubyte)[])data, addresses);
        if (n == unrelated)
            return;
        g_app.cancel(&next_attempt);
        if (n == server_failed)
            next_attempt(getTime());
        else
            finish(addresses[0 .. n]);
    }

    ptrdiff_t read_reply(const(ubyte)[] message, ref InetAddress[max_addresses] addresses) const
    {
        DNSReader rd;
        DNSQuestion q;
        if (!rd.open(message) || rd.id != _id || (rd.flags & (DNSFlags.QR | DNSFlags.OPCODE)) != DNSFlags.QR || rd.count[DNSSection.question] != 1)
            return unrelated;
        if (!rd.question(q) || q.type != _type || q.class_ != DNSClass.IN || !name_equal(message, q.name, _name[0 .. _length]))
            return unrelated;

        rd.open(message);
        if (rd.validate() != message.length || (rd.flags & DNSFlags.TC))
            return server_failed;
        ushort rcode = rd.flags & DNSFlags.RCODE;
        if (rcode)
            return rcode == name_error ? 0 : server_failed;

        ubyte[max_name] owner = _name;
        size_t length = _length;
        foreach (_; 0 .. max_aliases + 1)
        {
            size_t n;
            uint canonical;
            bool address;
            rd.open(message);
            rd.skip_questions();
            foreach (i; 0 .. rd.count[DNSSection.answer])
            {
                DNSRecord rec;
                rd.record(rec);
                if (rec.class_ != DNSClass.IN || !name_equal(message, rec.name, owner[0 .. length]))
                    continue;
                if (rec.type == DNSType.CNAME)
                {
                    if (canonical)
                        return server_failed;
                    canonical = rec.data;
                }
                address |= rec.type == DNSType.A || rec.type == DNSType.AAAA;
                if (rec.type != _type || n == max_addresses)
                    continue;
                if (_type == DNSType.AAAA)
                    addresses[n++] = InetAddress(read_aaaa(message[rec.data .. $]), 0);
                else if (rec.length == 4)
                    addresses[n++] = InetAddress(IPAddr(message[rec.data .. rec.data + 4][0 .. 4]), 0);
            }
            if (!canonical)
                return n;
            if (address)
                return server_failed;
            length = name_at(message, canonical, owner[]);
        }
        return server_failed;
    }

    void finish(const(InetAddress)[] addresses)
    {
        DNSHandler handler = _handler;
        release();
        handler(addresses);
    }

    void release()
    {
        close();
        free(&this);
    }

    void close()
    {
        if (_endpoint)
            _endpoint.close();
        _endpoint = null;
    }
}


private:

enum ushort dns_port = 53;
enum ushort name_error = 3;
enum uint max_rounds = 2;
enum uint first_timeout = 2; // seconds; doubles each time round the servers
enum size_t max_addresses = 4;
enum size_t max_aliases = 8;
enum ptrdiff_t server_failed = -1;
enum ptrdiff_t unrelated = -2;

__gshared InetAddress[max_dns_servers] _servers;
__gshared ubyte _num_servers;

size_t dns_servers(ref InetAddress[max_dns_servers] servers)
{
    if (_num_servers)
    {
        servers = _servers;
        return _num_servers;
    }
    size_t n;
    static if (has!"dhcp_client")
    {
        import protocol.dhcp.client : DHCPClient;

        foreach (client; Collection!DHCPClient().values)
            foreach (address; client.dns_servers)
                if (n < max_dns_servers)
                    servers[n++] = InetAddress(address, dns_port);
    }
    return n;
}

unittest
{
    static immutable ubyte[] host = cast(immutable(ubyte)[])"\x04host\x04test\x00";
    static immutable ubyte[] question = cast(immutable(ubyte)[])"\x04HOST\x04test\x00\x00\x01\x00\x01";
    static immutable ubyte[] cname = cast(immutable(ubyte)[])"\xC0\x0C\x00\x05\x00\x01\x00\x00\x00\x3C\x00\x08\x05alias\xC0\x11";
    static immutable ubyte[] a = cast(immutable(ubyte)[])"\xC0\x27\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x01";
    static immutable ubyte[] own = cast(immutable(ubyte)[])"\xC0\x0C\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x01";

    DNSRequest r;
    r._id = 0x1234;
    r._type = DNSType.A;
    r._length = cast(ubyte)host.length;
    r._name[0 .. host.length] = host[];
    InetAddress[max_addresses] found;
    ubyte[256] buffer;

    const(ubyte)[] reply(ubyte flags, ubyte rcode, ubyte answers, scope const(ubyte)[][] parts...) nothrow @nogc
    {
        ubyte[12] header = [ 0x12, 0x34, flags, rcode, 0, 1, 0, answers, 0, 0, 0, 0 ];
        buffer[0 .. 12] = header[];
        size_t n = 12;
        foreach (p; parts)
        {
            buffer[n .. n + p.length] = p[];
            n += p.length;
        }
        return buffer[0 .. n];
    }

    const(ubyte)[] good = reply(0x81, 0x80, 2, question, cname, a);
    assert(r.read_reply(good, found) == 1 && found[0] == InetAddress(IPAddr(192, 0, 2, 1), 0));
    foreach (end; 0 .. good.length)
        assert(r.read_reply(good[0 .. end], found) == (end < 12 + question.length ? unrelated : server_failed));

    assert(r.read_reply(reply(0x81, 0x80, 5, question, own, own, own, own, own), found) == max_addresses);
    assert(r.read_reply(reply(0x81, 0x80, 1, question, cname), found) == 0);
    assert(r.read_reply(reply(0x81, 0x83, 0, question), found) == 0);
    assert(r.read_reply(reply(0x81, 0x82, 0, question), found) == server_failed);
    assert(r.read_reply(reply(0x83, 0x80, 1, question, own), found) == server_failed, "the server marked it truncated");
    assert(r.read_reply(reply(0x81, 0x80, 2, question, own, cast(const(ubyte)[])"\xC0\x0C\x00"), found) == server_failed);
    assert(r.read_reply(reply(0x81, 0x80, 1, question, own, own), found) == server_failed);

    static immutable ubyte[] other = cast(immutable(ubyte)[])"\x05other\x00\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x63";
    static immutable ubyte[] target = cast(immutable(ubyte)[])"\x05alias\xC0\x11\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x07";
    static immutable ubyte[] self = cast(immutable(ubyte)[])"\xC0\x0C\x00\x05\x00\x01\x00\x00\x00\x3C\x00\x02\xC0\x0C";
    assert(r.read_reply(reply(0x81, 0x80, 1, question, other), found) == 0);
    assert(r.read_reply(reply(0x81, 0x80, 3, question, cname, other, a), found) == 1 && found[0] == InetAddress(IPAddr(192, 0, 2, 1), 0));
    assert(r.read_reply(reply(0x81, 0x80, 2, question, target, cname), found) == 1 && found[0] == InetAddress(IPAddr(192, 0, 2, 7), 0));
    assert(r.read_reply(reply(0x81, 0x80, 1, question, self), found) == server_failed);
    assert(r.read_reply(reply(0x81, 0x80, 3, question, cname, a, self), found) == server_failed, "two aliases");
    assert(r.read_reply(reply(0x81, 0x80, 3, question, cname, a, own), found) == server_failed, "an alias with its own address");
    assert(r.read_reply(reply(0x81, 0x80, 3, question, own, target, cname), found) == server_failed);
    static immutable ubyte[] own6 = cast(immutable(ubyte)[])"\xC0\x0C\x00\x1C\x00\x01\x00\x00\x00\x3C\x00\x10\x20\x01\x0D\xB8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01";
    assert(r.read_reply(reply(0x81, 0x80, 2, question, own, own6), found) == 1);
    assert(r.read_reply(reply(0x81, 0x80, 3, question, cname, a, own6), found) == server_failed);
    static immutable ubyte[] question6 = cast(immutable(ubyte)[])"\x04host\x04test\x00\x00\x1C\x00\x01";
    r._type = DNSType.AAAA;
    assert(r.read_reply(reply(0x81, 0x80, 2, question6, cname, own), found) == server_failed);
    static immutable ubyte[] alias6 = cast(immutable(ubyte)[])"\xC0\x0C\x00\x05\x00\x01\x00\x00\x00\x3C\x00\x09\x06alias6\xC0\x11";
    static immutable ubyte[] target6 = cast(immutable(ubyte)[])"\xC0\x27\x00\x1C\x00\x01\x00\x00\x00\x3C\x00\x10\x20\x01\x0D\xB8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01";
    foreach (parts; 0 .. 2)
    {
        const(ubyte)[] m = parts ? reply(0x81, 0x80, 2, question6, alias6, target6) : reply(0x81, 0x80, 1, question6, own6);
        assert(r.read_reply(m, found) == 1 && found[0] == InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 0), "at an odd offset and an even one");
    }
    r._type = DNSType.A;
    assert(r.read_reply(reply(0x89, 0x80, 1, question, own), found) == unrelated, "not a standard query");

    assert(r.read_reply(reply(0x01, 0x00, 0, question), found) == unrelated, "a query is not a reply");
    assert(r.read_reply(reply(0x81, 0x80, 1, host, cast(const(ubyte)[])"\x00\x1C\x00\x01", own), found) == unrelated);
    assert(r.read_reply(reply(0x81, 0x80, 1, cast(const(ubyte)[])"\x05other\xC0\x0C\x00\x01\x00\x01", own), found) == unrelated);
    r._id = 0x1235;
    assert(r.read_reply(reply(0x81, 0x80, 1, question, own), found) == unrelated);
}

version (unittest) version (UseInternalIPStack)
public void test_dns_client()
{
    import urt.array : Array;
    import urt.endian : bigEndianToNative, nativeToBigEndian;
    import urt.hash : internet_checksum;
    import urt.string : contains;
    import urt.system : sleep;
    import urt.variant : Variant;
    import manager.base : CID, ObjectFlags;
    import manager.collection : collection_type_info;
    import manager.console.command : CommandCompletionState, CommandState;
    import manager.console.session : Session, StringSession;
    import manager.expression : NamedArgument;
    import protocol.ip : IPProtocol;
    import protocol.ip.address : IPAddress;
    import protocol.ip.tcp_stream : TCPStream;
    import router.iface : BaseInterface, LinkStatus;
    import router.iface.ethernet : EthernetStation;
    import router.iface.mac : MACAddress;
    import router.iface.packet;

    static class Link : EthernetStation
    {
        enum type_name = "dns-client-test-link";
        enum MACAddress peer = MACAddress(2, 0, 0, 0, 0, 0x53);
    nothrow @nogc:

        Array!ubyte arp_request;
        Array!ubyte frame;

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
            _status.link_status = LinkStatus.up;
        }
        override void medium_tx(Packet* packet)
        {
            const(ubyte)[] data = cast(const(ubyte)[])packet.data;
            if (packet.eth.ether_type == EtherType.arp)
                arp_request = data;
            else if (packet.eth.ether_type == EtherType.ip4 && data[9] != IPProtocol.icmp)
                frame = data;
            packet_free(packet);
        }

        void receive(ubyte[] data, EtherType type)
        {
            StackPacket packet;
            ref eth = packet.init!Ethernet(data);
            eth.dst = mac;
            eth.src = peer;
            eth.ether_type = type;
            incoming_packet(&packet.packet);
        }

        // Answers whatever address resolution stands between the stack and its next IP datagram.
        const(ubyte)[] datagram()
        {
            if (arp_request.length)
            {
                ubyte[28] arp = arp_request[0 .. 28];
                arp[7] = 2;
                arp[18 .. 28] = arp_request[8 .. 18];
                arp[8 .. 14] = peer.b[];
                arp[14 .. 18] = arp_request[24 .. 28];
                arp_request.clear();
                receive(arp[], EtherType.arp);
            }
            return frame[];
        }

        IPAddr server()
            => IPAddr(datagram()[16 .. 20][0 .. 4]);

        void reply(ubyte rcode, scope const(ubyte)[] answer, IPAddr from)
        {
            const(ubyte)[] query = datagram();
            ubyte[256] b = 0;
            size_t n = query.length;
            b[0 .. n] = query[];
            b[n .. n + answer.length] = answer[];
            n += answer.length;
            b[2 .. 4] = nativeToBigEndian(cast(ushort)n);
            b[10 .. 12] = 0;
            b[12 .. 16] = from.b[];
            b[16 .. 20] = query[12 .. 16];
            b[10 .. 12] = nativeToBigEndian(internet_checksum(b[0 .. 20]));
            b[20 .. 22] = query[22 .. 24];
            b[22 .. 24] = query[20 .. 22];
            b[24 .. 26] = nativeToBigEndian(cast(ushort)(n - 20));
            b[26 .. 28] = 0;
            b[30] = 0x81;
            b[31] = 0x80 | rcode;
            b[35] = answer.length != 0;
            receive(b[0 .. n], EtherType.ip4);
        }
    }

    static struct Sink
    {
    nothrow @nogc:
        uint calls;
        size_t found;
        DNSRequest* next;
        bool again;

        void receive(UDPEndpoint*, const(void)[], ref UDPReceiveInfo) {}

        void resolved(const(InetAddress)[] addresses)
        {
            ++calls;
            found = addresses.length;
            if (again)
                next = dns_resolve("next.test", AddressFamily.ipv4, &resolved);
            again = false;
        }
    }

    static struct OwnServer
    {
    nothrow @nogc:
        void receive(UDPEndpoint* endpoint, const(void)[] data, ref UDPReceiveInfo info)
        {
            ubyte[64] reply = void;
            reply[0 .. data.length] = cast(const(ubyte)[])data;
            reply[2] |= 0x80;
            reply[3] = name_error;
            endpoint.sendto(reply[0 .. data.length], info.source);
        }
    }

    // the port of the last query can only be bound again once its request is closed
    static bool closed(Link link, ref Sink sink)
    {
        InetAddress local = InetAddress(IPAddr.any, link.datagram()[20 .. 22][0 .. 2].bigEndianToNative!ushort);
        foreach (_; 0 .. 20)
        {
            if (UDPEndpoint* probe = udp_open(&local, null, &sink.receive))
            {
                probe.close();
                return true;
            }
            sleep(10.msecs);
            g_app.process_due();
        }
        return false;
    }

    static void expire(DNSRequest* request)
    {
        assert(g_app.cancel(&request.next_attempt) == 1);
        request.next_attempt(MonoTime());
        g_app.process_due(); // a late wake must still leave time for a reply
    }

    static immutable ubyte[] answer = cast(immutable(ubyte)[])"\xC0\x0C\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x50";
    enum IPAddr first = IPAddrLit!"192.0.2.53";
    enum IPAddr second = IPAddrLit!"192.0.2.54";
    Sink sink;

    assert(!dns_resolve("host.test", AddressFamily.ipv4, &sink.resolved), "no server is known");
    auto session = g_app.console.createSession!StringSession();
    Variant result;
    g_app.console.execute(session, "/protocol/dns/lookup host.test", result);
    assert(session.takeOutput()[].contains("no DNS server is known"));
    g_app.console.execute(session, "/protocol/dns/set servers=192.0.2.1,192.0.2.2,192.0.2.3,192.0.2.4,192.0.2.5", result);
    assert(session.takeOutput()[].contains("At most 4"));
    g_app.console.execute(session, "/protocol/dns/set servers=192.0.2.53,192.0.2.54", result);
    assert(!dns_resolve("", AddressFamily.ipv4, &sink.resolved) && !dns_resolve("a..b", AddressFamily.ipv4, &sink.resolved));

    Link link = Collection!Link().create("dns-client-test");
    IPAddress address = Collection!IPAddress().create("dns-client-test", ObjectFlags.none, NamedArgument("address", IPNetworkAddress(IPAddrLit!"192.0.2.2", 24)), NamedArgument("interface", cast(BaseInterface)link));
    assert(link && address);

    // a forged source and a failing server both lead on to a good answer
    DNSRequest* request = dns_resolve("host.test", AddressFamily.ipv4, &sink.resolved);
    assert(request);
    expire(request);
    assert(link.server == first);
    link.reply(0, answer, second);
    assert(sink.calls == 0);
    link.reply(2, null, first);
    assert(sink.calls == 0 && link.server == second);
    sink.again = true;
    link.reply(0, answer, second);
    assert(sink.calls == 1 && sink.found == 1);

    // the handler started another; silence moves it round the servers until it fails
    request = sink.next;
    assert(request);
    foreach (server; [ first, second, first, second ])
    {
        expire(request);
        assert(link.server == server && sink.calls == 1);
    }
    expire(request);
    assert(sink.calls == 2 && sink.found == 0);

    request = dns_resolve("host.test", AddressFamily.ipv4, &sink.resolved);
    expire(request);
    assert(!closed(link, sink));
    dns_cancel(request);
    assert(closed(link, sink));
    link.reply(0, answer, first);
    assert(sink.calls == 2);

    CommandState lookup()
    {
        CommandState state = g_app.console.execute(session, "/protocol/dns/lookup host.test", result);
        assert(state && state.update() == CommandCompletionState.in_progress);
        g_app.process_due();
        assert(link.server == first);
        return state;
    }
    CommandState state = lookup();
    link.reply(0, answer, first);
    assert(state.update() == CommandCompletionState.finished && session.takeOutput()[] == "192.0.2.80\n");
    free(state);
    state = lookup();
    link.reply(3, null, first);
    assert(state.update() == CommandCompletionState.finished && session.takeOutput()[].contains("No address"));
    free(state);
    state = lookup();
    state.request_cancel();
    link.reply(0, answer, first);
    assert(state.update() == CommandCompletionState.finished && !session.takeOutput().length);
    free(state);

    session.feed_input("/protocol/dns/lookup host.test\n");
    g_app.process_due();
    assert(link.server == first);
    g_app.console.destroy_session(session);
    Collection!Session().update_all();
    assert(closed(link, sink));

    TCPStream abandoned = Collection!TCPStream().create("dns-client-test-2", ObjectFlags.none, NamedArgument("remote", "host.test"), NamedArgument("port", ushort(80)));
    g_app.process_due();
    assert(abandoned && link.server == first);
    abandoned.destroy();
    assert(closed(link, sink));

    TCPStream stream = Collection!TCPStream().create("dns-client-test", ObjectFlags.none, NamedArgument("remote", "host.test"), NamedArgument("port", ushort(80)));
    assert(stream);
    g_app.process_due();
    assert(link.server == first);
    link.reply(0, answer, first);
    assert(stream.remote_address == InetAddress(IPAddr(192, 0, 2, 80), 80));
    foreach (_; 0 .. 100)
    {
        if (link.datagram()[9] == IPProtocol.tcp)
            break;
        sleep(10.msecs);
        g_app.process_due();
    }
    const(ubyte)[] syn = link.datagram();
    assert(syn[9] == IPProtocol.tcp && syn[16 .. 20] == [ 192, 0, 2, 80 ] && syn[22 .. 24] == [ 0, 80 ]);

    OwnServer own;
    InetAddress[1] here = [ InetAddress(IPAddrLit!"192.0.2.2", dns_port) ];
    UDPEndpoint* listener = udp_open(&here[0], null, &own.receive);
    assert(listener && set_dns_servers(here[]));
    request = dns_resolve("host.test", AddressFamily.ipv4, &sink.resolved);
    assert(request && sink.calls == 2);
    expire(request);
    assert(sink.calls == 3 && sink.found == 0);

    listener.close();
    stream.destroy();
    address.destroy();
    link.destroy();
    set_dns_servers(null);
}
