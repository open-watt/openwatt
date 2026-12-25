module protocol.dns.server;

version (dns_server):

import urt.array;
import urt.encoding : base64url_decode, base64url_decode_length;
import urt.endian : bigEndianToNative, nativeToBigEndian;
import urt.inet;
import urt.lifetime;
import urt.mem;
import urt.mem.temp : tconcat;
import urt.meta.enuminfo;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.console.table : Table;
import manager.expression : NamedArgument;
import manager.features : has;

import protocol.dns.client;
import protocol.dns.message;
import protocol.dns.server_names;
import protocol.ip.address;
version (tcp)
{
    import protocol.ip.tcp_stream;
    import router.stream;
}
version (http_server)
{
    import protocol.http.message;
    import protocol.http.server;
}
version (tls)
    import protocol.tls;

import router.iface;
import router.iface.endpoint;

nothrow @nogc:


enum NSProtocol : ubyte
{
    dns,
    dot,
    doh,
    llmnr,
    nbns,
    wins,
}

DNSServer local_dns_server(const BaseInterface link, bool ipv6 = false)
{
    foreach (DNSServer server; Collection!DNSServer().values)
        if ((ipv6 ? server._udp6 : server._udp4) && (!server._restricted || server._interface.get is link))
            return server;
    return null;
}

final class DNSServer : ActiveObject
{
    version (tls)
        alias TLSProperties = AliasSeq!(Prop!("certificates", certificates));
    else
        alias TLSProperties = AliasSeq!();
    version (http_server)
        alias HTTPProperties = AliasSeq!(Prop!("doh-server", doh_server),
                                         Prop!("doh-uri", doh_uri));
    else
        alias HTTPProperties = AliasSeq!();
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("protocols", protocols),
                                 Prop!("domain", domain),
                                 Prop!("cache-size", cache_size),
                                 TLSProperties,
                                 HTTPProperties);
nothrow @nogc:

    ~this()
    {
        flush_cache();
    }

    enum type_name = "dns-server";
    enum path = "/protocol/dns/server";
    enum collection_id = CollectionType.dns_server;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DNSServer, id, flags);
    }

    inout(BaseInterface) iface() inout pure
        => _interface;
    void iface(BaseInterface value)
    {
        _interface = value;
        _restricted = value !is null;
        mark_set!(typeof(this), "interface")();
        restart();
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
        restart();
    }
    void protocols(ref Array!String value)
        => protocols(value[]);

    ref const(String) domain() const pure
        => _domain;
    void domain(String value)
    {
        _domain = value.move;
        mark_set!(typeof(this), "domain")();
    }

    uint cache_size() const pure
        => _cache_size;
    void cache_size(uint value)
    {
        _cache_size = value;
        while (_cache.length > value)
            drop_cached(_cache.length - 1);
        mark_set!(typeof(this), "cache-size")();
    }

    version (tls)
    {
        const(char)[][] certificates() const
        {
            import urt.mem.temp : talloc_array;

            auto buf = talloc_array!(const(char)[])(_certificates.length);
            size_t n = 0;
            foreach (ref c; _certificates)
                if (c)
                    buf[n++] = c.name[];
            return buf[0 .. n];
        }
        void certificates(Certificate[] value)
        {
            _certificates.clear();
            foreach (c; value)
                _certificates.emplaceBack(c);
            mark_set!(typeof(this), "certificates")();
            restart();
        }
    }

    version (http_server)
    {
        inout(HTTPServer) doh_server() inout pure
            => _doh_server;
        void doh_server(HTTPServer value)
        {
            stop_doh();
            _doh_server = value;
            mark_set!(typeof(this), "doh-server")();
            restart();
        }

        ref const(String) doh_uri() const pure
            => _doh_uri;
        void doh_uri(String value)
        {
            _doh_uri = value.move;
            mark_set!(typeof(this), "doh-uri")();
            restart();
        }
    }

    void list_cached(ref Table table)
    {
        MonoTime now = getTime();
        foreach (ref c; _cache[])
        {
            uint age = cast(uint)(now - c.stored).as!"seconds";
            if (age >= c.ttl)
                continue;
            DNSReader rd;
            DNSQuestion q;
            ubyte[max_name] wire = void;
            MutableString!0 text;
            rd.open(c.message);
            rd.question(q);
            name_text(wire[0 .. name_at(c.message, q.name, wire[])], text);
            const(char)[] type = enum_key_from_value!DNSType(q.type);
            table.add_row();
            table.cell(text[]);
            table.cell(type ? type : tconcat(cast(ushort)q.type));
            table.cell(tconcat(rd.count[DNSSection.answer]));
            table.cell(tconcat(c.ttl - age));
            table.cell(name[]);
        }
    }

    void flush_cache()
    {
        while (_cache.length)
            drop_cached(_cache.length - 1);
    }

protected:

    override bool validate() const pure
    {
        version (tls)
            if (enabled(NSProtocol.dot) && _certificates.empty)
                return false;
        version (http_server)
            if (enabled(NSProtocol.doh) && (!_doh_server || _doh_uri.empty))
                return false;
        return _protocols != 0;
    }

    override CompletionStatus startup()
    {
        if (enabled(NSProtocol.dns))
        {
            _udp4 = listen(InetAddress(IPAddr.any, dns_port));
            static if (has!"inet6")
                _udp6 = listen(InetAddress(IPv6Addr.any, dns_port));
            version (tcp)
                _tcp_server = open_server!TCPServer(NamedArgument("port", dns_port));
            if (!_udp4)
            {
                log.error("cannot bind UDP port ", dns_port);
                return CompletionStatus.error;
            }
        }
        version (tls)
        {
            if (enabled(NSProtocol.dot))
            {
                BaseObject[8] certs;
                size_t n;
                foreach (ref c; _certificates)
                    if (c && n < certs.length)
                        certs[n++] = c.get;
                _dot_server = open_server!TLSServer(NamedArgument("port", dot_port), NamedArgument("certificates", certs[0 .. n]));
            }
        }
        version (http_server)
        {
            if (enabled(NSProtocol.doh) && !_doh_server.add_uri_handler(doh_methods, _doh_uri[], &doh_request))
                log.error("something else already answers ", _doh_uri);
        }
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        while (_pending.length)
            cancel(_pending[$ - 1]);
        foreach (ep; [ _udp4, _udp6 ])
            if (ep)
                ep.close();
        _udp4 = null;
        _udp6 = null;

        version (tcp)
        {
            foreach (server; [ _tcp_server, _dot_server ])
                if (server)
                    server.destroy();
            _tcp_server = null;
            _dot_server = null;
            g_app.cancel(&sweep);
            foreach (ref c; _connections)
                if (Stream stream = c.stream.get)
                    stream.destroy();
            _connections.clear();
        }
        version (http_server)
            stop_doh();
        return CompletionStatus.complete;
    }

