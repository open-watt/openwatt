module protocol.esphome.client;

version (esphome):

import urt.array;
import urt.conv;
import urt.inet;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.mem.pagepool;
import urt.result;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.base;
import manager.collection;
import manager.system : hostname;

import protocol.esphome;

import tools.protobuf;

import router.stream;
import protocol.ip.tcp_stream;

//version = DebugESPHomeClient;

nothrow @nogc:


alias ESPHomeMessageHandler = void delegate(uint msg_type, const(ubyte)[] payload);


final class ESPHomeClient : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("remote", remote),
                                 Prop!("port", port),
                                 Prop!("server_name", server_name),
                                 Prop!("server_info", server_info));
nothrow @nogc:

    ~this() {}

    enum type_name = "esphome";
    enum path = "/protocol/esphome/client";
    enum collection_id = CollectionType.esphome;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ESPHomeClient, id, flags);
    }

    // Properties...
    ref const(String) remote() const pure
        => _host;
    void remote(InetAddress value)
    {
        // apply explicit port if assigned
        if (_port != 0)
            update_port(value, _port);

        _host = null;
        if (value == _remote)
            return;
        _remote = value;
        mark_set!(typeof(this), "remote")();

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
        mark_set!(typeof(this), "remote")();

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

        restart();
    }

    const(char)[] server_name() const pure
        => _server_name[];

    const(char)[] server_info() const pure
        => _server_info[];

    // API...

    // alias the base functions into this scope to merge the overload sets
    alias subscribe = typeof(super).subscribe;
    alias unsubscribe = typeof(super).unsubscribe;

    void subscribe(ESPHomeMessageHandler handler)
    {
        assert(!_subscribers[].contains(handler), "Already registered");
        _subscribers ~= handler;
    }

    void unsubscribe(ESPHomeMessageHandler handler)
    {
        size_t i = _subscribers[].findFirst(handler);
        if (i == _subscribers.length)
            return;
        _subscribers.remove(i);
        if (i < _next_subscriber)
            --_next_subscriber;
    }

    ptrdiff_t send_message(Msg)(auto ref const Msg msg)
    {
        assert(is(typeof(Msg.id)), "Msg must have an `id` option member");

        size_t len = buffer_len(msg);
        size_t head = 1 + varint_len(len) + varint_len(Msg.id);
        Page* page = page_alloc(head + len);
        if (!page)
            return -1;
        ubyte[] frame = cast(ubyte[])page.data;
        frame[0] = 0;
        size_t id_at = 1 + put_varint(frame[1 .. $], len);
        put_varint(frame[id_at .. $], Msg.id);
        if (proto_serialise(frame[head .. $], msg) != len)
        {
            page_free(page);
            return -1;
        }
        return _stream.send(page) ? frame.length : -1;
    }

    void terminate()
    {
        if (_state < 2)
            send_message(DisconnectRequest());
        if (_state == 3)
            restart();
    }

protected:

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

    override CompletionStatus startup()
    {
        if (!_stream)
        {
            // TODO: if _host and _port, then we need to stick the port on the end of the host string... (truncate if there's one already there!)

            const(char)[] new_name = Collection!Stream().generate_name(name[]);
            _stream = Collection!TCPStream().create(new_name, ObjectFlags.dynamic, NamedArgument("remote", _host ? Variant(_host) : Variant(_remote)), NamedArgument("port", Variant(_port)));
            version (DebugESPHomeClient)
                writeDebug("esphome - created tcp stream with name: ", new_name);
            if (!_stream)
                return CompletionStatus.error;
            _stream.subscribe(&stream_state_handler);
            _stream.rx_handler(&stream_rx);
        }
        if (_stream.running)
        {
            if (_state == 0 && !send_hello())
                return CompletionStatus.error;
            if (_state == 2)
                return CompletionStatus.complete;
        }
        return CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        version (DebugESPHomeClient)
            writeDebug("esphome - client shutdown: ", name[]);

        _major = _minor = 0;
        _server_info = null;
        _server_name = null;
        mark_set!(typeof(this), [ "server_name", "server_info" ])();
        _state = 0;
        end_receive();

        if (_stream)
        {
            _stream.unsubscribe(&stream_state_handler);
            _stream.destroy();
            _stream = null;
        }
        return CompletionStatus.complete;
    }

    override void update()
    {
        if (!_stream || !_stream.running)
        {
            restart();
            return;
        }

        MonoTime now = getTime();

        if (now - last_contact_time > 1.seconds)
            send_message(PingRequest());
    }

