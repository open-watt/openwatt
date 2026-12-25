module protocol.ip.tcp_stream;

version (ip_stack):

import urt.array;
import urt.conv;
import urt.io;
import urt.log;
import urt.mem;
import urt.mem.page;
import urt.meta.nullable;
import urt.socket;
import urt.string;
import urt.string.format;
import urt.time;
import urt.variant : Variant;

import manager.base;
import manager.collection;
import manager.console;

import protocol.ip;

// The in-tree stack has no system resolver to call.
version (UseInternalIPStack) version (dns_client) version = OwnResolver;
version (OwnResolver)
{
    import protocol.dns.client;
    import protocol.ip.client : parse_host_port;
}

import router.iface : BaseInterface;
public import router.stream;

//version = DebugTCPStream;       // TCPStream write/queue/drain activity

nothrow @nogc:


final class TCPStream : Stream
{
    alias Properties = AliasSeq!(Prop!("remote", remote),
                                 Prop!("remote_address", remote_address),
                                 Prop!("port", port),
                                 Prop!("keepalive", keepalive));
nothrow @nogc:

    ~this() {}

    enum type_name = "tcp";
    enum path = "/stream/tcp-client";

    this(CID id, ObjectFlags flags = ObjectFlags.none, StreamOptions options = StreamOptions.none)
    {
        super(collection_type_info!TCPStream, id, flags, options);
    }

    // Properties...
    Variant remote() const
    {
        if (!_host.empty)
            return Variant(_host[]);
        if (_remote.family != AddressFamily.unknown && _remote.family != AddressFamily.unspecified)
        {
            InetAddress a = _remote;
            return Variant(a);
        }
        return Variant();
    }
    void remote(InetAddress value)
    {
        // apply explicit port if assigned
        if (_port != 0)
            update_port(value, _port);

        _host = null;
        if (value == _remote)
            return;
        _remote = value;
        mark_set!(typeof(this), [ "remote", "remote_address" ])();

        restart();
    }
    StringResult remote(String value)
    {
        if (value.empty)
            return StringResult("remote cannot be empty");
        if (value == _host)
            return StringResult();

        _host = value.move;
        _remote = InetAddress();
        mark_set!(typeof(this), [ "remote", "remote_address" ])();

        restart();
        return StringResult();
    }

    InetAddress remote_address() const pure
        => _remote;

    ushort port() const pure
        => _port;
    void port(WellKnownPort value)
        => port(cast(ushort)value);
    void port(ushort value)
    {
        if (_port == value)
            return;

        _port = value;
        mark_set!(typeof(this), "port")();
        if ((_remote.family == AddressFamily.ipv4 && _remote._a.ipv4.port == value) ||
            (_remote.family == AddressFamily.ipv6 && _remote._a.ipv6.port == value))
            return;
        update_port(_remote, _port);
        mark_set!(typeof(this), "remote_address")();

        restart();
    }

    bool keepalive() const pure
        => _keep_enable;
    void keepalive(bool value)
    {
        mark_set!(typeof(this), "keepalive")();
        if (_keep_enable == value)
            return;
        enable_keep_alive(value);
    }


    // API...

    final inout(BaseInterface) ingress_iface() inout pure
        => _conn ? _conn.ingress_iface : null;

    // a TCP connection has no rate of its own; the first hop bounds it, so report the egress link
    final override ulong tx_link_speed() const
    {
        const(BaseInterface) egress = _conn ? _conn.egress_iface : null;
        return egress ? egress.tx_link_speed : 0;
    }
    final override ulong rx_link_speed() const
    {
        const(BaseInterface) egress = _conn ? _conn.egress_iface : null;
        return egress ? egress.rx_link_speed : 0;
    }

    final override bool validate() const pure
    {
        if (_remote != InetAddress())
        {
            if (!_host.empty)
                return false;
            if ((_remote.family == AddressFamily.ipv4 && _remote._a.ipv4.port != 0) ||
                (_remote.family == AddressFamily.ipv6 && _remote._a.ipv6.port != 0))
                return true;
        }
        else if (_host.empty)
            return false;
        return true;
    }