private:
    enum ubyte built_protocols = 1 << NSProtocol.dns
        | (has!"tls" ? 1 << NSProtocol.dot : 0)
        | (has!"http_server" ? 1 << NSProtocol.doh : 0);

    // Who asked, and what their reply may look like.
    struct Client
    {
        UDPEndpoint* endpoint;
        ObjectRef!Stream stream;
        ObjectRef!BaseInterface link;
        InetAddress address;
        version (http_server)
        {
            bool http;
            HTTPVersion http_version;
        }
        ushort id;
        ushort limit;
        bool recurse;
        bool edns;
        bool dnssec;
        bool unchecked;
    }

    struct Pending
    {
    nothrow @nogc:
        DNSServer server;
        DNSRequest* request;
        Client client;

        void replied(const(ubyte)[] reply)
        {
            server.replied(&this, reply);
        }

        void client_changed(ActiveObject, StateSignal signal)
        {
            if (signal == StateSignal.offline || signal == StateSignal.destroyed)
                server.cancel(&this);
        }
    }

    struct CachedReply
    {
        ubyte[] message;
        MonoTime stored;
        uint ttl;
        bool dnssec;
    }

    version (tcp)
    struct Connection
    {
        ObjectRef!Stream stream;
        ObjectRef!BaseInterface link;
        Array!ubyte received;
        MonoTime last_activity;
    }

    ObjectRef!BaseInterface _interface;
    bool _restricted;
    ubyte _protocols = 1 << NSProtocol.dns;
    String _domain = StringLit!"lan";
    uint _cache_size = 128;
    UDPEndpoint* _udp4;
    UDPEndpoint* _udp6;
    Array!(Pending*) _pending;
    Array!CachedReply _cache;

    version (tcp)
    {
        TCPServer _tcp_server;
        TCPServer _dot_server;
        Array!Connection _connections;
    }

    version (http_server)
    {
        ObjectRef!HTTPServer _doh_server;
        String _doh_uri = StringLit!"/dns-query";
    }
    version (tls)
        Array!(ObjectRef!Certificate) _certificates;

    bool enabled(NSProtocol p) const pure
        => (_protocols & (1 << p)) != 0;

    UDPEndpoint* listen(InetAddress local)
        => udp_open(&local, null, &receive);

    // A forwarder that answers strangers gets used to flood others, so with no interface chosen only local clients count.
    bool accepts(ref const InetAddress source, ref BaseInterface link)
    {
        if (_restricted)
            return link && link is _interface.get;
        BaseInterface connected = subnet_interface(source);
        if (!link)
            link = connected;
        return connected || is_private(source);
    }

    void receive(UDPEndpoint* endpoint, const(void)[] data, ref UDPReceiveInfo info)
    {
        BaseInterface link = info.ingress;
        if (!accepts(info.source, link))
            return;
        Client client;
        client.link = link;
        client.endpoint = endpoint;
        client.address = info.source;
        client.limit = min_udp_reply;
        query(cast(const(ubyte)[])data, client);
    }

    void query(const(ubyte)[] message, ref Client client)
    {
        DNSReader rd;
        if (!rd.open(message) || (rd.flags & DNSFlags.QR))
            return;
        client.id = rd.id;
        client.recurse = (rd.flags & DNSFlags.RD) != 0;
        if (rd.flags & DNSFlags.OPCODE)
            return refuse(client, rd.flags, DNSRCode.not_implemented);

        DNSQuestion q;
        ubyte[max_name] name = void;
        if (rd.count[DNSSection.question] != 1 || rd.validate() != message.length)
            return refuse(client, rd.flags, DNSRCode.format_error);
        rd.open(message);
        rd.question(q);
        while (rd.more())
        {
            DNSRecord rec;
            rd.record(rec);
            if (rec.type != DNSType.OPT)
                continue;
            client.edns = true;
            client.dnssec = (rec.ttl & edns_dnssec) != 0;
            if (client.endpoint && rec.class_ > client.limit)
                client.limit = rec.class_ < max_udp_reply ? rec.class_ : max_udp_reply;
        }

        if (q.class_ != DNSClass.IN)
            return refuse(client, rd.flags, DNSRCode.refused);

        const(ubyte)[] owner = name[0 .. name_at(message, q.name, name[])];
        client.unchecked = (rd.flags & DNSFlags.CD) != 0;
        ubyte[max_query] buffer = void;
        DNSWriter w = DNSWriter(buffer[], 0, cast(ushort)(DNSFlags.RD | (client.unchecked ? DNSFlags.CD : 0)));
        w.question(owner, q.type, q.class_);
        size_t at = w.record(null, DNSType.OPT, max_udp_reply, client.dnssec ? edns_dnssec : 0);
        w.end_record(DNSSection.additional, at);
        const(ubyte)[] upstream = w.message();

        ubyte[max_local_reply] room = void;
        DNSWriter local = DNSWriter(room[], 0, DNSFlags.QR | DNSFlags.AA);
        local.question(owner, q.type, q.class_);
        DNSRCode code;
        if (answer_locally(owner, q.type, _domain[], client.link.get, local, code))
        {
            const(ubyte)[] found = local.message();
            room[3] = code;
            return reply(client, found, found, 0);
        }
        if (CachedReply* hit = client.unchecked ? null : cached(upstream, client.dnssec))
            return reply(client, hit.message, upstream, cast(uint)(getTime() - hit.stored).as!"seconds");

        if (_pending.length == max_pending)
            return refuse(client, rd.flags, DNSRCode.server_failure);
        foreach (p; _pending[])
            if (p.client.id == client.id && p.client.address == client.address && p.client.endpoint is client.endpoint && client.endpoint)
                return;
        Pending* p = alloc!Pending();
        p.server = this;
        p.client = client;
        p.request = dns_forward(upstream, &p.replied);
        _pending ~= p;
        if (Stream stream = client.stream.get)
            stream.subscribe(&p.client_changed);
    }

    void cancel(Pending* pending)
    {
        dns_cancel(pending.request);
        remove(pending);
    }

    void remove(Pending* pending)
    {
        if (Stream stream = pending.client.stream.get)
            stream.unsubscribe(&pending.client_changed);
        _pending.removeFirstSwapLast(pending);
        free(pending);
    }

    void replied(Pending* pending, const(ubyte)[] message)
    {
        Client client = pending.client;
        remove(pending);

        Array!ubyte copy = message;
        uint ttl;
        message = copy[][0 .. without_edns(copy[], ttl)];
        if (ttl && !client.unchecked)
            store(message, ttl, client.dnssec);
        reply(client, message, message, 0);
    }

    // `question` holds the name as this client spelled it.
    void reply(ref Client client, const(ubyte)[] message, const(ubyte)[] question, uint age)
    {
        enum size_t prefix = 2;
        enum size_t opt = 11;
        size_t end = question_end(message);
        size_t room = client.endpoint ? client.limit : ushort.max;
        bool truncate = message.length + (client.edns ? opt : 0) > room;
        size_t length = truncate ? end : message.length;

        Array!ubyte buffer;
        ubyte[] b = buffer.extend(prefix + length + (client.edns ? opt : 0));
        b[0 .. prefix] = nativeToBigEndian(cast(ushort)(b.length - prefix));
        ubyte[] m = b[prefix .. $];
        m[0 .. length] = message[0 .. length];
        m[12 .. end] = question[12 .. end];
        m[0 .. 2] = nativeToBigEndian(client.id);
        m[2] = cast(ubyte)((m[2] & ~(DNSFlags.RD >> 8)) | (client.recurse ? DNSFlags.RD >> 8 : 0));
        m[3] |= DNSFlags.RA;
        if (truncate)
        {
            m[2] |= DNSFlags.TC >> 8;
            m[6 .. 12] = 0;
        }
        else if (age)
            age_records(m[0 .. length], age);
        if (client.edns)
        {
            m[length .. $] = 0;
            m[length + 2] = DNSType.OPT;
            m[length + 3 .. length + 5] = nativeToBigEndian(max_udp_reply);
            m[length + 7] = client.dnssec ? edns_dnssec >> 8 : 0;
            m[10 .. 12] = nativeToBigEndian(cast(ushort)(m[10 .. 12].bigEndianToNative!ushort + 1));
        }
        send(client, b);
    }

    void refuse(ref Client client, ushort flags, DNSRCode code)
    {
        ubyte[2 + 12] b = 0;
        b[1] = 12;
        b[2 .. 4] = nativeToBigEndian(client.id);
        b[4 .. 6] = nativeToBigEndian(cast(ushort)(DNSFlags.QR | (flags & (DNSFlags.OPCODE | DNSFlags.RD)) | code));
        send(client, b[]);
    }

    void send(ref Client client, const(ubyte)[] framed)
    {
        if (client.endpoint)
            client.endpoint.sendto(framed[2 .. $], client.address);
        else if (Stream stream = client.stream.get)
        {
            version (http_server)
            {
                if (client.http)
                {
                    HTTPMessage response = create_response(client.http_version, 200, dns_message, framed[2 .. $]);
                    response.headers ~= HTTPParam(StringLit!"Cache-Control", StringLit!"no-store");
                    respond(stream, response);
                    return;
                }
            }
            stream.send_bytes(framed);
        }
    }

    CachedReply* cached(const(ubyte)[] query, bool dnssec)
    {
        const(ubyte)[] question = query[12 .. question_end(query)];
        foreach (i, ref c; _cache[])
        {
            if (c.dnssec != dnssec || !same_question(c.message, question))
                continue;
            if (getTime() - c.stored < c.ttl.seconds)
                return &c;
            drop_cached(i);
            break;
        }
        return null;
    }

    void store(const(ubyte)[] message, uint ttl, bool dnssec)
    {
        if (!_cache_size || message.length > max_udp_reply)
            return;
        MonoTime now = getTime();
        if (_cache.length >= _cache_size)
        {
            size_t first;
            foreach (i, ref c; _cache[])
                if (c.stored + c.ttl.seconds < _cache[first].stored + _cache[first].ttl.seconds)
                    first = i;
            drop_cached(first);
        }
        ubyte[] copy = cast(ubyte[])alloc(message.length);
        copy[] = message[];
        _cache ~= CachedReply(copy, now, ttl, dnssec);
    }

    void drop_cached(size_t i)
    {
        free(_cache[i].message);
        _cache.removeSwapLast(i);
    }

    version (tcp)
    {
        TCPServer open_server(T)(NamedArgument[] settings...)
        {
            auto servers = Collection!T();
            TCPServer server = servers.create(servers.generate_name(name[]), ObjectFlags.dynamic, settings);
            if (server)
                server.set_connection_callback(&accept, null);
            return server;
        }

        void accept(Stream stream, ref const InetAddress remote, void*)
        {
            Stream transport = stream;
            version (tls)
                if (TLSStream secure = dyn_cast!TLSStream(stream))
                    transport = secure.stream;
            BaseInterface link = dyn_cast!TCPStream(transport).ingress_iface;
            remove_idle(getTime());
            if (_connections.length == max_connections || !accepts(remote, link))
                return stream.destroy();
            Connection* c = &_connections.pushBack();
            c.stream = stream;
            c.link = link;
            c.last_activity = getTime();
            stream.rx_handler(&stream_rx);
            if (_connections.length == 1)
            {
                g_app.cancel(&sweep);
                g_app.schedule(getTime() + idle_timeout, &sweep);
            }
        }

        void stream_rx(Stream stream, const(void)[] data, MonoTime rx_time)
        {
            foreach (ref c; _connections[])
            {
                if (c.stream.get !is stream)
                    continue;
                c.last_activity = rx_time;
                c.received ~= cast(const(ubyte)[])data;
                size_t taken;
                while (c.received.length - taken >= 2)
                {
                    const(ubyte)[] rest = c.received[][taken .. $];
                    size_t length = rest[0 .. 2].bigEndianToNative!ushort;
                    if (length > max_udp_reply)
                    {
                        stream.rx_handler(null);
                        c.last_activity = MonoTime();
                        return;
                    }
                    if (rest.length - 2 < length)
                        break;
                    Client client;
                    client.stream = stream;
                    client.link = c.link.get;
                    query(rest[2 .. 2 + length], client);
                    taken += 2 + length;
                }
                c.received.remove(0, taken);
                return;
            }
        }

        void sweep(MonoTime now)
        {
            remove_idle(now);
            if (_connections.length)
                g_app.schedule(now + idle_timeout, &sweep);
        }

        void remove_idle(MonoTime now)
        {
            for (size_t i = 0; i < _connections.length; )
            {
                Stream stream = _connections[i].stream.get;
                if (stream && now - _connections[i].last_activity < idle_timeout)
                {
                    ++i;
                    continue;
                }
                if (stream)
                    stream.destroy();
                _connections.removeSwapLast(i);
            }
        }
    }

    version (http_server)
    {
        enum HTTPMethodSet doh_methods = HTTPMethodSet.GET | HTTPMethodSet.POST;

        void stop_doh()
        {
            if (HTTPServer server = _doh_server.get)
                server.remove_uri_handler(doh_methods, &doh_request);
        }

        // RFC 8484. Whoever can reach the HTTP server may ask.
        int doh_request(ref const HTTPMessage request, ref Stream stream, const(ubyte)[] leftover)
        {
            ubyte[max_udp_reply] decoded = void;
            const(ubyte)[] message = request.content[];
            ushort status = request.content_type[] == dns_message[] ? 200 : 415;
            if (request.method == HTTPMethod.GET)
            {
                const(char)[] text = request.param("dns")[];
                ptrdiff_t n = base64url_decode_length(text) <= decoded.length ? base64url_decode(text, decoded[]) : -1;
                message = decoded[0 .. n < 0 ? 0 : n];
                status = 200;
            }
            if (status == 200 && (message.length < 12 || message.length > max_udp_reply || (message[2] & (DNSFlags.QR >> 8))))
                status = 400;
            if (status != 200)
            {
                HTTPMessage response = create_response(request.http_version, status, StringLit!"text/plain", status_text(status)[]);
                respond(stream, response);
                return 0;
            }
            respond_later(stream);
            Client client;
            client.stream = stream;
            client.http = true;
            client.http_version = request.http_version;
            query(message, client);
            return 0;
        }
    }
}