package:

    const(char)[] get_address() const
    {
        import urt.mem.temp : tstring;
        InetAddress endpoint = _stream ? _stream.remote_address : _remote;
        if (endpoint.family == AddressFamily.ipv4)
            return endpoint._a.ipv4.addr.tstring;
        if (endpoint.family == AddressFamily.ipv6)
            return endpoint._a.ipv6.addr.tstring;
        return _host[];
    }

    unittest
    {
        ESPHomeClient client = alloc!ESPHomeClient(CID(1));
        scope(exit) free(client);
        TCPStream wire = alloc!TCPStream(CID(2), ObjectFlags.disabled);
        scope(exit) free(wire);

        client._host = StringLit!"test.invalid";
        assert(client.get_address() == "test.invalid");
        client._stream = wire;
        assert(client.get_address() == "test.invalid");

        InetAddress resolved = InetAddress(IPAddr(192, 0, 2, 1), 6053);
        wire.remote(resolved);
        assert(client.get_address() == "192.0.2.1");

        client._stream = null;
        client.remote(resolved);
        assert(client.get_address() == "192.0.2.1");
    }

private:
    enum size_t max_header = 11;            // the preamble and two 32-bit varints
    enum size_t max_payload = 32 * 1024;

    Page* _partial;             // a message still arriving
    ushort _partial_held;
    ushort _partial_length;     // zero until its header is complete
    ubyte _connection;          // changes whenever receive ends, so a dispatch can tell

    TCPStream _stream;

    Array!ESPHomeMessageHandler _subscribers;
    size_t _next_subscriber;    // held here so a handler can unsubscribe itself or any other

    String _host;
    InetAddress _remote;
    ushort _port = 6053;

    ubyte _state = 0;

    uint _major, _minor;
    String _server_info;
    String _server_name;

    MonoTime last_contact_time;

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

    void stream_rx(Stream wire, const(void)[] data, MonoTime)
    {
        const(ubyte)[] input = cast(const(ubyte)[])data;
        while (input.length)
        {
            uint msg_type;
            size_t header;
            if (!_partial)
            {
                ptrdiff_t length = message_length(input, msg_type, header);
                if (length > 0 && length <= input.length)
                {
                    if (!deliver(wire, msg_type, input[header .. length]))
                        return;
                    input = input[length .. $];
                    continue;
                }
                if (length < 0 || !hold(length))
                    return reject_input(wire);
            }

            // an incomplete header is taken a byte at a time, so nothing past it is held
            size_t take = _partial_length ? _partial_length - _partial_held : 1;
            if (take > input.length)
                take = input.length;
            ubyte[] held = cast(ubyte[])_partial.data;
            held[_partial_held .. _partial_held + take] = input[0 .. take];
            _partial_held += cast(ushort)take;
            input = input[take .. $];

            if (_partial_length && _partial_held < _partial_length)
                return;
            ptrdiff_t length = message_length(held[0 .. _partial_held], msg_type, header);
            if (length < 0 || (length > 0 && !hold(length)))
                return reject_input(wire);
            if (!length || _partial_held < length)
                continue;

            Page* page = _partial;
            _partial = null;
            bool more = deliver(wire, msg_type, (cast(const(ubyte)[])page.data)[header .. length]);
            page_free(page);
            if (!more)
                return;
        }
    }

    // returns the whole message's length, zero while its header is incomplete, or negative when it is malformed or too long
    static ptrdiff_t message_length(const(ubyte)[] data, out uint msg_type, out size_t header)
    {
        if (data[0] != 0)
            return -1;
        ulong payload, id;
        ptrdiff_t taken = get_varint(data[1 .. $], payload, 32);
        if (taken <= 0)
            return taken;
        header = 1 + taken;
        taken = get_varint(data[header .. $], id, 32);
        if (taken <= 0)
            return taken;
        if (payload > max_payload)
            return -1;
        header += taken;
        msg_type = cast(uint)id;
        return header + cast(size_t)payload;
    }

    // makes room for a message of this length, or for a header while the length is zero
    bool hold(size_t length)
    {
        if (!_partial || length > _partial.length)
        {
            Page* page = receive_page(length ? length : max_header);
            if (!page)
                return false;
            if (_partial)
            {
                page.data[0 .. _partial_held] = _partial.data[0 .. _partial_held];
                page_free(_partial);
            }
            else
                _partial_held = 0;
            _partial = page;
        }
        _partial_length = cast(ushort)length;
        return true;
    }

    void end_receive()
    {
        if (_partial)
            page_free(_partial);
        _partial = null;
        ++_connection;
    }

    // false once the connection the message came from is gone
    bool deliver(Stream wire, uint msg_type, const(ubyte)[] payload)
    {
        ubyte connection = _connection;
        if (!incoming_frame(msg_type, payload))
            reject_input(wire);
        return _connection == connection;
    }

    void reject_input(Stream wire)
    {
        end_receive();
        wire.release_rx_handler(&stream_rx);
        restart_deferred();
    }

    bool incoming_frame(uint msg_type, const(ubyte)[] frame)
    {
        last_contact_time = getTime();

        switch (msg_type)
        {
            case HelloRequest.id:
                // why did we receive a hello from the server? just ignore it, I guess?
                break;

            case HelloResponse.id:
                HelloResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                    return false;

                _major = res.api_version_major;
                _minor = res.api_version_minor;
                _server_info = res.server_info.move;
                _server_name = res.name.move;
                mark_set!(typeof(this), [ "server_name", "server_info" ])();

                version (DebugESPHomeClient)
                    writeDebug("esphome ", name[], " - received hello response from server: ", _server_name[], " (", _server_info[], ") with API version ", _major, ".", _minor);

                _state = 2;
                break;

            case DisconnectRequest.id:
                version (DebugESPHomeClient)
                    writeDebug("esphome ", name[], " - received disconnect request from server, shutting down client");
                send_message(DisconnectResponse());
                _state = 3;
                terminate();
                break;

            case DisconnectResponse.id:
                _state = 3;
                terminate();
                break;

            case PingRequest.id:
                version (DebugESPHomeClient)
                    writeDebug("esphome ", name[], " - received ping request from server");
                send_message(PingResponse());
                break;

            case PingResponse.id:
                // nothing; we just updated `last_contact_time`
                break;

            case GetTimeRequest.id:
                version (DebugESPHomeClient)
                    writeDebug("esphome ", name[], " - received get time request from server");
                GetTimeResponse res;
                res.epoch_seconds = cast(uint)(getSysTime().unixTimeNs() / 1_000_000_000);
                res.timezone = StringLit!"AEST-10"; // TODO: we need to get the proper timezone...
                send_message(res);
                break;

            default:
                ubyte connection = _connection;
                _next_subscriber = 0;
                while (_next_subscriber < _subscribers.length && _connection == connection)
                    _subscribers[_next_subscriber++](msg_type, frame);
                break;
        }
        return true;
    }

    void stream_state_handler(ActiveObject object, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            _state = 0;
            end_receive();
            if (running)    // a restart already pending must still run
                set_state(State.starting);
        }
        else if (signal == StateSignal.destroyed)
        {
            _stream.unsubscribe(&stream_state_handler);
            _stream = null;
            restart();
        }
    }

    bool send_hello()
    {
        HelloRequest req;
        req.client_info = hostname;
        req.api_version_major = 1;
        req.api_version_minor = 14;

        if (send_message(req) < 0)
            return false;

        _state = 1;
        return true;
    }
}


