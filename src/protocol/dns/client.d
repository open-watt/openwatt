module protocol.dns.client;

version (dns_client):

import urt.array;
import urt.crypto.random : crypto_random_bytes;
import urt.endian : bigEndianToNative, nativeToBigEndian;
import urt.inet;
import urt.lifetime : move;
import urt.mem;
import urt.rand : rand;
import urt.result;
import urt.time;

import manager;
import manager.collection;
import manager.features : has;

import protocol.dns.message;
version (mdns)
{
    import protocol.dns.mdns;
    import router.iface.ethernet : EthernetStation;
}
version (tcp)
{
    import urt.mem.pagepool : Page, page_alloc;
    import protocol.ip : IPEvent, tcp_connect, TCPConnection;
}

import router.iface : BaseInterface;
import router.iface.endpoint;

version (dns_server)
{
    import protocol.dns.server : local_domain;
    import protocol.dns.server_names;
}

version (mdns) version = LocalNames;
version (dns_server) version = LocalNames;

nothrow @nogc:


enum ushort dns_port = 53;
enum size_t max_dns_servers = 4;
enum size_t max_aliases = 8;
enum size_t max_query = 12 + max_name + 4 + 11; // one question and an OPT record

alias DNSHandler = void delegate(const(InetAddress)[] addresses) nothrow @nogc;
alias DNSReplyHandler = void delegate(const(ubyte)[] reply) nothrow @nogc;

// `handler` never runs inside this call, and the request is already freed when it does.
DNSRequest* dns_resolve(const(char)[] name, AddressFamily family, DNSHandler handler)
{
    if (!name.length)
        return null;
    if (name[$ - 1] == '.')
        name = name[0 .. $ - 1];

    ubyte[max_name] wire = void;
    ByteWriter w = ByteWriter(wire[]);
    if (!put_labels(w, name) || w.length == max_name)
        return null;
    w.put(0);
    const(ubyte)[] owner = w.data;
    DNSType type = family == AddressFamily.ipv6 ? DNSType.AAAA : DNSType.A;
    version (dns_server)
    {
        LocalAnswer local;
        for (uint aliases; ; ++aliases)
        {
            ubyte[max_local_reply] room = void;
            DNSWriter answer = DNSWriter(room[], 0, DNSFlags.QR);
            answer.question(owner, type, DNSClass.IN);
            if (!answer_locally(owner, type, local_domain(), null, answer, local))
                break;
            if (!local.target || aliases == max_aliases)
            {
                DNSRequest* done = alloc!DNSRequest();
                done._on_addresses = handler;
                if (!local.target)
                    done._num_found = cast(ubyte)done.read_addresses(answer.message(), done._found);
                g_app.schedule(getTime(), &done.found);
                return done;
            }
            owner = wire[0 .. name_at(answer.data, local.target, wire[])];
        }
    }

    ubyte[max_query] buffer = void;
    DNSWriter query = DNSWriter(buffer[], 0, DNSFlags.RD);
    query.question(owner, type, DNSClass.IN);
    const(InetAddress)[] chosen;
    version (dns_server)
        chosen = local.servers[];
    version (mdns)
    {
        if (!chosen.length && is_dot_local(owner))
            return dns_ask_links(query.message(), null, false, handler);
    }
    InetAddress[max_dns_servers] servers = void;
    if (!chosen.length && !dns_servers(servers))
        return null;
    DNSRequest* request = start(query.message(), chosen);
    request._on_addresses = handler;
    return request;
}

// Sends a message of one uncompressed question. The rules for `handler` are those of dns_resolve; its reply is well
// formed and repeats the question, or is a server failure when no server answered. It asks `servers` if there are any.
DNSRequest* dns_forward(const(ubyte)[] query, const(InetAddress)[] servers, DNSReplyHandler handler)
{
    DNSRequest* request = start(query, servers);
    request._on_reply = handler;
    return request;
}

// Looks one question's name up over mDNS, on `link` or on every link. Null when there is nowhere to ask.
// With `routable`, link-local IPv6 addresses don't count as an answer.
version (mdns)
DNSRequest* dns_ask_links(const(ubyte)[] query, BaseInterface link, bool routable, DNSHandler handler)
{
    DNSRequest* request = alloc!DNSRequest();
    request._query[0 .. query.length] = query[];
    request._length = cast(ushort)query.length;
    request._on_addresses = handler;
    request._routable = routable;
    foreach_ether_station((EthernetStation station)
    {
        if (!station.running || (link && station !is link))
            return;
        LinkLookup* l = alloc!LinkLookup();
        l.owner = request;
        l.request = mdns.request(query[12 .. $ - 4], cast(DNSType)query[$ - 3], station, local_timeout, &l.result);
        l.next = request._lookups;
        request._lookups = l;
    });
    if (request._lookups)
        return request;
    free(request);
    return null;
}