private:

enum ushort dns_port = 53;
enum ushort dot_port = 853;
enum ushort min_udp_reply = 512;
enum ushort max_udp_reply = 1232; // the most that crosses any IPv6 link in one piece
enum uint edns_dnssec = 0x8000;
enum uint max_ttl = 86_400;
enum size_t max_pending = 64;
version (http_server)
    enum dns_message = StringLit!"application/dns-message";
enum size_t max_connections = 16;
enum Duration idle_timeout = 30.seconds;

BaseInterface subnet_interface(ref const InetAddress a)
{
    if (a.family == AddressFamily.ipv4)
    {
        foreach (configured; Collection!IPAddress().values)
            if (configured.address.contains(a._a.ipv4.addr))
                return configured.iface;
    }
    static if (has!"inet6")
    {
        if (a.family == AddressFamily.ipv6)
            foreach (configured; Collection!IPv6Address().values)
                if (configured.address.contains(a._a.ipv6.addr))
                    return configured.iface;
    }
    return null;
}

size_t without_edns(ubyte[] message, out uint ttl)
{
    DNSReader rd;
    rd.open(message);
    rd.skip_questions();
    ushort additional;
    bool answered = rd.count[DNSSection.answer] != 0;
    ttl = max_ttl;
    while (rd.more())
    {
        DNSRecord rec;
        rd.record(rec);
        if (rec.type == DNSType.OPT)
        {
            // anything after it is optional (RFC 2181), and its compressed names would not survive a move
            message[10 .. 12] = nativeToBigEndian(additional);
            message = message[0 .. rec.name];
            break;
        }
        additional += rec.section == DNSSection.additional;
        uint limit = rec.ttl;
        if (rec.type == DNSType.SOA && rec.length >= 20)
        {
            answered = true; // RFC 2308: the zone says how long the lack of an answer lasts
            uint minimum = message[rec.data + rec.length - 4 .. rec.data + rec.length][0 .. 4].bigEndianToNative!uint;
            limit = minimum < limit ? minimum : limit;
        }
        ttl = limit < ttl ? limit : ttl;
    }
    if (!answered)
        ttl = 0;
    return message.length;
}