private:

version (unittest)
{
    __gshared bool refuse_pages;

    Page* receive_page(size_t bytes)
        => refuse_pages ? null : page_alloc(bytes);
}
else
    alias receive_page = page_alloc;


unittest
{
    static immutable ubyte[][] malformed = [
        [1],
        [0, 1, HelloResponse.id, 0],
        [0, 2, HelloResponse.id, 0x08, 0x80],
        [0, 2, HelloResponse.id, 0x1a, 0x7f],
        [0, 2, HelloResponse.id, 0x78, 0x80],
        [0, 0x80, 0x80, 0x80, 0x80, 0x10, HelloResponse.id],
        [0, 0, 0x80, 0x80, 0x80, 0x80, 0x10],
        [0, 0x81, 0x80, 0x02, HelloResponse.id],
    ];
    ESPHomeClient client = Collection!ESPHomeClient().create("esphome-malformed-test");
    client._host = StringLit!"test.invalid";

    foreach (frame; malformed)
    {
        TCPStream wire = Collection!TCPStream().create("esphome-malformed-wire", ObjectFlags.disabled);
        client._stream = wire;
        wire.subscribe(&client.stream_state_handler);
        wire.rx_handler(&client.stream_rx);
        Collection!ESPHomeClient().update_all();
        assert(client.status_message() == "Starting");
        client._state = 1;

        wire.rx_handler()(wire, frame, MonoTime.init);
        assert(client.status_message() == "Restarting");
        assert(!wire.rx_handler);
        immutable ubyte[3] hello = [0, 0, HelloResponse.id];
        if (auto rx = wire.rx_handler())
            rx(wire, hello[], MonoTime.init);
        assert(client._state == 1 && !client._partial);
        Collection!ESPHomeClient().update_all();
        Collection!Stream().update_all();
    }
    client.destroy();
    Collection!ESPHomeClient().update_all();
}