void dns_cancel(DNSRequest* request)
{
    g_app.cancel(&request.next_attempt);
    version (LocalNames)
        g_app.cancel(&request.found);
    request.release();
}

bool set_dns_servers(const(InetAddress)[] servers)
{
    if (servers.length > max_dns_servers)
        return false;
    _servers[0 .. servers.length] = servers[];
    _num_servers = cast(ubyte)servers.length;
    _silence[] = Silence();
    foreach (ref s; _servers[0 .. _num_servers])
        if (s.port == 0)
            s.port = dns_port;
    return true;
}

struct DNSRequest
{
nothrow @nogc:
private:

    DNSHandler _on_addresses;
    DNSReplyHandler _on_reply;
    UDPEndpoint* _endpoint;
    ushort _length;
    ubyte _round;
    ubyte _asked; // a bit for each server asked this round
    ubyte[max_query] _query;
    version (tcp)
    {
        TCPConnection* _connection;
        Array!ubyte _received;
    }
    version (dns_server)
        Array!InetAddress _servers;
    version (LocalNames)
    {
        InetAddress[max_addresses] _found;
        ubyte _num_found;
        bool _routable;
    }
    version (mdns)
        LinkLookup* _lookups;

    void next_attempt(MonoTime now)
    {
        if (_endpoint)
            if (MonoTime* until = silence(_endpoint.remote, true))
                *until = now + silent_time;
        try_next(now);
    }

    void try_next(MonoTime now)
    {
        close();

        InetAddress[max_dns_servers] known = void;
        const(InetAddress)[] servers;
        version (dns_server)
            servers = _servers[];
        if (!servers.length)
            servers = known[0 .. dns_servers(known)];
        size_t count = servers.length;
        if (_asked >= (1 << count) - 1)
        {
            _asked = 0;
            ++_round;
        }
        if (_round == max_rounds || !count)
            return fail();
        size_t chosen = count;
        foreach (i, ref s; servers)
        {
            if (_asked & (1 << i))
                continue;
            MonoTime* until = silence(s, false);
            bool silent = until && now < *until;
            if (!silent || chosen == count)
                chosen = i;
            if (!silent)
                break;
        }
        InetAddress server = servers[chosen];
        g_app.schedule(getTime() + (first_timeout << _round).seconds, &next_attempt);
        _asked |= 1 << chosen;

        foreach (_; 0 .. max_port_draws)
        {
            uint random;
            Result entropy = crypto_random_bytes((cast(ubyte*)&random)[0 .. 4]);
            if (entropy == InternalResult.unsupported)
                random = rand(); // TODO: skip the attempt here too once every target has a secure source
            else if (entropy.failed)
                return;
            _query[0 .. 2] = nativeToBigEndian(cast(ushort)random);
            ushort port = cast(ushort)(0xC000 | (random >> 16));
            InetAddress local = server.family == AddressFamily.ipv6 ? InetAddress(IPv6Addr.any, port) : InetAddress(IPAddr.any, port);
            _endpoint = udp_open(&local, &server, &receive);
            if (_endpoint)
                return cast(void)_endpoint.send(_query[0 .. _length]);
        }
    }

    // When `server` may be asked first again. Null if it never kept us waiting.
    MonoTime* silence(InetAddress server, bool add)
    {
        version (dns_server)
            if (_servers.length)
                return forwarder_silence(server);
        Silence* oldest = &_silence[0];
        foreach (ref s; _silence)
        {
            if (s.server == server)
                return &s.until;
            if (s.until < oldest.until)
                oldest = &s;
        }
        if (!add)
            return null;
        oldest.server = server;
        return &oldest.until;
    }

    void receive(UDPEndpoint*, const(void)[] data, ref UDPReceiveInfo)
    {
        const(ubyte)[] reply = cast(const(ubyte)[])data;
        ptrdiff_t n = check_reply(reply);
        if (n == unrelated)
            return;
        g_app.cancel(&next_attempt);
        if (n == server_failed)
            return try_next(getTime());
        if (reply[2] & (DNSFlags.TC >> 8))
        {
            version (tcp)
            {
                InetAddress server = _endpoint.remote;
                close();
                _connection = tcp_connect(server, &tcp_receive, &tcp_event);
                if (_connection)
                    return g_app.schedule(getTime() + tcp_timeout, &next_attempt);
            }
            return try_next(getTime());
        }
        complete(reply);
    }