void age_records(ubyte[] message, uint age)
{
    DNSReader rd;
    rd.open(message);
    rd.skip_questions();
    while (rd.more())
    {
        DNSRecord rec;
        rd.record(rec);
        message[rec.data - 6 .. rec.data - 2][0 .. 4] = nativeToBigEndian(rec.ttl > age ? rec.ttl - age : 0);
    }
}

unittest
{
    static immutable ubyte[] reply = cast(immutable(ubyte)[])("\x00\x00\x81\x80\x00\x01\x00\x01\x00\x01\x00\x02\x01a\x00\x00\x01\x00\x01" ~
        "\xC0\x0C\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x01" ~
        "\xC0\x0C\x00\x02\x00\x01\x00\x00\x00\x0A\x00\x02\xC0\x0C" ~
        "\xC0\x0C\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x02" ~
        "\x00\x00\x29\x04\xD0\x00\x00\x80\x00\x00\x00");
    static immutable ubyte[] absent = cast(immutable(ubyte)[])("\x00\x00\x81\x83\x00\x01\x00\x00\x00\x01\x00\x00\x01a\x00\x00\x01\x00\x01" ~
        "\x00\x00\x06\x00\x01\x00\x00\x0E\x10\x00\x16\x00\x00\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x1E");

    ubyte[128] b;
    uint ttl;
    b[0 .. reply.length] = reply[];
    size_t n = without_edns(b[0 .. reply.length], ttl);
    assert(n == reply.length - 11 && b[11] == 1 && ttl == 10);
    age_records(b[0 .. n], 15);
    assert(b[28] == 45 && b[42] == 0, "a record past its life reads 0, not a huge number");

    b[0 .. absent.length] = absent[];
    assert(without_edns(b[0 .. absent.length], ttl) == absent.length && ttl == 30);
    b[9] = 0;
    assert(without_edns(b[0 .. 19], ttl) == 19 && ttl == 0, "nothing says how long to believe it");

    b[0 .. reply.length] = reply[];
    b[11] = 3;
    b[reply.length .. reply.length + 16] = reply[19 .. 35];
    DNSReader rd;
    assert(rd.open(b[0 .. reply.length + 16]) && rd.validate() == reply.length + 16);
    n = without_edns(b[0 .. reply.length + 16], ttl);
    assert(n == reply.length - 11 && b[11] == 1 && rd.open(b[0 .. n]) && rd.validate() == n, "optional records after EDNS");
}