    final override CompletionStatus startup()
    {
        // a reverse-connect socket will be handled by a companion TCPServer
        // TODO...
        if (_options & StreamOptions.reverse_connect)
        {
            assert(false);
            return CompletionStatus.continue_;
        }

        if (_remote == InetAddress())
        {
            assert(_host, "No remote set for TCP stream!");

            version (OwnResolver)
            {
                SysTime now = getSysTime();
                if (_resolve || now < _last_retry + seconds(5))
                    return CompletionStatus.continue_;
                _last_retry = now;
                ushort port;
                _resolve = dns_resolve(parse_host_port(_host[], port), AddressFamily.ipv4, &on_resolved);
                return CompletionStatus.continue_;
            }
            else
            {
                AddressInfo addr_info;
                addr_info.family = AddressFamily.ipv4;
                addr_info.sock_type = SocketType.stream;
                addr_info.protocol = Protocol.tcp;
                AddressInfoResolver results;
                get_address_info(_host[], _port ? _port.tstring : null, &addr_info, results);
                if (!results.next_address(addr_info))
                    return CompletionStatus.continue_;
                _remote = addr_info.address;

                // apply explicit port if assigned
                if (_port != 0)
                    update_port(_remote, _port);
                mark_set!(typeof(this), "remote_address")();
            }
        }

        // initiate the connection; completion arrives asynchronously via on_event
        if (_conn is null)
        {
            // we don't want to spam connection attempts...
            SysTime now = getSysTime();
            if (now < _last_retry + seconds(5))
                return CompletionStatus.continue_;
            _last_retry = now;

            _conn = tcp_connect(_remote, rx_handler ? &on_data : null, &on_event);
            if (_conn is null)
                return CompletionStatus.continue_;     // no route / refused outright; retry later
            tx_handler_changed();
            if (_keep_enable)
                _conn.enable_keepalive(_keep_enable, _keep_idle, _keep_interval, _keep_count);
        }

        return CompletionStatus.continue_;
    }

    final override CompletionStatus shutdown()
    {
        version (OwnResolver)
        {
            if (_resolve)
                dns_cancel(_resolve);
            _resolve = null;
        }
        if (_host)
        {
            _remote = InetAddress();
            mark_set!(typeof(this), "remote_address")();
        }
        close_conn();
        return CompletionStatus.complete;
    }

    // programmatic tuning by owners (modbus etc); only the property setter marks user config
    final void enable_keep_alive(bool enable, Duration keep_idle = seconds(10), Duration keep_interval = seconds(1), int keep_count = 10)
    {
        _keep_enable = enable;
        _keep_idle = keep_idle;
        _keep_interval = keep_interval;
        _keep_count = keep_count;
        if (_conn)
            _conn.enable_keepalive(enable, keep_idle, keep_interval, keep_count);
    }

    override size_t tx_request() const
        => _conn ? _conn.tx_request : 0;


protected:

    override void queue_tx_page(Page* frame)
    {
        while (frame)
        {
            Page* next = frame.next;
            sent(frame.data);
            if (!_conn || !_conn.send_page(frame))
                return free_tx_chain(frame);
            frame = next;
        }
    }

    // the connection reads only while this stream has a consumer
    override void rx_handler_changed()
    {
        if (_conn)
            _conn.recv_handler(rx_handler ? &on_data : null);
    }

    override void tx_handler_changed()
    {
        if (!_conn)
            return;
        if (tx_source)
            _conn.tx_handler(&provide_tx_page);
        else
            _conn.release_tx_handler(&provide_tx_page);
    }

private:
    TCPConnection* _conn;
    InetAddress _remote;
    ushort _port;
    SysTime _last_retry;
    String _host;
    version (OwnResolver)
        DNSRequest* _resolve;

    bool _keep_enable = false;
    int _keep_count = 10;
    Duration _keep_idle;
    Duration _keep_interval;