    version (tcp)
    {
        void tcp_event(TCPConnection* connection, IPEvent event)
        {
            if (event != IPEvent.connected)
            {
                g_app.cancel(&next_attempt);
                return g_app.schedule(getTime(), &next_attempt); // the connection is still in use here
            }
            Page* page = page_alloc(2 + _length);
            if (!page)
                return;
            ubyte[] data = cast(ubyte[])page.data;
            data[0 .. 2] = nativeToBigEndian(_length);
            data[2 .. $] = _query[0 .. _length];
            connection.send_page(page);
        }

        void tcp_receive(TCPConnection*, const(void)[] data, MonoTime)
        {
            _received ~= cast(const(ubyte)[])data;
            if (_received.length < 2)
                return;
            size_t length = _received[][0 .. 2].bigEndianToNative!ushort;
            if (_received.length - 2 < length)
                return;
            Array!ubyte received = _received.move;
            const(ubyte)[] reply = received[][2 .. 2 + length];
            g_app.cancel(&next_attempt);
            if (check_reply(reply) != 0)
                return try_next(getTime());
            complete(reply);
        }
    }

    version (mdns)
    {
        void link_result(ref const MDNSResult result)
        {
            size_t type = _length - 4;
            if (!result.ttl || result.type != _query[type + 1] || !wire_equal(result.name, _query[12 .. type]) || _num_found == max_addresses)
                return;
            InetAddress address;
            if (result.type == DNSType.AAAA)
            {
                IPv6Addr a = read_aaaa(result.data);
                if (_routable && a.is_link_local)
                    return;
                address = InetAddress(a, 0, 0, a.is_link_local ? result.link.scope_id : 0);
            }
            else if (result.data.length == 4)
                address = InetAddress(IPAddr(result.data[0 .. 4]), 0);
            else
                return;
            foreach (ref known; _found[0 .. _num_found])
                if (known == address)
                    return;
            _found[_num_found++] = address;
            if (_num_found == 1)
                g_app.schedule(getTime(), &found); // the rest of this packet may hold more
        }

        void link_ended()
        {
            for (LinkLookup* l = _lookups; l; l = l.next)
                if (l.request)
                    return;
            if (!_num_found)
                g_app.schedule(getTime(), &found);
        }
    }

    version (LocalNames)
    void found(MonoTime)
    {
        InetAddress[max_addresses] addresses = _found;
        size_t n = _num_found;
        DNSHandler handler = _on_addresses;
        release();
        handler(addresses[0 .. n]);
    }

    void complete(const(ubyte)[] reply)
    {
        InetAddress[max_addresses] addresses = void;
        ptrdiff_t n;
        if (_on_addresses && (reply[3] & DNSFlags.RCODE) == DNSRCode.no_error)
            n = read_addresses(reply, addresses);
        if (n == server_failed)
            return try_next(getTime());
        DNSHandler on_addresses = _on_addresses;
        DNSReplyHandler on_reply = _on_reply;
        release();
        if (on_addresses)
            on_addresses(addresses[0 .. n]);
        else
            on_reply(reply);
    }

    ptrdiff_t check_reply(const(ubyte)[] message) const
    {
        DNSReader rd;
        size_t end = question_end(_query[0 .. _length]);
        if (!rd.open(message) || message[0 .. 2] != _query[0 .. 2] || (rd.flags & (DNSFlags.QR | DNSFlags.OPCODE)) != DNSFlags.QR)
            return unrelated;
        if (rd.count[DNSSection.question] != 1 || !same_question(message, _query[12 .. end]))
            return unrelated;
        ushort rcode = rd.flags & DNSFlags.RCODE;
        return rd.validate() == message.length && (rcode == DNSRCode.no_error || rcode == DNSRCode.name_error) ? 0 : server_failed;
    }

    ptrdiff_t read_addresses(const(ubyte)[] message, ref InetAddress[max_addresses] addresses) const
    {
        DNSReader rd;
        DNSQuestion q;
        rd.open(message);
        rd.question(q);
        ubyte[max_name] owner = void;
        size_t length = name_at(message, q.name, owner[]);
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
                if (rec.type != q.type || n == max_addresses)
                    continue;
                if (q.type == DNSType.AAAA)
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

    void fail()
    {
        DNSHandler on_addresses = _on_addresses;
        DNSReplyHandler on_reply = _on_reply;
        ubyte[max_query] query = _query;
        size_t length = _length;
        release();
        if (on_addresses)
            return on_addresses(null);
        query[2] |= DNSFlags.QR >> 8;
        query[3] |= DNSRCode.server_failure;
        on_reply(query[0 .. length]);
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
        version (tcp)
        {
            if (_connection)
                _connection.close();
            _connection = null;
            _received.clear();
        }
        version (mdns)
        {
            while (LinkLookup* l = _lookups)
            {
                _lookups = l.next;
                mdns.cancel(l.request);
                free(l);
            }
        }
    }
}


private:

version (mdns)
{
    struct LinkLookup
    {
    nothrow @nogc:
        LinkLookup* next;
        DNSRequest* owner;
        MDNSRequest* request;

        void result(const(MDNSResult)* r)
        {
            if (r)
                return owner.link_result(*r);
            request = null;
            owner.link_ended();
        }
    }
}

enum uint max_rounds = 2;
enum uint first_timeout = 2; // seconds; doubles each time round the servers
enum Duration tcp_timeout = 5.seconds;
enum Duration local_timeout = 3.seconds;
enum Duration silent_time = 300.seconds;
enum uint max_port_draws = 8; // the host may use or reserve a port
enum size_t max_addresses = 4;
enum ptrdiff_t server_failed = -1;
enum ptrdiff_t unrelated = -2;

__gshared InetAddress[max_dns_servers] _servers;
__gshared ubyte _num_servers;
__gshared Silence[max_dns_servers] _silence;

struct Silence
{
    InetAddress server;
    MonoTime until;
}

DNSRequest* start(const(ubyte)[] query, const(InetAddress)[] servers)
{
    DNSRequest* request = alloc!DNSRequest();
    version (dns_server)
        request._servers = servers;
    request._query[0 .. query.length] = query[];
    request._length = cast(ushort)query.length;
    g_app.schedule(getTime(), &request.next_attempt); // a server on this device replies from inside send
    return request;
}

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
    version (UseInternalIPStack)
    static if (has!"inet6")
    {
        import protocol.ip.nd : ra_dns_servers;

        static if (has!"dhcp_client")
        {
            import protocol.dhcp.client6 : DHCP6Client;

            foreach (client; Collection!DHCP6Client().values)
                foreach (address; client.dns_servers)
                    if (n < max_dns_servers && client.iface)
                        servers[n++] = InetAddress(address, dns_port, 0, address.is_link_local ? client.iface.scope_id : 0);
        }
        n += ra_dns_servers(servers[n .. $]);
    }
    return n;
}