version (unittest) version (UseInternalIPStack)
public void test_dns_server()
{
    import urt.system : sleep;
    import protocol.ip : IPProtocol;
    import protocol.ip.route : IPRoute;

    enum IPAddr here = IPAddrLit!"192.0.2.2";
    enum IPAddr upstream = IPAddrLit!"192.0.2.53";
    enum IPAddr host = IPAddrLit!"192.0.2.99";
    static immutable ubyte[] query = cast(immutable(ubyte)[])"\xAB\xCD\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04hOsT\x04test\x00\x00\x01\x00\x01";
    static immutable ubyte[] with_edns = cast(immutable(ubyte)[])"\xAB\xCE\x01\x00\x00\x01\x00\x00\x00\x00\x00\x01\x04host\x04test\x00\x00\x01\x00\x01\x00\x00\x29\x02\x00\x00\x00\x00\x00\x00\x00";
    static immutable ubyte[] answer = cast(immutable(ubyte)[])"\xC0\x0C\x00\x01\x00\x01\x00\x00\x00\x3C\x00\x04\xC0\x00\x02\x50";

    DNSTestLink link = Collection!DNSTestLink().create("dns-server-test");
    IPAddress address = Collection!IPAddress().create("dns-server-test", ObjectFlags.none, NamedArgument("address", IPNetworkAddress(here, 24)), NamedArgument("interface", cast(BaseInterface)link));
    InetAddress[1] servers = [ InetAddress(upstream, 0) ];
    DNSServer server = Collection!DNSServer().create("dns-server-test");
    assert(link && address && server && set_dns_servers(servers[]));
    for (uint i = 0; !server.running; ++i)
    {
        assert(i < 100);
        sleep(10.msecs);
        g_app.process_due(); // the port may still be held by a listener that just closed
        Collection!DNSServer().update_all();
    }

    const(ubyte)[] sent()
    {
        g_app.process_due();
        return link.datagram();
    }
    const(ubyte)[] ask(const(ubyte)[] message, IPAddr from = host)
    {
        link.frame.clear();
        link.send_udp(message, InetAddress(from, 5000), InetAddress(here, dns_port));
        return sent();
    }
    void pump()
    {
        g_app.process_due();
        Collection!Stream().update_all();
    }
    void wait(scope bool delegate() nothrow @nogc done)
    {
        for (uint i = 0; !done(); ++i)
        {
            assert(i < 500);
            sleep(10.msecs);
            pump();
        }
    }
    static bool answered(const(ubyte)[] d, string start)
        => d.length >= 28 + start.length && d[16 .. 24] == [ 192, 0, 2, 99, 0, 53, 0x13, 0x88 ] && d[28 .. 28 + start.length] == cast(const(ubyte)[])start;

    assert(!ask(query, IPAddrLit!"203.0.113.9").length, "a stranger");
    assert(!ask(query[0 .. 8]).length);
    assert(answered(ask(query[0 .. $ - 1]), "\xAB\xCD\x81\x01"));

    assert(ask(query)[16 .. 20] == upstream.b);
    Array!ubyte asked = link.frame;
    assert(!ask(query).length, "a repeat waits for the first");
    link.frame = asked[];
    link.reply(0, answer, upstream);
    assert(answered(sent(), "\xAB\xCD\x81\x80\x00\x01\x00\x01\x00\x00\x00\x00\x04hOsT") && link.frame[$ - 4 .. $] == [ 192, 0, 2, 80 ]);

    // kept, and handed to a client that spells the name differently
    assert(answered(ask(with_edns), "\xAB\xCE\x81\x80\x00\x01\x00\x01\x00\x00\x00\x01\x04host") && link.frame.length == 28 + 27 + 16 + 11);
    server.flush_cache();
    ask(query);
    link.reply(3, null, upstream);
    assert(answered(sent(), "\xAB\xCD\x81\x83"));
    assert(ask(query)[16 .. 20] == upstream.b, "an absence with no lifetime is not kept");
    link.reply(3, null, upstream);

    DNSStatic entry = Collection!DNSStatic().create("dns-server-test", ObjectFlags.none, NamedArgument("hostname", "nas"), NamedArgument("address", InetAddress(IPAddrLit!"192.0.2.7", 0)));
    assert(entry);
    static immutable ubyte[] nas = cast(immutable(ubyte)[])"\xAB\xD0\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03NAS\x03lan\x00\x00\x01\x00\x01";
    static immutable ubyte[] nas6 = cast(immutable(ubyte)[])"\xAB\xD1\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03nas\x00\x00\x1C\x00\x01";
    static immutable ubyte[] typo = cast(immutable(ubyte)[])"\xAB\xD2\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03nsa\x03lan\x00\x00\x01\x00\x01";
    static immutable ubyte[] back = cast(immutable(ubyte)[])"\xAB\xD3\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x017\x012\x010\x03192\x07in-addr\x04arpa\x00\x00\x0C\x00\x01";
    assert(answered(ask(nas), "\xAB\xD0\x85\x80\x00\x01\x00\x01") && link.frame[$ - 4 .. $] == [ 192, 0, 2, 7 ]);
    assert(answered(ask(nas6), "\xAB\xD1\x85\x80\x00\x01\x00\x00"), "the name exists, without an IPv6 address");
    assert(answered(ask(typo), "\xAB\xD2\x85\x83"));
    assert(answered(ask(back), "\xAB\xD3\x85\x80\x00\x01\x00\x01") && link.frame[$ - 9 .. $] == cast(const(ubyte)[])"\x03nas\x03lan\x00");

    // what may leave
    static immutable ubyte[] single = cast(immutable(ubyte)[])"\xAB\xD4\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07printer\x00\x00\x10\x00\x01";
    static immutable ubyte[] top = cast(immutable(ubyte)[])"\xAB\xD5\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03com\x00\x00\x2B\x00\x01";
    static immutable ubyte[] chaos = cast(immutable(ubyte)[])"\xAB\xD6\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03nas\x00\x00\x01\x00\x03";
    static immutable ubyte[] private_zone = cast(immutable(ubyte)[])"\xAB\xD7\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x011\x010\x010\x0210\x07in-addr\x04arpa\x00\x00\x06\x00\x01";
    static immutable ubyte[] opt = cast(immutable(ubyte)[])"\x00\x00\x29\x02\x00\x00\x00\x00\x00\x00\x00";
    assert(answered(ask(single), "\xAB\xD4\x85\x83") && answered(ask(private_zone), "\xAB\xD7\x85\x83"));
    assert(answered(ask(chaos), "\xAB\xD6\x81\x05"));
    assert(!server._pending.length);
    assert(ask(top)[16 .. 20] == upstream.b, "a resolver behind this one checks signatures");
    link.reply(0, null, upstream);
    version (dhcp_server)
    {
        import protocol.dhcp.lease : DHCPLease;

        DHCPLease lease;
        lease = Collection!DHCPLease().create("dns-server-test", ObjectFlags.none, NamedArgument("hostname", "cam"), NamedArgument("address", IPAddrLit!"192.0.2.8"));
        static immutable ubyte[] cam = cast(immutable(ubyte)[])"\xAB\xD8\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03cam\x03lan\x00\x00\x01\x00\x01";
        assert(answered(ask(cam), "\xAB\xD8\x85\x80\x00\x01\x00\x01") && link.frame[$ - 4 .. $] == [ 192, 0, 2, 8 ]);
        lease.destroy();
    }

    ubyte[64] b = void;
    const(ubyte)[] with_records(ubyte answers, ubyte additional, size_t count)
    {
        b[0 .. query.length] = query[];
        b[7] = answers;
        b[11] = additional;
        foreach (i; 0 .. count)
            b[query.length + i * opt.length .. query.length + (i + 1) * opt.length] = opt[];
        return b[0 .. query.length + count * opt.length];
    }
    assert(answered(ask(with_records(0, 2, 2)), "\xAB\xCD\x81\x01"), "EDNS twice");
    assert(answered(ask(with_records(1, 0, 1)), "\xAB\xCD\x81\x01"), "EDNS as an answer");

    // only the chosen interface, when a peer's address also fits the subnet of another
    DNSTestLink other = Collection!DNSTestLink().create("dns-server-test-other");
    IPAddress other_address = Collection!IPAddress().create("dns-server-test-other", ObjectFlags.none, NamedArgument("address", IPNetworkAddress(IPAddrLit!"198.51.100.2", 24)), NamedArgument("interface", cast(BaseInterface)other));
    IPRoute route = Collection!IPRoute().create("dns-server-test", ObjectFlags.none, NamedArgument("destination", IPNetworkAddress(IPAddrLit!"192.0.2.128", 25)), NamedArgument("out-interface", cast(BaseInterface)other));
    enum IPAddr behind = IPAddrLit!"192.0.2.200";
    void restrict(BaseInterface to)
    {
        server.iface = to;
        wait(() { Collection!DNSServer().update_all(); return server.running; });
    }

    version (dhcp_server)
    {
        import protocol.dhcp.message : BootpRequest, DhcpHeader, DhcpMessageType, DhcpOption, DhcpParse, HType_Ethernet;
        import protocol.dhcp.option : DHCPOption;
        import protocol.dhcp.server : DHCPServer;

        DHCPServer dhcp = Collection!DHCPServer().create("dns-server-test", ObjectFlags.none, NamedArgument("interface", cast(BaseInterface)link));
        lease = Collection!DHCPLease().create("dns-server-test-dhcp", ObjectFlags.none, NamedArgument("mac", DNSTestLink.peer), NamedArgument("address", IPAddrLit!"192.0.2.9"));
        wait(() { Collection!DHCPServer().update_all(); return dhcp.running; });

        // the DNS servers and domain a client is told to use
        const(char)[] offered(out IPAddr[2] servers)
        {
            static immutable ubyte[4] kind = [ DhcpOption.message_type, 1, DhcpMessageType.discover, DhcpOption.end ];
            ubyte[DhcpHeader.sizeof + 4] discover = 0;
            auto header = cast(DhcpHeader*)discover.ptr;
            header.op = BootpRequest;
            header.htype = HType_Ethernet;
            header.hlen = 6;
            header.chaddr[0 .. 6] = DNSTestLink.peer.b[];
            header.magic = [ 0x63, 0x82, 0x53, 0x63 ];
            discover[$ - 4 .. $] = kind[];
            link.frame.clear();
            link.send_udp(discover[], InetAddress(IPAddr.any, 68), InetAddress(IPAddr.broadcast, 67));
            assert(link.frame.length > 28 + DhcpHeader.sizeof);
            DhcpParse options = DhcpParse(link.frame[28 + DhcpHeader.sizeof .. $]);
            const(ubyte)[] suffix;
            options.dns_servers(servers);
            options.find(DhcpOption.domain, suffix);
            return cast(const(char)[])suffix;
        }
        IPAddr[2] told;
        assert(offered(told) == "lan" && told[0] == here);
        restrict(other);
        assert(!offered(told) && told[0] == IPAddr.any, "it only answers another interface");
        restrict(null);

        static DHCPOption option(const(char)[] name, ubyte code, const(char)[] value)
            => Collection!DHCPOption().create(name, ObjectFlags.none, NamedArgument("code", code), NamedArgument("value-type", "string"), NamedArgument("value", value));
        DHCPOption domain = option("dns-server-test-domain", DhcpOption.domain, "home.test");
        dhcp.options = domain;
        assert(offered(told) == "home.test" && told[0] == here);
        DHCPOption chosen = Collection!DHCPOption().create("dns-server-test-dns", ObjectFlags.none, NamedArgument("code", ubyte(DhcpOption.dns)), NamedArgument("value", "192.0.2.20"));
        dhcp.options = chosen;
        assert(!offered(told) && told == [ IPAddrLit!"192.0.2.20", IPAddr.any ]);
        char[143] filler = 'x';
        DHCPOption[2] full = [ option("dns-server-test-a", 224, filler[]), option("dns-server-test-b", 225, filler[]) ];
        dhcp.options = full[];
        assert(!offered(told) && told[0] == IPAddr.any, "a full reply goes out without the defaults");
        const(ubyte)[] last;
        assert(DhcpParse(link.frame[28 + DhcpHeader.sizeof .. $]).find(225, last) && last.length == filler.length);
        dhcp.options = null;
        foreach (o; [ domain, chosen, full[0], full[1] ])
            o.destroy();
        dhcp.destroy();
        lease.destroy();
    }
    version (ipv6_ra)
    {
        import protocol.ip.ra : RAService;

        enum IPv6Addr link_local = IPv6AddrLit!"fe80::2";
        IPv6Address router = Collection!IPv6Address().create("dns-server-test-ra", ObjectFlags.none, NamedArgument("address", IPv6NetworkAddress(link_local, 64)), NamedArgument("interface", cast(BaseInterface)link));
        enum size_t without_dns = 40 + 16 + 8 + 32;
        static immutable ubyte[8] offer = [ 25, 3, 0, 0, 0, 0, 1200 >> 8, 1200 & 0xFF ], farewell = [ 25, 3, 0, 0, 0, 0, 0, 0 ];
        enum IPv6Addr set_by_hand = IPv6AddrLit!"2001:db8::53";
        static immutable ubyte[16] by_hand = [ 0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x53 ];

        RAService advertise(const(IPv6Addr)[] dns)
        {
            link.router_advert.clear();
            RAService ra = Collection!RAService().create("dns-server-test", ObjectFlags.none, NamedArgument("interface", cast(BaseInterface)link), NamedArgument("prefix", IPv6NetworkAddress(IPv6AddrLit!"2001:db8:2::", 64)));
            if (dns.length)
                ra.dns = dns[0];
            wait(() { Collection!RAService().update_all(); return link.router_advert.length != 0; });
            assert(link.router_advert.length == without_dns + 24 && link.router_advert[without_dns .. without_dns + 8] == offer[]);
            return ra;
        }
        RAService ra = advertise(null);
        assert(link.router_advert[$ - 16 .. $] == link.router_advert[8 .. 24]);
        ra.dns = set_by_hand;
        link.router_advert.clear();
        link.refused = 0;
        link.refusing = true;
        ra.solicited();
        wait(() => link.refused != 0);
        link.refusing = false;
        ra.solicited();
        wait(() => link.router_advert.length != 0);
        const(ubyte)[] both = link.router_advert[without_dns .. $];
        assert(both.length == 48 && both[0 .. 8] == offer[] && both[8 .. 24] == by_hand[]);
        assert(both[24 .. 32] == farewell[] && both[32 .. 48] == link.router_advert[8 .. 24], "withdrawn again, as the link refused the first try");
        ra.dns = null;
        restrict(other);
        link.router_advert.clear();
        link.refused = 0;
        link.refusing = true;
        ra.destroy();
        wait(() { Collection!RAService().update_all(); return link.refused != 0; });
        link.refusing = false;
        wait(() { Collection!RAService().update_all(); return link.router_advert.length != 0; });
        assert(link.router_advert.length == without_dns + 24 && link.router_advert[without_dns .. without_dns + 8] == farewell[]);
        assert(link.router_advert[$ - 16 .. $] == by_hand[], "what clients were given, though it is no longer offered");
        restrict(null);
        static immutable IPv6Addr[1] mine = [ set_by_hand ];
        ra = advertise(mine[]);
        assert(link.router_advert[$ - 16 .. $] == by_hand[]);
        link.plug(false); // with the link up, a farewell would keep it for seconds
        ra.destroy();
        Collection!RAService().update_all();
        link.plug(true);
        router.destroy();
    }
    restrict(link);

    size_t accepted(DNSTestLink on, DNSTestLink back, IPAddr from)
    {
        back.frame.clear();
        InetAddress source = InetAddress(from, 5001), to = InetAddress(here, dns_port);
        ubyte[20] segment = [ 5001 >> 8, 5001 & 0xFF, 0, dns_port, 0, 0, 0, 1, 0, 0, 0, 0, 0x50, 0x02, 0x10, 0, 0, 0, 0, 0 ];
        on.send_ip(IPProtocol.tcp, segment[], source, to);
        pump();
        const(ubyte)[] greeting = back.datagram();
        assert(greeting.length >= 40 && greeting[9] == IPProtocol.tcp && greeting[33] == 0x12);
        segment[7] = 2;
        segment[8 .. 12] = nativeToBigEndian(greeting[24 .. 28][0 .. 4].bigEndianToNative!uint + 1);
        segment[13] = 0x10;
        on.send_ip(IPProtocol.tcp, segment[], source, to);
        pump();
        size_t n = server._connections.length;
        segment[13] = 0x04;
        on.send_ip(IPProtocol.tcp, segment[], source, to);
        pump();
        return n;
    }
    assert(accepted(link, link, host) == 1);
    wait(() { server.remove_idle(getTime()); return !server._connections.length; });
    assert(accepted(link, other, behind) == 1, "replies may leave by another interface");
    wait(() { server.remove_idle(getTime()); return !server._connections.length; });
    assert(accepted(other, other, behind) == 0);
    assert(accepted(other, link, host) == 0, "replies that leave by the chosen interface don't count");
    server.flush_cache();
    other.send_udp(query, InetAddress(behind, 5000), InetAddress(here, dns_port));
    assert(!server._pending.length);
    ask(query);
    assert(server._pending.length == 1);
    server.cancel(server._pending[0]);
    static if (has!"inet6")
    {
        enum IPv6Addr here6 = IPv6Addr(0x2001, 0xdb8, 1, 0, 0, 0, 0, 2);
        InetAddress host6 = InetAddress(IPv6Addr(0x2001, 0xdb8, 1, 0, 0, 0, 0, 9), 5000);
        IPv6Address address6 = Collection!IPv6Address().create("dns-server-test", ObjectFlags.none, NamedArgument("address", IPv6NetworkAddress(here6, 64)), NamedArgument("interface", cast(BaseInterface)link));
        other.send_udp(query, host6, InetAddress(here6, dns_port));
        assert(!server._pending.length);
        link.send_udp(query, host6, InetAddress(here6, dns_port));
        assert(server._pending.length == 1);
        server.cancel(server._pending[0]);
        address6.destroy();
    }
    restrict(null);
    route.destroy();
    other_address.destroy();
    other.destroy();

    // a client that leaves takes its question with it
    TCPStream client = Collection!TCPStream().create("dns-server-test-left", ObjectFlags.none, NamedArgument("remote", InetAddress(here, dns_port)));
    wait(() => client.running);
    static immutable ubyte[2] prefix = [ 0, query.length ];
    client.send_bytes(prefix[], query[]);
    wait(() => server._pending.length == 1);
    client.destroy();
    wait(() => server._pending.length == 0);

    client = Collection!TCPStream().create("dns-server-test-shut", ObjectFlags.none, NamedArgument("remote", InetAddress(here, dns_port)));
    wait(() => client.running);
    client.send_bytes(prefix[], query[]);
    wait(() => server._pending.length == 1);
    restrict(link);
    assert(!server._connections.length && !server._pending.length, "a new interface setting closes the connections made under the old one");
    client.destroy();
    restrict(null);

    // over TCP from this device, in pieces, to an upstream whose UDP reply is always cut short
    static struct Upstream
    {
    nothrow @nogc:
        Array!ubyte received;

        void udp(UDPEndpoint* endpoint, const(void)[] data, ref UDPReceiveInfo info)
        {
            ubyte[64] b = void;
            b[0 .. data.length] = cast(const(ubyte)[])data;
            b[2] = 0x83;
            endpoint.sendto(b[0 .. data.length], info.source);
        }

        void accept(Stream stream, ref const InetAddress, void*)
        {
            stream.rx_handler(&tcp);
        }

        void tcp(Stream stream, const(void)[] data, MonoTime)
        {
            received ~= cast(const(ubyte)[])data;
            if (received.length < 2 || received.length < 2 + received[1])
                return;
            ubyte[2 + 27 + 100 * 16] b = void;
            b[0 .. 2] = nativeToBigEndian(cast(ushort)(b.length - 2));
            b[2 .. 29] = received[][2 .. 29];
            b[4 .. 14] = cast(const(ubyte)[])"\x81\x80\x00\x01\x00\x64\x00\x00\x00\x00";
            foreach (i; 0 .. 100)
                b[29 + i * 16 .. 45 + i * 16] = answer[];
            stream.send_bytes(b[]);
            received.clear();
        }

        void reply(Stream, const(void)[] data, MonoTime)
        {
            received ~= cast(const(ubyte)[])data;
        }
    }
    Upstream far, near;
    version (http_server)
        HTTPServer web;
    InetAddress far_address = InetAddress(here, 5300);
    UDPEndpoint* far_udp = udp_open(&far_address, null, &far.udp);
    TCPServer far_tcp = Collection!TCPServer().create("dns-server-test-far", ObjectFlags.none, NamedArgument("port", ushort(5300)));
    far_tcp.set_connection_callback(&far.accept, null);
    servers[0] = far_address;
    set_dns_servers(servers[]);
    client = Collection!TCPStream().create("dns-server-test-near", ObjectFlags.none, NamedArgument("remote", InetAddress(here, dns_port)));
    client.rx_handler(&near.reply);

    wait(() => client.running);
    server.flush_cache();
    static immutable ubyte[2] nas_prefix = [ 0, nas.length ];
    client.send_bytes(prefix[], query[0 .. 9]);
    client.send_bytes(query[9 .. $], nas_prefix[], nas[]);
    wait(() => near.received.length >= 2 + 27 + 1600 + 2 + 41);
    assert(near.received[][0 .. 2 + 8] == cast(const(ubyte)[])"\x00\x29\xAB\xD0\x85\x80\x00\x01\x00\x01", "the local name comes first");
    client.destroy();

    version (http_server)
    {
        web = Collection!HTTPServer().create("dns-server-test", ObjectFlags.none, NamedArgument("port", ushort(8053)));
        server.doh_server = web;
        String[2] protocols = [ StringLit!"dns", StringLit!"doh" ];
        server.protocols = protocols[];
        wait(() { Collection!HTTPServer().update_all(); Collection!DNSServer().update_all(); return web.running && server.running; });
        client = Collection!TCPStream().create("dns-server-test-web", ObjectFlags.none, NamedArgument("remote", InetAddress(here, 8053)));
        client.rx_handler(&near.reply);
        wait(() => client.running);

        bool got(string status, size_t length)
        {
            import urt.string : findFirst;

            const(char)[] text = cast(const(char)[])near.received[];
            size_t body_ = text.findFirst("\r\n\r\n");
            return body_ < text.length && text.length == body_ + 4 + length && text.findFirst(status) < body_;
        }
        near.received.clear();
        client.send_bytes("GET /dns-query?dns=q9ABAAABAAAAAAAAA05BUwNsYW4AAAEAAQ HTTP/1.1\r\nHost: x\r\n\r\n");
        wait(() => got(" 200 ", nas.length + 16));
        assert(near.received[$ - 4 .. $] == [ 192, 0, 2, 7 ]);
        near.received.clear();
        client.send_bytes("POST /dns-query HTTP/1.1\r\nHost: x\r\nContent-Type: application/dns-message\r\nContent-Length: 27\r\n\r\n", query[]);
        wait(() => got(" 200 ", 27 + 1600));
        near.received.clear();
        client.send_bytes("GET /dns-query?dns=q9AB HTTP/1.1\r\nHost: x\r\n\r\n");
        wait(() => got(" 400 ", 11));
        client.destroy();

        servers[0] = InetAddress(upstream, 0);
        set_dns_servers(servers[]);
        server.flush_cache();
        client = Collection!TCPStream().create("dns-server-test-left-web", ObjectFlags.none, NamedArgument("remote", InetAddress(here, 8053)));
        wait(() => client.running);
        client.send_bytes("POST /dns-query HTTP/1.1\r\nHost: x\r\nContent-Type: application/dns-message\r\nContent-Length: 27\r\n\r\n", query[]);
        wait(() => server._pending.length == 1);
        client.destroy();
        wait(() { Collection!HTTPServer().update_all(); return server._pending.length == 0; });
    }
    far_tcp.destroy();
    far_udp.close();
    entry.destroy();

    // the server goes with a question outstanding from each kind of client
    servers[0] = InetAddress(upstream, 0);
    set_dns_servers(servers[]);
    server.flush_cache();
    client = Collection!TCPStream().create("dns-server-test-last", ObjectFlags.none, NamedArgument("remote", InetAddress(here, dns_port)));
    wait(() => client.running);
    client.send_bytes(prefix[], query[]);
    ask(query);
    wait(() => server._pending.length == 2);
    version (http_server)
    {
        TCPStream asking = Collection!TCPStream().create("dns-server-test-last-web", ObjectFlags.none, NamedArgument("remote", InetAddress(here, 8053)));
        wait(() => asking.running);
        asking.send_bytes("POST /dns-query HTTP/1.1\r\nHost: x\r\nContent-Type: application/dns-message\r\nContent-Length: 27\r\n\r\n", query[]);
        wait(() => server._pending.length == 3);
    }
    assert(sent()[16 .. 20] == upstream.b);
    server.destroy();
    assert(!server._pending.length);
    link.reply(0, answer, upstream);
    pump();
    assert(link.frame[16 .. 20] == upstream.b, "nothing goes to the client");
    client.destroy();
    version (http_server)
    {
        asking.destroy();
        web.destroy();
        Collection!HTTPServer().update_all();
    }
    Collection!DNSServer().update_all();
    address.destroy();
    link.destroy();
    set_dns_servers(null);
}