    version (OwnResolver)
    void on_resolved(const(InetAddress)[] addresses)
    {
        _resolve = null;
        if (!addresses.length)
        {
            log.warning("no address found for ", _host);
            return;
        }
        ushort port = _port;
        if (!port)
            parse_host_port(_host[], port);
        _remote = addresses[0];
        update_port(_remote, port);
        mark_set!(typeof(this), "remote_address")();
        _last_retry = SysTime(); // startup connects on its next pass
    }

    Page* provide_tx_page(ref const TxRequest req, out TxStatus status)
    {
        Page* page = request_tx_page(req, status);
        if (!page)
            return null;
        sent(page.data);
        return page;
    }

    void on_data(TCPConnection* conn, const(void)[] data, MonoTime rx_time)
    {
        incoming(data, rx_time);
    }

    void on_event(TCPConnection* conn, IPEvent event)
    {
        if (event == IPEvent.connected)
        {
            if (_state == State.starting)
                set_state(State.running);
            return;
        }
        log.debug_(event == IPEvent.closed ? "closed by peer" : "connection error");
        // a failed connect retries after startup's backoff; the connection is closed outside its own callback
        if (running)
            fail_line();
        else
            restart_deferred();
    }

    void close_conn()
    {
        if (_conn)
        {
            _conn.release_tx_handler(&provide_tx_page);
            _conn.close();
            _conn = null;
        }
    }

    bool update_port(ref InetAddress addr, ushort port)
    {
        if (addr.family == AddressFamily.ipv4)
        {
            addr._a.ipv4.port = port;
            return true;
        }
        else if (addr.family == AddressFamily.ipv6)
        {
            addr._a.ipv6.port = port;
            return true;
        }
        return false;
    }
}

enum ServerOptions
{
    None = 0,
    JustOne = 1 << 0, // Only accept one connection then terminate the server
}

class TCPServer : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("port", port));

nothrow @nogc:

    ~this() {}

    enum type_name = "tcp-server";
    enum path = "/stream/tcp-server";
    enum collection_id = CollectionType.tcp_server;

    alias NewConnection = void delegate(Stream client, ref const InetAddress remote, void* user_data) nothrow @nogc;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!TCPServer, id, flags);
    }

    // Properties
    final ushort port() const pure
        => _port;
    final void port(ushort value)
    {
        if (_port == value)
            return;
        _port = value;
        mark_set!(typeof(this), "port")();
        restart();
    }

    // API...

    final void set_connection_callback(NewConnection callback, void* user_data)
    {
        _connection_callback = callback;
        _user_data = user_data;
    }

    override bool validate() const pure
        => _port != 0;

    override CompletionStatus startup()
    {
        assert(_listener is null);
        _listener = tcp_listen(_port, &on_accept);
        if (_listener is null)
        {
            debug log.error("failed to listen on port ", _port);
            return CompletionStatus.error;
        }
        debug log.info("listening on port ", _port);
        return CompletionStatus.complete;
    }

    final override CompletionStatus shutdown()
    {
        if (_listener)
        {
            _listener.close();
            _listener = null;
        }
        return CompletionStatus.complete;
    }

protected:
//    ServerOptions _options;
    ushort _port;
    NewConnection _connection_callback;
    void* _user_data;
    TCPListener* _listener;

    this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags)
    {
        super(type_info, id, flags);
    }

    final void on_accept(TCPListener* listener, TCPConnection* conn, MonoTime)
    {
        if (conn is null)
        {
            restart();
            return;
        }
        if (_connection_callback)
        {
            const InetAddress remote = conn.remote();
            Stream stream = create_stream(conn);
            if (stream)
                _connection_callback(stream, remote, _user_data);
        }
        else
            conn.close();
    }

    Stream create_stream(TCPConnection* conn)
    {
        // prevent duplicate stream names...
        const(char)[] new_name = Collection!Stream().generate_name(name[]);

        TCPStream stream = Collection!TCPStream().alloc(new_name, cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary));

        // adopt the accepted connection and bypass the startup/connect process
        stream._conn = conn;
        stream._remote = conn.remote();
        conn.event_handler(&stream.on_event);
        stream.rx_handler_changed();
        stream.set_state(State.running);
        Collection!TCPStream().add(stream);
        return stream;
    }
}