unittest
{
    static immutable ubyte[] query = cast(immutable(ubyte)[])"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04host\x04test\x00\x00\x01\x00\x01";
    static immutable ubyte[] question = cast(immutable(ubyte)[])"\x04HOST\x04test\x00\x00\x01\x00\x01";
    static immutable ubyte[] cname = cast(immutable(ubyte)[])"\xC0\x0C\x00\x05\x00\x01\x00\x00\x00\x3C\x00\x08\x05alias\xC0\x11";
    static immutable ubyte[] a = cast(immutable(ubyte)[])"\xC0\x27\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x01";
    static immutable ubyte[] own = cast(immutable(ubyte)[])"\xC0\x0C\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x01";

    DNSRequest r;
    r._query[0 .. query.length] = query[];
    r._length = query.length;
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

    ptrdiff_t read_reply(const(ubyte)[] message, ref InetAddress[max_addresses] found) nothrow @nogc
    {
        ptrdiff_t n = r.check_reply(message);
        return n ? n : r.read_addresses(message, found);
    }

    const(ubyte)[] good = reply(0x81, 0x80, 2, question, cname, a);
    assert(read_reply(good, found) == 1 && found[0] == InetAddress(IPAddr(192, 0, 2, 1), 0));
    foreach (end; 0 .. good.length)
        assert(read_reply(good[0 .. end], found) == (end < 12 + question.length ? unrelated : server_failed));

    assert(read_reply(reply(0x81, 0x80, 5, question, own, own, own, own, own), found) == max_addresses);
    assert(read_reply(reply(0x81, 0x80, 1, question, cname), found) == 0);
    assert(read_reply(reply(0x81, 0x83, 0, question), found) == 0);
    assert(read_reply(reply(0x81, 0x82, 0, question), found) == server_failed);
    assert(read_reply(reply(0x81, 0x80, 2, question, own, cast(const(ubyte)[])"\xC0\x0C\x00"), found) == server_failed);
    assert(read_reply(reply(0x81, 0x80, 1, question, own, own), found) == server_failed);

    static immutable ubyte[] other = cast(immutable(ubyte)[])"\x05other\x00\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x63";
    static immutable ubyte[] target = cast(immutable(ubyte)[])"\x05alias\xC0\x11\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x07";
    static immutable ubyte[] self = cast(immutable(ubyte)[])"\xC0\x0C\x00\x05\x00\x01\x00\x00\x00\x3C\x00\x02\xC0\x0C";
    assert(read_reply(reply(0x81, 0x80, 1, question, other), found) == 0);
    assert(read_reply(reply(0x81, 0x80, 3, question, cname, other, a), found) == 1 && found[0] == InetAddress(IPAddr(192, 0, 2, 1), 0));
    assert(read_reply(reply(0x81, 0x80, 2, question, target, cname), found) == 1 && found[0] == InetAddress(IPAddr(192, 0, 2, 7), 0));
    assert(read_reply(reply(0x81, 0x80, 1, question, self), found) == server_failed);
    assert(read_reply(reply(0x81, 0x80, 3, question, cname, a, self), found) == server_failed, "two aliases");
    assert(read_reply(reply(0x81, 0x80, 3, question, cname, a, own), found) == server_failed, "an alias with its own address");
    assert(read_reply(reply(0x81, 0x80, 3, question, own, target, cname), found) == server_failed);
    static immutable ubyte[] own6 = cast(immutable(ubyte)[])"\xC0\x0C\x00\x1C\x00\x01\x00\x00\x00\x3C\x00\x10\x20\x01\x0D\xB8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01";
    assert(read_reply(reply(0x81, 0x80, 2, question, own, own6), found) == 1);
    assert(read_reply(reply(0x81, 0x80, 3, question, cname, a, own6), found) == server_failed);
    static immutable ubyte[] question6 = cast(immutable(ubyte)[])"\x04host\x04test\x00\x00\x1C\x00\x01";
    r._query[query.length - 3] = DNSType.AAAA;
    assert(read_reply(reply(0x81, 0x80, 2, question6, cname, own), found) == server_failed);
    static immutable ubyte[] alias6 = cast(immutable(ubyte)[])"\xC0\x0C\x00\x05\x00\x01\x00\x00\x00\x3C\x00\x09\x06alias6\xC0\x11";
    static immutable ubyte[] target6 = cast(immutable(ubyte)[])"\xC0\x27\x00\x1C\x00\x01\x00\x00\x00\x3C\x00\x10\x20\x01\x0D\xB8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01";
    foreach (parts; 0 .. 2)
    {
        const(ubyte)[] m = parts ? reply(0x81, 0x80, 2, question6, alias6, target6) : reply(0x81, 0x80, 1, question6, own6);
        assert(read_reply(m, found) == 1 && found[0] == InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1), 0), "at an odd offset and an even one");
    }
    r._query[query.length - 3] = DNSType.A;
    assert(read_reply(reply(0x89, 0x80, 1, question, own), found) == unrelated, "not a standard query");

    assert(read_reply(reply(0x01, 0x00, 0, question), found) == unrelated, "a query is not a reply");
    assert(read_reply(reply(0x81, 0x80, 1, query[12 .. 22], cast(const(ubyte)[])"\x00\x1C\x00\x01", own), found) == unrelated);
    assert(read_reply(reply(0x81, 0x80, 1, cast(const(ubyte)[])"\x05other\xC0\x0C\x00\x01\x00\x01", own), found) == unrelated);
    r._query[1] = 0x35;
    assert(read_reply(reply(0x81, 0x80, 1, question, own), found) == unrelated);
}

