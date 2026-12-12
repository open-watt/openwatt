module protocol.esphome.client;

version (esphome):

import urt.array;
import urt.conv;
import urt.inet;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.mem.pagepool : Page, page_alloc, page_free;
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
    String remote() const
    {
        import urt.mem.temp : tstring;
        if (!_host.empty || _remote == InetAddress())
            return _host;
        return make_string(tstring(_remote));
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
        mark_set!(typeof(this), "remote")();

        restart();
    }
    StringResult remote(String value)
    {
        if (value == _host && _remote == InetAddress())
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
        if (_host.empty && (_remote.family == AddressFamily.ipv4 || _remote.family == AddressFamily.ipv6))
            mark_set!(typeof(this), "remote")();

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
        _subscribers.removeFirstSwapLast(handler);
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
        _tail.clear();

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
        assert(client.remote == "192.0.2.1:6053");
        client.remote(InetAddress(IPAddr(192, 0, 2, 2), 0));
        assert(client.remote == "192.0.2.2:6053");

        ushort slot = client.attach_delta_slot(null);
        scope(exit) client.detach_delta_slot(slot);
        enum remote_bit = ulong(1) << prop_index!(ESPHomeClient, "remote");
        enum port_bit = ulong(1) << prop_index!(ESPHomeClient, "port");
        client.port(6054);
        assert(sync_state(slot).props_dirty == (remote_bit | port_bit));
        assert(client.get("remote").asString == "192.0.2.2:6054");
        sync_state(slot).props_dirty = 0;
        client.port(6054);
        assert(sync_state(slot).props_dirty == 0);

        client.reset("remote");
        assert(client.remote.empty && client.remote_address == InetAddress());
        assert(client.get_config()["remote"].isNull);
        assert(sync_state(slot).props_dirty & remote_bit);
        debug
        {
            import manager.sync.encoder : assert_reset_matches_init;
            assert_reset_matches_init(client, *client.properties()[prop_index!(ESPHomeClient, "remote")]);
        }

        client.remote(make_string("a-long-hostname-with-refcounted-storage.test.invalid"));
        String host = client.remote;
        assert(host.ptr is client._host.ptr);
        client.remote(StringLit!"test.invalid");
        sync_state(slot).props_dirty = 0;
        client.port(6055);
        assert(sync_state(slot).props_dirty == port_bit);
        assert(client.get("remote").asString == "test.invalid");
    }

private:
    Array!ubyte _tail;
    TCPStream _stream;

    Array!ESPHomeMessageHandler _subscribers;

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
        ubyte[1024] buffer = void;
        assert(_tail.length <= buffer.length);
        buffer[0 .. _tail.length] = _tail[]; // TODO: what if message is longer than the stack buffer?
        size_t length = _tail.length;
        while (input.length)
        {
            if (length == buffer.length)
            {
                reject_input(wire);
                return;
            }
            size_t take = input.length < buffer.length - length ? input.length : buffer.length - length;
            buffer[length .. length + take] = input[0 .. take];
            input = input[take .. $];
            length += take;

            ubyte[] frame = buffer[0 .. length];
            while (!frame.empty)
            {
                if (frame[0] != 0)
                {
                    reject_input(wire);
                    return;
                }

                ulong payload_len, msg_type;
                ptrdiff_t len_size = get_varint(frame[1 .. $], payload_len, 32);
                ptrdiff_t id_size;
                if (len_size > 0)
                    id_size = get_varint(frame[1 + len_size .. $], msg_type, 32);
                if (len_size < 0 || id_size < 0)
                {
                    reject_input(wire);
                    return;
                }
                if (!len_size || !id_size)
                    break;

                size_t offset = 1 + len_size + id_size;
                if (payload_len > frame.length - offset)
                    break;
                size_t end = offset + cast(size_t)payload_len;
                if (!incoming_frame(cast(uint)msg_type, frame[offset .. end]))
                {
                    reject_input(wire);
                    return;
                }

                frame = frame[end .. $];
            }

            length = frame.length;
            if (length > 0)
                memmove(buffer.ptr, frame.ptr, length);
        }
        _tail = buffer[0 .. length];
    }

    void reject_input(Stream wire)
    {
        _tail.clear();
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
                foreach (ref sub; _subscribers)
                    sub(msg_type, frame);
                break;
        }
        return true;
    }

    void stream_state_handler(ActiveObject object, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            _state = 0;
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
        assert(client._state == 1 && client._tail.empty);
        Collection!ESPHomeClient().update_all();
        Collection!Stream().update_all();
    }
    client.destroy();
    Collection!ESPHomeClient().update_all();
}