unittest
{
    enum Action : ubyte { none, unsubscribe, unsubscribe_first, destroy, disconnect }

    static struct Sink
    {
    nothrow @nogc:
        ESPHomeClient client;
        const(ubyte)[] expect;
        uint count;
        Action action;

        void message(uint msg_type, const(ubyte)[] payload)
        {
            assert(msg_type == 300 && payload[] == expect[]);
            ++count;
            final switch (action)
            {
                case Action.none:
                    break;
                case Action.unsubscribe:
                    client.unsubscribe(&message);
                    break;
                case Action.unsubscribe_first:
                    client.unsubscribe(client._subscribers[0]);
                    break;
                case Action.destroy:
                    client.destroy();
                    break;
                case Action.disconnect:
                    client.stream_state_handler(client._stream, StateSignal.offline);
                    break;
            }
        }
    }

    static uint pages_held()
    {
        uint n;
        foreach (i; 0 .. page_pool_num_categories())
            n += page_pool_stats(cast(ubyte)i).pages_in_use;
        return n;
    }

    ubyte[2 * 3005 + 2] wire_bytes = void;
    foreach (i, ref b; wire_bytes)
        b = cast(ubyte)(i * 7);
    static immutable ubyte[5] header = [0, 0xB8, 0x17, 0xAC, 0x02];     // 3000 bytes of message 300
    static immutable ubyte[6] longest_header = [0, 0x80, 0x80, 0x02, 0xAC, 0x02];
    wire_bytes[0 .. 5] = header;
    wire_bytes[3005 .. 6010] = wire_bytes[0 .. 3005];
    wire_bytes[6010 .. 6012] = header[0 .. 2];
    static immutable ubyte[3] hello = [0, 0, HelloResponse.id];

    Sink sink, second;
    sink.expect = second.expect = wire_bytes[5 .. 3005];

    TCPStream attach(ESPHomeClient client)
    {
        TCPStream wire = Collection!TCPStream().create("esphome-rx-wire", ObjectFlags.disabled);
        client._stream = wire;
        wire.subscribe(&client.stream_state_handler);
        wire.rx_handler(&client.stream_rx);
        Collection!ESPHomeClient().update_all();
        return wire;
    }

    TCPStream open(const(char)[] name)
    {
        ESPHomeClient client = Collection!ESPHomeClient().create(name);
        client._host = StringLit!"test.invalid";
        client.subscribe(&sink.message);
        client.subscribe(&second.message);
        sink.client = client;
        sink.count = second.count = 0;
        return attach(client);
    }

    void close(ESPHomeClient client)
    {
        if (sink.action != Action.destroy)
            client.destroy();
        Collection!ESPHomeClient().update_all();
        Collection!Stream().update_all();
    }

    TCPStream wire = open("esphome-split-test");
    ESPHomeClient client = sink.client;
    foreach (split; 1 .. 3005)
    {
        sink.count = 0;
        client.stream_rx(wire, wire_bytes[0 .. split], MonoTime.init);
        assert(sink.count == 0 && client._partial);
        client.stream_rx(wire, wire_bytes[split .. 6010], MonoTime.init);
        assert(sink.count == 2 && !client._partial);
    }

    sink.count = 0;
    foreach (i; 0 .. 6010)
        client.stream_rx(wire, wire_bytes[i .. i + 1], MonoTime.init);
    assert(sink.count == 2 && !client._partial);

    client.stream_rx(wire, wire_bytes[0 .. 100], MonoTime.init);
    client.stream_state_handler(wire, StateSignal.offline);
    assert(!client._partial);
    client.stream_rx(wire, hello[], MonoTime.init);
    assert(client._state == 2, "a reconnected stream starts at a message boundary");

    client.stream_rx(wire, wire_bytes[0 .. 100], MonoTime.init);
    assert(client._partial);
    close(client);
    assert(!client._partial, "a shutdown frees a message that never finished");

    static immutable ushort[2] splits = [0, 100];
    foreach (action; Action.unsubscribe .. cast(Action)(Action.max + 1))
    {
        foreach (split; splits)
        {
            wire = open("esphome-action-test");
            client = sink.client;
            sink.action = action;
            client.stream_rx(wire, wire_bytes[0 .. split], MonoTime.init);
            assert(sink.count == 0);
            client.stream_rx(wire, wire_bytes[split .. 6010], MonoTime.init);
            assert(sink.count == 1 && !client._partial);
            assert(second.count == (action <= Action.unsubscribe_first ? 2 : 0), "teardown ends the dispatch; unsubscribing skips nobody");
            close(client);
        }
    }
    sink.action = Action.none;

    Sink third;
    third.expect = sink.expect;
    wire = open("esphome-unsubscribe-test");
    client = second.client = sink.client;
    client.subscribe(&third.message);
    second.action = Action.unsubscribe_first;
    client.stream_rx(wire, wire_bytes[0 .. 3005], MonoTime.init);
    assert(sink.count == 1 && second.count == 1 && third.count == 1, "removing an earlier subscriber skips nobody");
    second.action = Action.none;
    client.stream_rx(wire, wire_bytes[0 .. 3005], MonoTime.init);
    assert(sink.count == 1 && second.count == 2 && third.count == 2);
    close(client);

    // refuse the header's page, then the growth from it
    foreach (held; 0 .. 2)
    {
        wire = open("esphome-no-page-test");
        client = sink.client;
        immutable uint pages = pages_held();
        client.stream_rx(wire, wire_bytes[0 .. held], MonoTime.init);
        assert(pages_held() == pages + held);
        refuse_pages = true;
        client.stream_rx(wire, wire_bytes[held .. 100], MonoTime.init);
        refuse_pages = false;
        assert(!client._partial && pages_held() == pages);
        assert(!wire.rx_handler);
        client.stream_state_handler(wire, StateSignal.offline);
        assert(client.status_message() == "Restarting", "losing the stream does not cancel the restart");
        Collection!ESPHomeClient().update_all();
        Collection!Stream().update_all();

        wire = attach(client);
        client.stream_rx(wire, wire_bytes[0 .. 3005], MonoTime.init);
        assert(sink.count == 1);
        close(client);
    }

    Array!ubyte longest;
    longest.resize(6 + 32 * 1024);
    longest[0 .. 6] = longest_header;
    sink.expect = second.expect = longest[6 .. $];
    wire = open("esphome-longest-test");
    client = sink.client;
    client.stream_rx(wire, longest[], MonoTime.init);
    client.stream_rx(wire, longest[0 .. 100], MonoTime.init);
    client.stream_rx(wire, longest[100 .. $], MonoTime.init);
    assert(sink.count == 2 && !client._partial);
    close(client);
}