version (unittest) version (UseInternalIPStack)
{
    import urt.hash : internet_checksum;
    import manager.base : CID, ObjectFlags;
    import manager.collection : collection_type_info;
    import protocol.ip : IPProtocol;
    import router.iface : LinkStatus;
    import router.iface.ethernet : EthernetStation;
    import router.iface.mac : MACAddress;
    import router.iface.packet;
}

version (unittest) version (UseInternalIPStack)
package(protocol.dns) final class DNSTestLink : EthernetStation
{
    enum type_name = "dns-test-link";
    enum MACAddress peer = MACAddress(2, 0, 0, 0, 0, 0x53);
nothrow @nogc:

    Array!ubyte arp_request;
    Array!ubyte frame;

    ~this() {}
    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DNSTestLink, id, flags);
        _state = State.running;
        _status.link_status = LinkStatus.up;
    }
    override void medium_tx(Packet* packet)
    {
        const(ubyte)[] data = cast(const(ubyte)[])packet.data;
        if (packet.eth.ether_type == EtherType.ip6)
            sent6(data);
        if (packet.eth.ether_type == EtherType.arp)
            arp_request = data;
        else if (packet.eth.ether_type == EtherType.ip4 && data[9] != IPProtocol.icmp && data[16] < 224)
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
        packet.packet.set_checksum_verified();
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

    void reply(ubyte rcode, scope const(ubyte)[] answer, IPAddr from, DNSSection section = DNSSection.answer)
    {
        const(ubyte)[] datagram = datagram();
        const(ubyte)[] query = datagram[28 .. $];
        size_t end = question_end(query);
        ubyte[256] b = void;
        b[0 .. end] = query[0 .. end];
        b[end .. end + answer.length] = answer[];
        b[2] = 0x81;
        b[3] = 0x80 | rcode;
        b[6 .. 12] = 0;
        b[5 + 2 * section] = answer.length != 0;
        send_udp(b[0 .. end + answer.length], InetAddress(from, dns_port), InetAddress(IPAddr(datagram[12 .. 16][0 .. 4]), datagram[20 .. 22][0 .. 2].bigEndianToNative!ushort));
    }

    void send_udp(scope const(ubyte)[] data, InetAddress from, InetAddress to)
    {
        ubyte[512] b = 0;
        size_t n = 8 + data.length;
        b[0 .. 2] = nativeToBigEndian(from.port);
        b[2 .. 4] = nativeToBigEndian(to.port);
        b[4 .. 6] = nativeToBigEndian(cast(ushort)n);
        b[6] = 0xFF;
        b[8 .. n] = data[];
        send_ip(IPProtocol.udp, b[0 .. n], from, to);
    }

    Array!ubyte query6;
    Array!ubyte dhcp6;
    Array!ubyte solicit;

    void sent6(const(ubyte)[] data)
    {
        if (data[6] == IPProtocol.icmp6 && data[40] == 135)
            solicit = data;
        else if (data[6] == IPProtocol.udp && data[42 .. 44] == [ 0, dns_port ])
            query6 = data;
        else if (data[6] == IPProtocol.udp && data[42 .. 44] == [ 547 >> 8, 547 & 0xFF ])
            dhcp6 = data;
    }

    static InetAddress address6(const(ubyte)[] b, ushort port = 0)
        => InetAddress(read_aaaa(b), port);

    void answer_solicit()
    {
        ubyte[32] advert = 0;
        advert[0] = 136;
        advert[4] = 0x60;
        advert[8 .. 24] = solicit[][48 .. 64];
        advert[24] = 2;
        advert[25] = 1;
        advert[26 .. 32] = peer.b[];
        send_ip(IPProtocol.icmp6, advert[], address6(solicit[][48 .. 64]), address6(solicit[][8 .. 24]));
    }

    void answer_dhcp6(ubyte type, scope const(ubyte)[] options)
    {
        const(ubyte)[] request = dhcp6[][48 .. $];
        ubyte[200] b = void;
        b[0] = type;
        b[1 .. 4] = request[1 .. 4];
        b[4 .. 18] = request[4 .. 18]; // it puts its client identifier first
        b[18 .. 18 + options.length] = options[];
        send_udp(b[0 .. 18 + options.length], InetAddress(IPv6AddrLit!"fe80::53", 547), address6(dhcp6[][8 .. 24], 546));
    }

    void send_ip(IPProtocol protocol, scope const(ubyte)[] payload, InetAddress from, InetAddress to)
    {
        import protocol.ip : pseudo_header_checksum_v6;

        ubyte[576] b = 0;
        bool ipv6 = from.family == AddressFamily.ipv6;
        size_t header = ipv6 ? 40 : 20;
        size_t n = header + payload.length;
        b[header .. n] = payload[];
        if (ipv6)
        {
            b[0] = 0x60;
            b[4 .. 6] = nativeToBigEndian(cast(ushort)payload.length);
            b[6] = protocol;
            b[7] = 255;
            foreach (i; 0 .. 8)
            {
                b[8 + i * 2 .. 10 + i * 2] = nativeToBigEndian(from._a.ipv6.addr.s[i]);
                b[24 + i * 2 .. 26 + i * 2] = nativeToBigEndian(to._a.ipv6.addr.s[i]);
            }
            if (protocol == IPProtocol.udp || protocol == IPProtocol.icmp6)
            {
                size_t at = protocol == IPProtocol.udp ? 46 : 42;
                b[at .. at + 2] = 0;
                ushort sum = internet_checksum(b[40 .. n], pseudo_header_checksum_v6(b[8 .. 24], b[24 .. 40], cast(uint)payload.length, protocol));
                b[at .. at + 2] = nativeToBigEndian(sum ? sum : ushort(0xFFFF));
            }
            return receive(b[0 .. n], EtherType.ip6);
        }
        b[0] = 0x45;
        b[2 .. 4] = nativeToBigEndian(cast(ushort)n);
        b[8] = 64;
        b[9] = protocol;
        b[12 .. 16] = from._a.ipv4.addr.b[];
        b[16 .. 20] = to._a.ipv4.addr.b[];
        b[10 .. 12] = nativeToBigEndian(internet_checksum(b[0 .. 20]));
        receive(b[0 .. n], EtherType.ip4);
    }
}

version (unittest) version (UseInternalIPStack)
public void test_dns_client()
{
    import urt.string : contains;
    import urt.system : sleep;
    import urt.variant : Variant;
    import manager.console.command : CommandCompletionState, CommandState;
    import manager.console.session : Session, StringSession;
    import manager.expression : NamedArgument;
    import protocol.ip.address : IPAddress, IPv6Address;
    import protocol.ip.tcp_stream : TCPStream;
    import router.iface : BaseInterface;

    static struct Sink
    {
    nothrow @nogc:
        uint calls;
        size_t found;
        InetAddress last;
        DNSRequest* next;
        bool again;

        void receive(UDPEndpoint*, const(void)[], ref UDPReceiveInfo) {}

        void resolved(const(InetAddress)[] addresses)
        {
            ++calls;
            found = addresses.length;
            if (found)
                last = addresses[0];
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
            reply[3] = DNSRCode.name_error;
            endpoint.sendto(reply[0 .. data.length], info.source);
        }
    }

    // the port of the last query can only be bound again once its request is closed
    static bool closed(DNSTestLink link, ref Sink sink)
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

    DNSTestLink link = Collection!DNSTestLink().create("dns-client-test");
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

    Sink late;
    InetAddress[2] both = [ InetAddress(first, 0), InetAddress(second, 0) ];
    set_dns_servers(both[]);
    request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
    expire(request);
    assert(link.server == first);
    expire(request);
    assert(link.server == second);
    link.reply(0, answer, second);
    request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
    expire(request);
    assert(link.server == second, "the first server was silent a moment ago");
    link.reply(2, null, second);
    assert(link.server == first, "but it is still there to fall back on");
    link.reply(0, answer, first);
    assert(late.calls == 2);
    request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
    g_app.cancel(&request.next_attempt);
    request.next_attempt(MonoTime() + silent_time - 1.msecs);
    assert(link.server == second);
    dns_cancel(request);
    request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
    g_app.cancel(&request.next_attempt);
    request.next_attempt(MonoTime() + silent_time);
    assert(link.server == first, "it gets another chance later");
    dns_cancel(request);

    InetAddress[3] three = [ InetAddress(first, 0), InetAddress(second, 0), InetAddress(IPAddrLit!"192.0.2.55", 0) ];
    set_dns_servers(three[]);
    request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
    expire(request);
    link.reply(2, null, first);
    assert(link.server == second && g_app.cancel(&request.next_attempt) == 1);
    request.next_attempt(getTime());
    assert(link.server == three[2]._a.ipv4.addr);
    dns_cancel(request);
    request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
    expire(request);
    foreach (_; 0 .. max_rounds)
    {
        assert(link.server == first);
        link.reply(2, null, first);
        assert(link.server == three[2]._a.ipv4.addr, "straight on to a server that answers");
        link.reply(2, null, three[2]._a.ipv4.addr);
        assert(link.server == second, "the silent one is the last resort");
        link.reply(2, null, second);
    }
    g_app.process_due();
    assert(late.calls == 3 && late.found == 0);

    // a reply that was cut short is not silence
    set_dns_servers(both[]);
    request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
    expire(request);
    const(ubyte)[] whole = link.datagram();
    ubyte[27] cut = whole[28 .. 28 + 27];
    cut[2] = 0x83;
    link.send_udp(cut[], InetAddress(first, dns_port), InetAddress(IPAddr(whole[12 .. 16][0 .. 4]), whole[20 .. 22][0 .. 2].bigEndianToNative!ushort));
    version (tcp)
        expire(request);
    assert(link.server == second);
    dns_cancel(request);
    request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
    expire(request);
    assert(link.server == first);
    dns_cancel(request);

    version (dns_server)
    {
        // a forwarding entry's dead server says nothing about ours
        import protocol.dns.server_names : DNSStatic;

        enum IPAddr third = IPAddrLit!"192.0.2.55";
        DNSStatic forward = Collection!DNSStatic().create("dns-client-test", ObjectFlags.none, NamedArgument("hostname", "office.test"), NamedArgument("server", InetAddress(third, 0)));
        request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
        expire(request);
        expire(request);
        assert(link.server == second);
        dns_cancel(request);
        request = dns_resolve("office.test", AddressFamily.ipv4, &late.resolved);
        expire(request);
        assert(link.server == third);
        expire(request);
        dns_cancel(request);
        request = dns_resolve("host.test", AddressFamily.ipv4, &late.resolved);
        expire(request);
        assert(link.server == second);
        dns_cancel(request);
        forward.destroy();
    }

    OwnServer own;
    InetAddress[1] here = [ InetAddress(IPAddrLit!"192.0.2.2", dns_port) ];
    UDPEndpoint* listener = udp_open(&here[0], null, &own.receive);
    assert(listener && set_dns_servers(here[]));
    request = dns_resolve("host.test", AddressFamily.ipv4, &sink.resolved);
    assert(request && sink.calls == 2);
    expire(request);
    assert(sink.calls == 3 && sink.found == 0);

    version (mdns)
    {
        MDNSServer responder = Collection!MDNSServer().create("dns-client-test");
        for (uint i = 0; !responder.running; ++i)
        {
            assert(i < 100);
            sleep(10.msecs);
            g_app.process_due();
            Collection!MDNSServer().update_all();
        }
        set_dns_servers(null);
        request = dns_resolve("Lamp.local.", AddressFamily.ipv6, &sink.resolved);
        assert(request);
        static immutable ubyte[] lamp = cast(immutable(ubyte)[])("\x00\x00\x84\x00\x00\x00\x00\x03\x00\x00\x00\x00\x04lamp\x05local\x00\x00\x1C\x80\x01\x00\x00\x00\x78\x00\x10\xFE\x80\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x09" ~
            "\xC0\x0C\x00\x1C\x80\x01\x00\x00\x00\x00\x00\x10\x20\x01\x0D\xB8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x08" ~
            "\xC0\x0C\x00\x01\x80\x01\x00\x00\x00\x78\x00\x04\xC0\x00\x02\x09");
        InetAddress from = InetAddress(IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 9), mdns_port), group = InetAddress(mdns_address, mdns_port);
        link.send_udp(lamp, from, group);
        assert(sink.calls == 3);
        g_app.process_due();
        assert(sink.calls == 4 && sink.found == 1 && sink.last._a.ipv6.scope_id == link.scope_id);
        request = dns_resolve("lamp.local", AddressFamily.ipv4, &sink.resolved);
        dns_cancel(request);
        link.send_udp(lamp, from, group);
        g_app.process_due();
        assert(sink.calls == 4);
        request = dns_resolve("lamp.local", AddressFamily.ipv6, &sink.resolved);
        link.send_udp(lamp, from, group);
        dns_cancel(request);
        g_app.process_due();
        assert(sink.calls == 4, "cancelled with its answer waiting");

        DNSTestLink other = Collection!DNSTestLink().create("dns-client-test-other");
        g_app.process_due();
        request = dns_resolve("lamps.local", AddressFamily.ipv6, &sink.resolved);
        assert(request._lookups && request._lookups.next, "one for each link");
        other.destroy();
        g_app.process_due();
        assert(sink.calls == 4, "the other link may still answer");
        static immutable ubyte[] lamps = cast(immutable(ubyte)[])"\x00\x00\x84\x00\x00\x00\x00\x01\x00\x00\x00\x00\x05lamps\x05local\x00\x00\x1C\x80\x01\x00\x00\x00\x78\x00\x10\xFE\x80\x00\x00\x00\x00\x00\x00\x01\x02\x03\x04\x05\x06\x07\x08";
        link.send_udp(lamps, from, group);
        g_app.process_due();
        assert(sink.calls == 5 && sink.found == 1);
        assert(sink.last == InetAddress(IPv6Addr(0xfe80, 0, 0, 0, 0x102, 0x304, 0x506, 0x708), 0, 0, link.scope_id), "from an odd offset");

        request = dns_resolve("nobody.local", AddressFamily.ipv6, &sink.resolved);
        for (auto l = request._lookups; l; l = l.next)
        {
            assert(sink.calls == 5);
            mdns.cancel(l.request);
            l.result(null);
            g_app.process_due();
            if (sink.calls == 6)
                break;
        }
        assert(sink.calls == 6 && sink.found == 0, "every link gave up, reported once");
        responder.destroy();
        Collection!MDNSServer().update_all();
    }
    static if (has!"inet6" && has!"dhcp_client")
    {
        import protocol.dhcp.client6 : DHCP6Client;

        set_dns_servers(null);
        DNSTestLink quiet = Collection!DNSTestLink().create("dns-client-test-quiet");
        IPv6Address[2] local;
        foreach (i, on; [ quiet, link ])
            local[i] = Collection!IPv6Address().create(i ? "dns-client-test" : "dns-client-test-quiet", ObjectFlags.none, NamedArgument("address", IPv6NetworkAddress(IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, cast(ushort)(2 + i)), 64)), NamedArgument("interface", cast(BaseInterface)on));
        DHCP6Client dhcp = Collection!DHCP6Client().create("dns-client-test", ObjectFlags.none, NamedArgument("interface", cast(BaseInterface)link));
        static immutable ubyte[] lease = cast(immutable(ubyte)[])("\x00\x02\x00\x02\x12\x34" ~
            "\x00\x03\x00\x28\x00\x00\x00\x01\x00\x00\x0E\x10\x00\x00\x1C\x20\x00\x05\x00\x18\x20\x01\x0D\xB8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\x00\x00\x1C\x20\x00\x00\x2A\x30" ~
            "\x00\x17\x00\x20\xFF\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\xFE\x80\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x53");
        foreach (ubyte type; [ 2, 7 ])
        {
            for (uint i = 0; !link.dhcp6.length; ++i)
            {
                assert(i < 100);
                sleep(10.msecs);
                Collection!DHCP6Client().update_all();
                g_app.process_due();
            }
            link.answer_dhcp6(type, lease);
            link.dhcp6.clear();
        }
        assert(dhcp.dns_servers.length == 1, "a multicast address is not a server");
        request = dns_resolve("host.test", AddressFamily.ipv4, &sink.resolved);
        link.solicit.clear();
        quiet.solicit.clear();
        expire(request);
        assert(link.solicit.length && !quiet.solicit.length);
        link.answer_solicit();
        assert(link.query6.length && link.query6[24 .. 40] == lease[$ - 16 .. $] && !quiet.query6.length);
        dns_cancel(request);
        dhcp.destroy();
        Collection!DHCP6Client().update_all();
        foreach (a; local)
            a.destroy();
        quiet.destroy();
    }

    listener.close();
    stream.destroy();
    address.destroy();
    link.destroy();
    set_dns_servers(null);
}
