module protocol.modbus.iface;

version (modbus_iface):

import urt.array;
import urt.conv;
import urt.crc;
import urt.endian;
import urt.inet;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.pagepool : Page, page_free;
import urt.meta.nullable;
import urt.result;
import urt.string;
version (pcap_cli)
    import urt.string.format : concat;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.features;
import manager.plugin;

import protocol.modbus;
import protocol.modbus.message;

import router.iface;
import router.iface.packet;
import router.iface.priority_queue;
import router.stream;

//version = DebugModbusMessageFlow;

alias modbus_crc = calculate_crc!(Algorithm.crc16_modbus);
alias modbus_crc_2 = calculate_crc_2!(Algorithm.crc16_modbus);

// the widest head a frame takes in front of its PDU: the MBAP header
enum ubyte modbus_frame_headroom = 7;

nothrow @nogc:


version (Tiny)
{
    enum ModbusProtocol : byte
    {
        unknown = -1,
        rtu,
        tcp
    }
}
else
{
    enum ModbusProtocol : byte
    {
        unknown = -1,
        rtu,
        tcp,
        ascii
    }
}

enum ModbusFrameType : ubyte
{
    unknown,
    request,
    response,
    probe       // modbus arp?
}

struct ModbusFrame
{
    enum Type = PacketType.modbus;

    ushort sequence_number;
    ModbusFrameType type;
    ubyte src_address;
    ubyte dst_address;
    ubyte function_code;

    static ulong extract_src(const(Packet)* p) pure nothrow @nogc
    {
        ulong addr = p.hdr!ModbusFrame().src_address;
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.modbus) << 60;
        return addr;
    }

    static ulong extract_dst(const(Packet)* p) pure nothrow @nogc
    {
        ulong addr = p.hdr!ModbusFrame().dst_address;
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.modbus) << 60;
        return addr;
    }

    static bool is_multicast(ulong addr) pure nothrow @nogc
        => (addr & 0x7F) == 0;

    version (pcap_cli)
    static ptrdiff_t format_text(const(Packet)* p, char[] buffer) nothrow @nogc
    {
        ref const f = p.hdr!ModbusFrame;
        char[] result = buffer.concat("modbus ", f.type, " src=", f.src_address, " dst=", f.dst_address, " function=", f.function_code, " sequence=", f.sequence_number);
        return !buffer.ptr || result.ptr ? cast(ptrdiff_t)result.length : -1;
    }

    // OW encapsulation wire codec: [seq:2 BE][type:1][src:1][dst:1][fnc:1]
    static ptrdiff_t encode_ow_header(const(Packet)* p, ubyte[] buffer) nothrow @nogc
    {
        import urt.endian : nativeToBigEndian;
        if (buffer.length < 6)
            return -1;
        ref const f = p.hdr!ModbusFrame;
        buffer[0 .. 2] = f.sequence_number.nativeToBigEndian;
        buffer[2] = f.type;
        buffer[3] = f.src_address;
        buffer[4] = f.dst_address;
        buffer[5] = f.function_code;
        return 6;
    }

    static ptrdiff_t decode_ow_header(Packet* p, const(ubyte)[] header) nothrow @nogc
    {
        import urt.endian : bigEndianToNative;
        if (header.length < 6)
            return -1;
        p.type = PacketType.modbus;
        ref f = p.hdr!ModbusFrame;
        f.sequence_number = header[0 .. 2].bigEndianToNative!ushort;
        f.type = cast(ModbusFrameType)header[2];
        f.src_address = header[3];
        f.dst_address = header[4];
        f.function_code = header[5];
        return 6;
    }
}


final class ModbusInterface : BaseInterface
{
nothrow @nogc:

    ~this() {}

    enum type_name = "modbus";
    enum path = "/interface/modbus";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ModbusInterface, id, flags);

        // this is the proper value for modbus, irrespective of the L2 MTU
        // modbus jumbo's are theoretically possible if all hops support it... (fragmentation is not possible)
        set_l2mtu(253); // function + 252 byte payload; the address is framing

        // this would be 253 for the RS485 bus, or larger if another carrier...?

        mark_set!(typeof(this), "max-l2mtu")();

        // TODO: warn the user if they configure an interface to use modbus tcp over a serial line
        //       user should be warned that data corruption may occur!

        // TODO: assert that recvBufferLen and sendBufferLen are both larger than a single PDU (254 bytes)!
    }

    // Properties...

    ModbusProtocol protocol() const pure
        => _protocol;
    const(char)[] protocol(ModbusProtocol value)
    {
        if (value == ModbusProtocol.unknown)
            return "Error: Invalid modbus protocol 'unknown'";
        _protocol = value;
        _support_simultaneous_requests = value == ModbusProtocol.tcp;
        mark_set!(typeof(this), "protocol")();

        if (_protocol == ModbusProtocol.tcp && _stream)
        {
            import router.stream.serial : SerialStream;
            if (dyn_cast!SerialStream(_stream))
                log.warning("Modbus-TCP has no CRC; using TCP framing over a serial line may cause silent data corruption");
        }

        return null;
    }

    bool master() const pure
        => _is_bus_master;
    void master(bool value)
    {
        if (_is_bus_master == value)
            return;

        _is_bus_master = value;
        if (value)
            _master_address = 0;
        mark_set!(typeof(this), "master")();
        restart();
    }

    inout(Stream) stream() inout pure
        => _stream;
    const(char)[] stream(Stream value)
    {
        if (!value)
            return "stream cannot be null";
        if (_stream is value)
            return null;
        unsubscribe_stream();
        static if (has!"tcp")
            _conn.clear_remote();
        _stream = value;
        mark_set!(typeof(this), "stream")();

        if (_stream)
        {
            if (_protocol == ModbusProtocol.tcp)
            {
                import router.stream.serial : SerialStream;
                if (dyn_cast!SerialStream(_stream))
                    log.warning("Modbus-TCP has no CRC; using TCP framing over a serial line may cause silent data corruption");
            }

            // if we're not the master, we can't write to the bus unless we are responding...
            // and if the stream is TCP, we'll never know if the remote has dropped the connection
            // we'll enable keep-alive in tcp streams to to detect this...
            static if (has!"tcp")
            {
                import protocol.ip.tcp_stream : TCPStream;
                auto tcpStream = dyn_cast!TCPStream(_stream);
                if (tcpStream)
                    tcpStream.enable_keep_alive(true, seconds(10), seconds(1), 10);
            }
        }

        // flush messages and the address mapping tables
        restart();
        return null;
    }

    static if (has!"tcp")
    {
        const(char)[] remote() const
            => _conn.remote_name();
        StringResult remote(String value)
        {
            auto r = _conn.remote(value.move);
            if (r.succeeded)
            {
                unsubscribe_stream();
                _stream = null;  // remote takes ownership of the stream slot
                if (_protocol == ModbusProtocol.unknown)
                    _protocol = ModbusProtocol.tcp;
                mark_set!(typeof(this), [ "remote", "stream", "protocol" ])();
                restart();
            }
            return r;
        }
        void remote(InetAddress value)
        {
            _conn.remote(value);
            unsubscribe_stream();
            _stream = null;
            if (_protocol == ModbusProtocol.unknown)
                _protocol = ModbusProtocol.tcp;
            mark_set!(typeof(this), [ "remote", "stream", "protocol" ])();
            restart();
        }

        ushort port() const pure
            => _conn.port;
        void port(ushort value)
        {
            _conn.port(value);
            mark_set!(typeof(this), "port")();
            restart();
        }

        bool tls() const pure
            => _tls;
        void tls(bool value)
        {
            if (_tls == value)
                return;
            _tls = value;
            mark_set!(typeof(this), "tls")();
            restart();
        }

        bool keepalive() const pure
            => _conn.keepalive;
        void keepalive(bool value)
        {
            _conn.keepalive(value);
            mark_set!(typeof(this), "keepalive")();
        }

        alias Properties = AliasSeq!(Prop!("stream", stream),
                                     Prop!("remote", remote),
                                     Prop!("port", port),
                                     Prop!("tls", tls),
                                     Prop!("keepalive", keepalive),
                                     Prop!("protocol", protocol),
                                     Prop!("master", master));
    }
    else
        alias Properties = AliasSeq!(Prop!("stream", stream),
                                     Prop!("protocol", protocol),
                                     Prop!("master", master));


    // API...

    final override void abort(int msg_handle, MessageState reason = MessageState.aborted)
    {
        debug assert(msg_handle > 0, "Invalid message handle");

        ubyte t = cast(ubyte)msg_handle;
        if (auto pm = pending(t))
        {
            finish(pm, reason);
        }
        _queue.abort(t);
    }

    final override MessageState msg_state(int msg_handle) const
    {
        if (pending(cast(ubyte)msg_handle))
            return MessageState.in_flight;
        if (_queue.is_queued(cast(ubyte)msg_handle))
            return MessageState.queued;
        return MessageState.complete;
    }

    final override ubyte tx_floor() const
        => _queue.floor();

protected:

    override bool validate() const
    {
        bool have_target = _stream !is null;
        static if (has!"tcp")
            have_target = have_target || _conn.has_remote();
        return have_target && (!master || _protocol != ModbusProtocol.unknown);
    }

    override CompletionStatus startup()
    {
        static if (has!"tcp")
        {
            if (!_stream && _conn.has_remote())
            {
                if (!_conn.start(this, _tls ? 802 : 502, _tls))
                    return CompletionStatus.error;
                if (_protocol == ModbusProtocol.unknown)
                    _protocol = ModbusProtocol.tcp;
            }
        }

        Stream s = active_stream();
        debug assert(s); // validate should prevent this!
        if (!_subscribed)
        {
            static if (has_rx_pages)
                s.rx_handler(&incoming_bytes, &incoming_page);
            else
                s.rx_handler = &incoming_bytes;
            s.subscribe(&stream_state);
            _subscribed = true;
        }
        return s.running ? CompletionStatus.complete : CompletionStatus.continue_;
    }

    override void online()
    {
        super.online();

        // allocate a universal address for the remote bus master on non-master interfaces
        if (!_is_bus_master && _master_address == 0)
            _master_address = get_module!ModbusProtocolModule().allocate_universal_address(ephemeral: true);

        // compute timing parameters from baud rate
        if (!_support_simultaneous_requests)
        {
            import router.stream.serial : SerialStream;
            if (auto serial = dyn_cast!SerialStream(_stream))
            {
                compute_timing(serial.baud_rate);
            }
            else
            {
                compute_timing(9_600);
                _gap_time_us = 0;
            }
        }

        update_link_speed();

        _queue.init(_support_simultaneous_requests ? 8 : 1, 0, PCP.be, this);
        _queue.set_queue_timeout(_queue_timeout.msecs);
        _queue.set_transport_timeout(_request_timeout.msecs);
    }

    override CompletionStatus shutdown()
    {
        unsubscribe_stream();
        _sequence_number = 0;
        _awaited_function = 0;
        _last_receive_event = MonoTime();
        _tail.clear();

        while (_pending.length)
            finish(&_pending[0], MessageState.aborted);
        _queue.abort_all();

        if (_master_address != 0)
        {
            get_module!ModbusProtocolModule().release_universal_address(_master_address);
            _master_address = 0;
        }

        static if (has!"tcp")
        {
            if (_conn.has_remote())
            {
                _conn.stop();
                _stream = null;
            }
        }

        return CompletionStatus.complete;
    }

    override void update()
    {
        Stream s = active_stream();
        debug assert(s.running, "why didn't the stream's offline signal take us offline?");

        super.update();

        _queue.timeout_stale(getTime());

        send_queued_messages();
    }

    override int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null) nothrow @nogc
    {
        if (packet.type != PacketType.modbus)
        {
            log.debug_("tx-drop: not a modbus packet");
            return drop_tx(packet);
        }

        auto mod_mb = get_module!ModbusProtocolModule();
        ref const ModbusFrame hdr = packet.hdr!ModbusFrame();

        if (_is_bus_master)
        {
            if (hdr.type != ModbusFrameType.request)
            {
//                add_tx_drop(); // should we count this as a drop?
                packet_free(packet);
                return -1;
            }

            ubyte local_address = 0;
            if (hdr.dst_address != 0)
            {
                ServerMap* map = mod_mb.find_server_by_universal_address(hdr.dst_address);
                if (!map || map.iface !is this)
                {
                    log.debug_("tx-drop: unknown server address ", hdr.dst_address);
                    return drop_tx(packet);
                }
                local_address = map.local_address;
            }

            PendingModbus entry = { request_from_address: hdr.src_address, sequence_number: hdr.sequence_number, local_server_address: local_address, callback: callback };
            int tag = _queue.enqueue(packet, &on_frame_complete, null, modbus_frame_headroom);
            if (tag < 0)
            {
                log.debug_("tx-drop: queue full");
                add_tx_drop();
                return -1;
            }

            entry.tag = cast(ubyte)tag;
            _pending ~= entry;

            send_queued_messages();
            return tag;
        }
        else
        {
            if (hdr.type != ModbusFrameType.response)
            {
//                add_tx_drop(); // should we count this as a drop?
                packet_free(packet);
                return -1;
            }

            if (hdr.dst_address != _master_address)
            {
                log.debug_("tx-drop: response dst != master address");
                return drop_tx(packet);
            }

            ServerMap* map = mod_mb.find_server_by_universal_address(hdr.src_address);
            ubyte wire_address;
            if (map)
                wire_address = map.iface is this ? map.local_address : map.universal_address;
            else
                wire_address = hdr.src_address; // hosted-local node: universal == bus, no NAT
            _awaited_function = 0;
            return frame_and_send(wire_address, packet, hdr.sequence_number);
        }
    }

    override ushort pcap_type() const
        => 147; // DLT_USER

    override void pcap_write(const(Packet)* packet, PacketDirection dir, scope void delegate(const void[] packetData) nothrow @nogc sink) const
    {
        ref const ModbusFrame hdr = packet.hdr!ModbusFrame();
        ubyte address = hdr.type == ModbusFrameType.request ? hdr.dst_address : hdr.src_address;
        ushort crc = modbus_crc((&address)[0 .. 1]);
        crc = modbus_crc(packet.data, crc);

        // synthesize RTU frame: [address, function_code, data..., crc16]
        sink((&address)[0 .. 1]);
        sink(packet.data);
        sink(crc.nativeToLittleEndian());
    }

private:

    struct PendingModbus
    {
        ubyte tag;
        ubyte request_from_address;
        ushort sequence_number;
        ubyte local_server_address;
        ubyte function_code;        // 0 until the request is sent, and for a request too short to check against
        ushort count;
        MessageCallback callback;
    }

    ObjectRef!Stream _stream;
    bool _subscribed;
    static if (has!"tcp")
    {
        import protocol.ip.client : IPClient;
        IPClient _conn;
        bool _tls;
    }

    ModbusProtocol _protocol;
    bool _is_bus_master;
    bool _support_simultaneous_requests = false;
    uint _request_timeout = 800;   // ms - computed from baud rate in startup()
    uint _queue_timeout = 2500;    // ms - computed from baud rate in startup()
    uint _gap_time_us = 4000;      // microseconds - computed from baud rate in startup()
    MonoTime _last_receive_event;

    // bus master: message queue and pending metadata
    PriorityPacketQueue _queue;
    Array!PendingModbus _pending;

    // if we are not the bus master
    package(router.iface) ubyte _master_address;
    ushort _sequence_number;
    ubyte _awaited_address;     // the last request seen: its server, function and CRC
    ubyte _awaited_function;    // 0 once answered
    ushort _awaited_crc;

    Array!ubyte _tail; // the start of a frame split across reads

    Stream active_stream()
    {
        if (_stream)
            return _stream;
        static if (has!"tcp")
            return _conn.get;
        else
            return null;
    }

    void stream_state(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.online)
        {
            if (_state == State.starting)
                set_state(State.running);
        }
        else if (signal == StateSignal.offline)
            restart();
    }

    void unsubscribe_stream()
    {
        if (_subscribed)
        {
            if (Stream s = active_stream())
            {
                s.unsubscribe(&stream_state);
                s.release_rx_handler(&incoming_bytes);
            }
            _subscribed = false;
        }
    }

    static if (has_rx_pages)
    void incoming_page(Stream source, Page* page, MonoTime rx_time)
    {
        const data = cast(const(ubyte)[])page.data;
        if (_protocol == ModbusProtocol.rtu && !_tail.length && data.length >= 5 &&
            page.headroom + 1 >= Packet.sizeof)
        {
            const(void)[] message;
            ModbusFrameInfo info;
            if (parse_rtu(data, message, info) == data.length && message.ptr == data.ptr + 1)
            {
                // The address becomes headroom and the CRC becomes tailroom.
                ++page.offset;
                page.length -= 3;
                if (Packet* packet = attach_packet(page))
                    return incoming_frame(message, rx_time, info, packet);
            }
        }
        incoming_bytes(source, data, rx_time);
        page_free(page);
    }

    void incoming_bytes(Stream source, const(void)[] data, MonoTime rx_time)
    {
        const(ubyte)[] src = cast(const(ubyte)[])data;

        ubyte[1024] buffer = void;
        size_t length = _tail.length;
        buffer[0 .. length] = _tail[];
        _tail.clear();

        while (true)
        {
            size_t space = buffer.length - length;
            size_t take = src.length < space ? src.length : space;
            if (take)
            {
                buffer[length .. length + take] = src[0 .. take];
                length += take;
                src = src[take .. $];
            }

            size_t offset = 0;
            bool partial = false;
            while (offset < length)
            {
                const(void)[] message = void;
                ModbusFrameInfo frame_info = void;
                size_t taken = 0;

                final switch (protocol)
                {
                    case ModbusProtocol.unknown:
                        static if (!is_tiny)
                        {
                            // first, because the line ends of ASCII frames can pass for RTU function codes
                            taken = parse_ascii(buffer[offset .. length], message, frame_info);
                            if (taken > 0)
                            {
                                protocol = ModbusProtocol.ascii;
                                goto set_running;
                            }
                        }
                        taken = parse_rtu(buffer[offset .. length], message, frame_info, true);
                        if (taken > 0)
                        {
                            protocol = ModbusProtocol.rtu;
                            goto set_running;
                        }
                        taken = find_tcp(buffer[offset .. length], message, frame_info);
                        if (taken > 0)
                        {
                            protocol = ModbusProtocol.tcp;
                            goto set_running;
                        }
                        break;
                    case ModbusProtocol.rtu:
                        taken = parse_rtu(buffer[offset .. length], message, frame_info);
                        break;
                    case ModbusProtocol.tcp:
                        taken = parse_tcp(buffer[offset .. length], message, frame_info);
                        break;
                    static if (!is_tiny)
                    {
                        case ModbusProtocol.ascii:
                            taken = parse_ascii(buffer[offset .. length], message, frame_info);
                            break;
                    }
                    set_running:
                        set_state(State.running);
                        break;
                }

                if (taken == 0)
                {
                    // split packet; keep at most one message worth at the front
                    import urt.util : min;
                    size_t remain = length - offset;
                    static if (is_tiny)
                        size_t keep = min(remain, 259);
                    else
                        size_t keep = min(remain, protocol == ModbusProtocol.rtu || protocol == ModbusProtocol.tcp ? 259 : max_ascii_frame);
                    size_t trunc = remain - keep;
                    memmove(buffer.ptr, buffer.ptr + offset + trunc, keep);
                    length = keep;
                    partial = true;
                    break;
                }
                offset += taken;
                incoming_frame(message, rx_time, frame_info);
            }
            if (!partial)
                length = 0;

            if (src.length == 0)
            {
                _tail ~= buffer[0 .. length];
                return;
            }
        }
    }

    int frame_and_send(ubyte address, Packet* packet, ushort tx_id = 0)
    {
        assert(protocol != ModbusProtocol.unknown, "Modbus protocol not specified");
        static immutable ubyte[3] head = [ 1, modbus_frame_headroom, 3 ];
        static immutable ubyte[3] tail = [ 2, 0, 4 ];
        size_t tail_length = tail[protocol];
        static if (!is_tiny)
        {
            const size_t pdu_length = packet.data.length;
            if (protocol == ModbusProtocol.ascii)
                tail_length += pdu_length;
        }
        Page* page = packet_page(packet, head[protocol], tail_length, framing_site!__FUNCTION__);
        if (!page)
        {
            add_tx_drop();
            return -1;
        }
        ubyte[] frame = cast(ubyte[])page.data;

        final switch (protocol)
        {
            case ModbusProtocol.unknown:
                assert(false);
            case ModbusProtocol.rtu:
                frame[0] = address;
                frame[$ - 2 .. $][0 .. 2] = frame[0 .. $ - 2].modbus_crc().nativeToLittleEndian;
                break;
            case ModbusProtocol.tcp:
                frame[0..2] = tx_id.nativeToBigEndian;
                frame[2..4] = 0; // protocol identifier
                frame[4..6] = nativeToBigEndian(cast(ushort)(frame.length - 6));
                frame[6] = address;
                break;
            static if (!is_tiny)
            {
                case ModbusProtocol.ascii:
                    static void put_hex(ubyte[] text, ubyte b)
                    {
                        text[0] = hex_digits[b >> 4];
                        text[1] = hex_digits[b & 0xF];
                    }
                    ubyte lrc = address;
                    for (size_t i = pdu_length; i-- > 0; )
                    {
                        const ubyte b = frame[3 + i];
                        lrc += b;
                        put_hex(frame[3 + 2 * i .. $], b);
                    }
                    frame[0] = ':';
                    put_hex(frame[1 .. $], address);
                    put_hex(frame[$ - 4 .. $], cast(ubyte)(0 - lrc));
                    frame[$ - 2] = '\r';
                    frame[$ - 1] = '\n';
                    break;
            }
        }

        return send_frame(active_stream(), page);
    }

    void send_queued_messages()
    {
        if (!_support_simultaneous_requests && getTime() - _last_receive_event < _gap_time_us.usecs)
            return;

        for (QueuedFrame* frame = _queue.dequeue(); frame !is null; frame = _queue.dequeue())
        {
            ubyte tag = frame.tag;
            auto pm = pending(tag);
            if (!pm)
            {
                log.debug_("dispatch: no pending entry for tag ", tag);
                _queue.complete(tag, MessageState.failed);
                continue;
            }

            Packet* packet = frame.packet;
            frame.packet = null;
            const(ubyte)[] pdu = cast(const(ubyte)[])packet.data;
            if (pdu.length >= 5)
            {
                pm.function_code = pdu[0];
                pm.count = pdu[3 .. 5].bigEndianToNative!ushort;
            }
            if (frame_and_send(pm.local_server_address, packet, tag) < 0)
            {
                log.debug_("dispatch: frame_and_send failed for addr ", pm.local_server_address);
                _queue.complete(tag, MessageState.failed);
                continue;
            }

            if (pm.callback)
                pm.callback(tag, MessageState.in_flight);
        }
    }

    inout(PendingModbus)* pending(ubyte tag) inout
    {
        foreach (ref pm; _pending[])
        {
            if (pm.tag == tag)
                return &pm;
        }
        return null;
    }

    void finish(PendingModbus* pm, MessageState state)
    {
        const ubyte tag = pm.tag;
        MessageCallback callback = pm.callback;
        _pending.remove(pm - _pending.ptr);
        if (callback)
            callback(tag, state);
    }

    void on_frame_complete(int tag, MessageState state)
    {
        if (state != MessageState.complete && state != MessageState.in_flight)
            log.debug_("queue event: tag=", tag, " state=", cast(int)state);

        ubyte t = cast(ubyte)tag;
        if (auto pm = pending(t))
        {
            finish(pm, state);
        }
    }

    PendingModbus* find_request(ref const ModbusFrameInfo frame_info, out ubyte tag)
    {
        if (frame_info.has_sequence_number)
        {
            if (frame_info.sequence_number > ubyte.max)
                return null;
            tag = cast(ubyte)frame_info.sequence_number;
            if (!_queue.find_in_flight(tag))
                return null;
            return pending(tag);
        }
        // RTU and ASCII carry no transaction id; at most one request is in flight
        foreach (ref pm; _pending)
        {
            if (_queue.find_in_flight(pm.tag))
            {
                tag = pm.tag;
                return &pm;
            }
        }
        return null;
    }

    static bool validate_response_length(ref const PendingModbus pm, const(void)[] response_message)
    {
        const(ubyte)[] response_pdu = cast(const(ubyte)[])response_message;
        if (!pm.function_code || response_pdu.length < 2)
            return true; // too short to validate

        ubyte rsp_fc = response_pdu[0];

        // error responses (function code | 0x80) are always valid
        if (rsp_fc & 0x80)
            return true;

        // function code must match
        if (rsp_fc != pm.function_code)
            return false;

        // for read register/coil responses, validate byte count
        ushort count = pm.count;
        ubyte response_bytes = response_pdu[1];

        switch (pm.function_code)
        {
            case FunctionCode.read_holding_registers:
            case FunctionCode.read_input_registers:
                return response_bytes == count * 2;

            case FunctionCode.read_coils:
            case FunctionCode.read_discrete_inputs:
                return response_bytes == (count + 7) / 8;

            default:
                return true; // can't validate other function codes
        }
    }

    // Compute inter-frame gap, transport timeout, and queue timeout from baud rate.
    // Modbus RTU spec section 2.5.1.1:
    //   baud <= 19200: t3.5 = 3.5 character times (11 bits/char)
    //   baud > 19200: t3.5 = 1.75ms fixed
    void compute_timing(uint baud)
    {
        if (baud == 0)
            return;

        // inter-frame gap in microseconds: 3.5 x 11 x 1_000_000 / baud
        _gap_time_us = baud <= 19_200 ? 38_500_000 / baud : 1_750;

        // transport timeout: 2x max frame time + 200ms processing margin
        // max RTU frame = 256 bytes x 11 bits/char; ASCII takes two characters per byte
        uint max_frame_us = 256 * 11 * (1_000_000 / baud);
        static if (!is_tiny)
        {
            if (_protocol == ModbusProtocol.ascii)
                max_frame_us = max_ascii_frame * 11 * (1_000_000 / baud);
        }
        _request_timeout = max_frame_us * 2 / 1000 + 200;

        // queue timeout: full queue drain time + 1s safety margin
        uint single_tx_us = max_frame_us + _gap_time_us;
        _queue_timeout = 32 * (single_tx_us / 1000) + 1000;
    }

    void update_link_speed()
    {
        import router.stream.serial : SerialStream;

        // RTU over anything but our own serial port crosses a bridge to a bus whose rate we do not know, and
        // the transport rate would wildly overstate it; native Modbus/TCP has no serial segment to slow it
        if (auto serial = dyn_cast!SerialStream(_stream))
            set_link_speed(serial.baud_rate);
        else if (_protocol != ModbusProtocol.tcp)
            set_link_speed(0);
        else if (Stream s = active_stream())
            set_link_speed(s.tx_link_speed, s.rx_link_speed);
        else
            set_link_speed(0);
    }

    final void incoming_frame(const(void)[] message, MonoTime recvTime, ref ModbusFrameInfo frame_info, Packet* packet = null)
    {
        debug assert(running, "Shouldn't receive packets while not running...?");

        // TODO: some debug logging of the incoming packet stream?
        version (DebugModbusMessageFlow)
            log.debug_("packet received: (", message.length, ")[ ", message[], " ]");

        // if we are the bus master, then we can only receive responses...
        ModbusFrameType type = _is_bus_master ? ModbusFrameType.response : frame_info.frame_type;
        if (type == ModbusFrameType.unknown)
        {
            // a frame that could be either is a request, unless it answers the last one in time
            const bool in_time = recvTime - _last_receive_event <= _request_timeout.msecs;
            type = in_time && answers_request(frame_info.address, message) ? ModbusFrameType.response : ModbusFrameType.request;
        }

        _last_receive_event = recvTime;

        ubyte address = 0;

        if (frame_info.address != 0)
        {
            auto mod_mb = get_module!ModbusProtocolModule();
            ServerMap* map = mod_mb.find_server_by_local_address(frame_info.address, this);

            if (_is_bus_master)
            {
                // master iface: incoming = response from a slave we polled
                if (!map)
                {
                    packet_free(packet);
                    log.debug_("rx-drop: unknown local address ", frame_info.address);
                    add_rx_drop();
                    return;
                }
                address = map.universal_address;
            }
            else
            {
                // non-master iface (request from foreign master, or response we're snooping):
                // - known foreign-server on this bus: use the NAT'd universal
                // - no known node: treat the wire address as the universal directly, no auto-create
                if (map)
                    address = map.universal_address;
                else
                    address = frame_info.address;
            }
        }

        // message = [function_code, pdu_data...]; payload is the full PDU
        StackPacket p;
        if (!packet)
        {
            p.init!ModbusFrame(message, recvTime);
            packet = &p.packet;
        }
        packet.creation_time = recvTime;
        ref ModbusFrame hdr = packet.reframe!ModbusFrame();
        hdr.type = type;
        hdr.function_code = cast(ubyte)frame_info.function_code;

        if (_is_bus_master)
        {
            ubyte tag;
            PendingModbus* pm = find_request(frame_info, tag);
            if (!pm || pm.local_server_address != frame_info.address || !validate_response_length(*pm, message))
            {
                log.debug_("rx-drop: response from ", frame_info.address, " matches no request in flight");
                packet_free(packet);
                add_rx_drop();
            }
            else
            {
                hdr.src_address = address;
                hdr.dst_address = pm.request_from_address;
                hdr.sequence_number = pm.sequence_number;
                incoming_packet(packet);
                _queue.complete(tag, MessageState.complete);
            }
            send_queued_messages();
        }
        else
        {
            hdr.src_address = type == ModbusFrameType.request ? _master_address : address;
            hdr.dst_address = type == ModbusFrameType.request ? address : _master_address;

            ushort seq = frame_info.sequence_number;
            if (!frame_info.has_sequence_number)
            {
                if (type == ModbusFrameType.request)
                    ++_sequence_number;
                seq = _sequence_number;
            }
            hdr.sequence_number = seq;

            // nobody answers a broadcast
            _awaited_function = type == ModbusFrameType.request && frame_info.address != 0 ? cast(ubyte)frame_info.function_code : 0;
            _awaited_address = frame_info.address;
            _awaited_crc = message.modbus_crc();

            incoming_packet(packet);
        }
    }

    bool answers_request(ubyte address, const(void)[] message) const
    {
        const ubyte f = (cast(const(ubyte)[])message)[0];
        if (f != _awaited_function || address != _awaited_address)
            return false;
        const bool echoes = f == FunctionCode.write_single_coil || f == FunctionCode.write_single_register || f == FunctionCode.mask_write_register;
        return !echoes || message.modbus_crc() == _awaited_crc;
    }
}


private:

struct ModbusFrameInfo
{
    bool has_sequence_number;
    ushort sequence_number;
    ModbusFrameType frame_type = ModbusFrameType.unknown;
    ubyte address;
    FunctionCode function_code;
}

__gshared immutable ushort[25] function_lens = [
    0x0000, 0x2306, 0x2306, 0x2306, 0x2306, 0x0606, 0x0606, 0x0302,
    0xFFFF, 0xFFFF, 0xFFFF, 0x0602, 0x2302, 0xFFFF, 0xFFFF, 0x0667,
    0x0667, 0x2302, 0xFFFF, 0xFFFF, 0x3232, 0x3232, 0x0808, 0x23AB,
    0x3404
];

// the lengths of a request and a response, from the address to the last byte before the CRC
void frame_lengths(const(ubyte)[] data, ushort fn_data, out ubyte request, out ubyte response)
{
    request = fn_data & 0xF;
    ubyte req_extra = (fn_data >> 4) & 0xF;
    response = (fn_data >> 8) & 0xF;
    ubyte res_extra = fn_data >> 12;
    if (req_extra && req_extra < data.length)
        request += data[req_extra];
    if (res_extra && res_extra < data.length)
        response += data[res_extra];
}

int parse_frame(const(ubyte)[] data, out ModbusFrameInfo frame_info)
{
    // RTU has no sync markers, so we need to get pretty creative to validate frames!
    // 1: packets are delimited by a 2-byte CRC, so any sequence of bytes where the running CRC is followed by 2 bytes with that value might be a frame...
    // 2: but 2-byte CRC's aren't good enough protection against false positives! (they appear semi-regularly), so...
    // 3:  a. we can exclude packets that start with an invalid function code
    //     b. we can exclude packets to the broadcast address (0), with a function code that can't broadcast
    //     c. we can then try and determine the expected packet length, and check for CRC only at the length offsets
    //     d. failing all that, we can crawl the buffer for a CRC...
    //     e. if we don't find a packet, repeat starting at the next BYTE...

    // ... losing stream sync might have a high computational cost!
    // we might determine that in practise it's superior to just drop the whole buffer and wait for new data which is probably aligned to the bitstream to arrive?

    // NOTE: it's also worth noting, that some of our stream validity checks exclude non-standard protocol...
    //       for instance, we exclude any function code that's not in the spec. What if an implementation invents their own function codes?
    //       maybe it should be an interface flag to control whether it accepts non-standard streams, and relax validation checking?

    if (data.length < 4) // @unlikely
        return 0;

    // check the address is in the valid range
    ubyte address = data[0];
    if (address >= 248 && address <= 255) // @unlikely
        return 0;
    frame_info.address = address;

    // frames must start with a valid function code...
    ubyte f = data[1];
    FunctionCode fc = cast(FunctionCode)(f & 0x7F);
    ushort fn_data = fc < function_lens.length ? function_lens[fc] : fc == 0x2B ? 0xFFFF : 0;
    if (fn_data == 0) // @unlikely
        return 0;
    frame_info.function_code = fc;

    // exceptions are always 3 bytes
    ubyte req_length = void;
    ubyte res_length = void;
    if (f & 0x80) // @unlikely
    {
        frame_info.frame_type = ModbusFrameType.response;
        req_length = 3;
        res_length = 3;
    }

    // zero bytes (broadcast address) are common in data streams, and if the function code can't broadcast, we can exclude this packet
    // NOTE: this can only catch 10 bad bytes in the second byte position... maybe not worth the if()?
//    else if (address == 0 && (fFlags & 2) == 0) // @unlikely
//    {
//        frameId.invalidFrame = true;
//        return false;
//    }

    // if the function code can determine the length...
    else if (fn_data != 0xFFFF) // @likely
    {
        frame_lengths(data, fn_data, req_length, res_length);
    }
    else
    {
        // function length can't be determined; scan for a CRC...

        // realistically, this is almost always a result of stream corruption...
        // and the implementation is quite a lot of code!
        const(ubyte)[] message = crawl_for_rtu(data);
        if (message != null)
            return cast(int)message.length - 2;
        return 0;
    }

    int fail_result = 0;
    if (req_length != res_length) // @likely
    {
        ubyte length = void, smaller_length = void;
        ModbusFrameType type = void, smaller_type = void;
        if (req_length > res_length)
        {
            length = req_length;
            smaller_length = res_length;
            type = ModbusFrameType.request;
            smaller_type = ModbusFrameType.response;
        }
        else
        {
            length = res_length;
            smaller_length = req_length;
            type = ModbusFrameType.response;
            smaller_type = ModbusFrameType.request;
        }

        if (data.length >= length + 2) // @likely
        {
            uint crc2 = data[0 .. length].modbus_crc_2(smaller_length);

            if ((crc2 >> 16) == (data[smaller_length] | cast(ushort)data[smaller_length + 1] << 8))
            {
                frame_info.frame_type = smaller_type;
                return smaller_length;
            }
            if ((crc2 & 0xFFFF) == (data[length] | cast(ushort)data[length + 1] << 8))
            {
                frame_info.frame_type = type;
                return length;
            }
            return 0;
        }
        else
        {
            fail_result = -1;
            req_length = smaller_length;
            frame_info.frame_type = smaller_type;
        }
    }

    // check we have enough data...
    if (data.length < req_length + 2) // @unlikely
        return -1;

    ushort crc = data[0 .. req_length].modbus_crc();

    if (crc == (data[req_length] | cast(ushort)data[req_length + 1] << 8))
    {
        return req_length;
    }

    return fail_result;
}


// `detecting`: noise may look like the start of a frame, so also accept a whole frame behind it that only frames follow
size_t parse_rtu(const(ubyte)[] data, out const(void)[] message, out ModbusFrameInfo frame_info, bool detecting = false)
{
    if (data.length < 4)
        return 0;

    // the stream might have corruption or noise, RTU frames could be anywhere, so we'll scan forward searching for the next frame...
    bool incomplete = false;
    for (size_t offset = 0; offset < data.length - 4; ++offset)
    {
        int length = parse_frame(data[offset .. data.length], frame_info);
        if (length < 0)
        {
            if (!detecting)
                return 0;
            incomplete = true;
        }
        if (length <= 0 || (incomplete && !only_rtu_follows(data[offset + length + 2 .. $])))
            continue;

        message = data[offset + 1 .. offset + length];
        return offset + length + 2;
    }

    return 0;
}

bool only_rtu_follows(const(ubyte)[] data)
{
    while (data.length >= 4)
    {
        ModbusFrameInfo info;
        int length = parse_frame(data, info);
        if (length <= 0)
            return length < 0;
        data = data[length + 2 .. $];
    }
    return true;
}

// with no CRC to go by, a frame behind noise must be as long as its function says, and only such frames may follow it
size_t find_tcp(const(ubyte)[] data, out const(void)[] message, out ModbusFrameInfo frame_info)
{
    if (size_t taken = parse_tcp(data, message, frame_info))
        return taken;
    foreach (offset; 1 .. data.length)
    {
        const(ubyte)[] rest = data[offset .. $];
        int length = tcp_length(rest);
        if (length <= 0)
            continue;
        while (length > 0 && rest.length)
        {
            rest = rest[length .. $];
            length = tcp_length(rest, true);
        }
        if (length != 0)
            return offset + parse_tcp(data[offset .. $], message, frame_info);
    }
    return 0;
}

// the length of the frame that starts the data, 0 if none does, or -1 if more data must tell
// `following`: behind another frame, the header is enough for a function that does not tell its length
int tcp_length(const(ubyte)[] data, bool following = false)
{
    import urt.util : min;

    foreach (b; data[0 .. min(data.length, 5)][min(data.length, 2) .. $])
    {
        if (b != 0)
            return 0;
    }
    if (data.length > 5 && (data[5] < 2 || data[5] == 255))
        return 0;
    if (data.length < 8)
        return -1;
    const ubyte f = data[7];
    const ushort fn_data = f & 0x80 ? 0x0303 : f < function_lens.length ? function_lens[f] : 0;
    const bool variable = fn_data == 0 || fn_data == 0xFFFF;
    if (variable && (!following || f == 0))
        return 0;
    const uint length = 6 + data[5];
    if (data.length < length)
        return -1;
    if (variable)
        return length;
    ubyte request, response;
    frame_lengths(data[6 .. length], fn_data, request, response);
    return data[5] == request || data[5] == response ? length : 0;
}

size_t parse_tcp(const(ubyte)[] data, out const(void)[] message, out ModbusFrameInfo frame_info)
{
    // Modbus TCP ADU: [TxID:2][ProtocolID:2=0][Length:2][UnitID:1][PDU:N]
    // Length field = bytes following the header = unit ID (1) + PDU length
    if (data.length < 8) // 6 MBAP header + unit ID + function code (min)
        return 0;

    if (data[2..4].bigEndianToNative!ushort != 0) // protocol identifier must be 0x0000
        return 0;

    ushort len = data[4..6].bigEndianToNative!ushort;
    if (len < 2 || len > 254) // unit ID + a PDU of 1 to 253 bytes
        return 0;

    const size_t frame_length = 6 + len;

    if (data.length < frame_length)
        return 0; // incomplete frame, wait for more data


    frame_info.has_sequence_number = true;
    frame_info.sequence_number = data[0..2].bigEndianToNative!ushort;
    frame_info.address = data[6];
    frame_info.frame_type = ModbusFrameType.response;

    ubyte fn = data[7];
    frame_info.function_code = cast(FunctionCode)(fn & 0x7F);

    message = data[7 .. frame_length]; // PDU only (skips unit ID)
    return frame_length;
}

static if (!is_tiny)
{
    // ':', two digits for each of the address, 253 PDU bytes and the LRC, then CR LF
    enum uint max_ascii_frame = 1 + 2 * 255 + 2;

    // decodes the message in place, over the digits of the frame it takes
    size_t parse_ascii(ubyte[] data, out const(void)[] message, out ModbusFrameInfo frame_info)
    {
        static ubyte digit(ubyte c)
            => cast(ubyte)((c & 0xF) + (c >> 6) * 9);

        for (size_t start = 0; start < data.length; ++start)
        {
            if (data[start] != ':')
                continue;
            ubyte[] text = data[start + 1 .. $];
            size_t digits = 0;
            while (digits < text.length && is_hex(text[digits]))
                ++digits;
            if (digits < 6 || digits > max_ascii_frame - 3 || (digits & 1) || text.length < digits + 2)
                continue;
            if (text[digits] != '\r' || text[digits + 1] != '\n')
                continue;

            ubyte lrc = 0;
            for (size_t i = 0; i < digits; i += 2)
                lrc += digit(text[i]) << 4 | digit(text[i + 1]);
            const ubyte address = cast(ubyte)(digit(text[0]) << 4 | digit(text[1]));
            if (lrc != 0 || address >= 248)
                continue;

            const size_t length = digits / 2 - 1;
            foreach (i; 0 .. length)
                text[i] = cast(ubyte)(digit(text[2 * i]) << 4 | digit(text[2 * i + 1]));

            const ubyte f = text[1];
            const ushort fn_data = f & 0x80 ? 0 : f < function_lens.length ? function_lens[f] : 0;
            if (f & 0x80)
                frame_info.frame_type = ModbusFrameType.response;
            else if (fn_data != 0 && fn_data != 0xFFFF)
            {
                ubyte request, response;
                frame_lengths(text[0 .. length], fn_data, request, response);
                if (request != response && length == request)
                    frame_info.frame_type = ModbusFrameType.request;
                else if (request != response && length == response)
                    frame_info.frame_type = ModbusFrameType.response;
            }
            frame_info.address = address;
            frame_info.function_code = cast(FunctionCode)(f & 0x7F);
            message = text[1 .. length];
            return start + 1 + digits + 2;
        }
        return 0;
    }
}

inout(ubyte)[] crawl_for_rtu(inout(ubyte)[] data, ushort* rcrc = null)
{
    alias modbus_crc_table = crc_table!(Algorithm.crc16_modbus);

//    if (data.length < 4)
//        return null;

    enum num_crc = 8;
    ushort[num_crc] found_crc = void;
    size_t[num_crc] found_crc_pos = void;
    int num_found_crc = 0;

    // crawl through the buffer accumulating a CRC and looking for the following bytes to match
    ushort crc = 0xFFFF;
    ushort next = data[0] | cast(ushort)data[1] << 8;
    size_t len = data.length < 256 ? data.length : 256;
    for (size_t pos = 2; pos < len; )
    {
        ubyte index = (next & 0xFF) ^ cast(ubyte)crc;
        crc = (crc >> 8) ^ modbus_crc_table[index];

        // get the next word in sequence
        next = next >> 8 | cast(ushort)data[pos++] << 8;

        // if the running CRC matches the next word, we probably have an RTU packet delimiter
        if (crc == next)
        {
            found_crc[num_found_crc] = crc;
            found_crc_pos[num_found_crc++] = pos;
            if (num_found_crc == num_crc)
                break;
        }
    }

    if (num_found_crc > 0)
    {
        int best_match = 0;

        // TODO: this is a lot of code!
        // we should do some statistics to work out which conditions actually lead to better outcomes and compress the logic to only what is iecessary

        if (num_found_crc > 1)
        {
            // if we matched multiple CRC's in the buffer, then we need to work out which CRC is not a false-positive...
            int[num_crc] score;
            for (int i = 0; i < num_found_crc; ++i)
            {
                // if the CRC is at the end of the buffer, we have a single complete message, and that's a really good indicator
                if (found_crc_pos[i] == data.length)
                    score[i] += 10;
                else if (found_crc_pos[i] <= data.length - 2)
                {
                    // we can check the bytes following the CRC appear to begin a new message...
                    // confirm the function code is valid
                    if (valid_function_code(cast(FunctionCode)data[found_crc_pos[i] + 1]))
                        score[i] += 5;
                    // we can also give a nudge if the address looks plausible
                    ubyte addr = data[found_crc_pos[i]];
                    if (addr <= 247)
                    {
                        if (addr == 0)
                            score[i] += 1; // broadcast address is unlikely
                        else if (addr <= 4 || addr >= 245)
                            score[i] += 3; // very small or very big addresses are more likely
                        else
                            score[i] += 2;
                    }
                }
            }
            for (int i = 1; i < num_found_crc; ++i)
            {
                if (score[i] > score[i - 1])
                    best_match = i;
            }
        }

        if (rcrc)
            *rcrc = found_crc[best_match];
        return data[0 .. found_crc_pos[best_match]];
    }

    // didn't find anything...
    return null;
}

bool valid_function_code(FunctionCode function_code)
{
    if (function_code & 0x80)
        function_code ^= 0x80;

    version (X86_64) // TODO: use something more general!
    {
        enum ulong valid_codes = 0b10000000000000000001111100111001100111111110;
        if (function_code >= 64) // TODO: REMOVE THIS LINE (DMD BUG!)
            return false;       // TODO: REMOVE THIS LINE (DMD BUG!)
        return ((1uL << function_code) & valid_codes) != 0;
    }
    else
    {
        enum uint valid_codes = 0b1111100111001100111111110;
        if (function_code >= 25) // highest bit in valid_codes is 24; codes above are only MEI
            return function_code == FunctionCode.mei;
        return ((1u << function_code) & valid_codes) != 0;
    }
}

unittest
{
    import urt.mem.pagepool : page_category, page_free;
    import router.stream.memory : MemoryMode, MemoryStream;

    ubyte[253] bytes;
    StackPacket lent;
    lent.init!ModbusFrame(bytes[]);
    static immutable ubyte[2][2] rtu_and_mbap = [ [1, 2], [modbus_frame_headroom, 0] ];
    foreach (ref room; rtu_and_mbap)
    {
        Packet*[2] requests = [ alloc_packet!ModbusFrame(253, modbus_frame_headroom), packet_keep(&lent.packet, modbus_frame_headroom) ];
        foreach (request; requests)
        {
            const(void)* pdu = request.data.ptr;
            Page* frame = packet_page(request, room[0], room[1]);
            assert(frame.data.ptr is pdu - room[0] && page_category(frame) == 0, "a maximum-size request, built or kept from a lent one, is framed in place in the smallest page class");
            page_free(frame);
        }
    }

    static struct Probe
    {
        uint delivered;
        MessageState[256] state;
    nothrow @nogc:
        void packet(const(Packet)*, BaseInterface, PacketDirection, void*)
        {
            ++delivered;
        }
        void status(int tag, MessageState s)
        {
            state[cast(ubyte)tag] = s;
        }
    }

    foreach (simultaneous; [false, true])
    {
        MemoryStream wire = Collection!MemoryStream().alloc("modbus-correlation-wire");
        Collection!MemoryStream().add(wire);
        wire.tx_mode = MemoryMode.dynamic;
        ModbusInterface iface = Collection!ModbusInterface().alloc("modbus-correlation");
        Collection!ModbusInterface().add(iface);
        iface.master = true;
        if (simultaneous)
            iface.protocol = ModbusProtocol.tcp;
        else
            iface._protocol = ModbusProtocol.tcp;
        iface.stream = wire;
        Collection!Stream().update_all();
        Collection!BaseInterface().update_all();
        assert(iface.running && iface._support_simultaneous_requests == simultaneous);

        Probe probe;
        PacketFilter filter = PacketFilter(type: PacketType.modbus);
        iface.subscribe(&probe.packet, filter);

        ubyte submit(ubyte unit)
        {
            immutable ubyte[5] read = [ FunctionCode.read_holding_registers, 0x9C, 0x40, 0x00, 0x02 ];
            StackPacket request;
            request.init!ModbusFrame(read[]);
            int tag = iface._queue.enqueue(&request.packet, &iface.on_frame_complete);
            assert(tag > 0);
            iface._pending ~= ModbusInterface.PendingModbus(local_server_address: unit, tag: cast(ubyte)tag, callback: &probe.status);
            return cast(ubyte)tag;
        }

        void reply(ushort id, ubyte unit)
        {
            ubyte[13] frame = [ 0, 0, 0, 0, 0, 7, unit, FunctionCode.read_holding_registers, 4, 0x53, 0x75, 0x6E, 0x53 ];
            frame[0 .. 2] = id.nativeToBigEndian;
            iface.incoming_bytes(wire, frame[], getTime());
        }

        ubyte live = submit(0);
        iface.send_queued_messages();
        assert(iface._queue.find_in_flight(live));

        reply(0x0100 | live, 0);
        assert(probe.delivered == 0 && iface.pending(live));

        ubyte queued = submit(0);
        reply(queued, 0);
        assert(probe.delivered == 0 && probe.state[queued] != MessageState.complete && iface.pending(queued));

        reply(live, 0);
        assert(probe.delivered == 1 && probe.state[live] == MessageState.complete && !iface.pending(live));
        assert(iface._queue.find_in_flight(queued));
        reply(queued, 0);
        assert(probe.delivered == 2 && probe.state[queued] == MessageState.complete);

        // a reply naming a mapped unit needs the protocol module, which unittests run without; unit 0 skips that lookup
        ubyte other = submit(5);
        iface.send_queued_messages();
        reply(other, 0);
        assert(probe.delivered == 2 && probe.state[other] == MessageState.in_flight);
        assert(iface._queue.find_in_flight(other) && iface.pending(other));
        iface._queue.complete(other);
        assert(probe.state[other] == MessageState.complete && iface._pending.empty);

        iface.destroy();
        wire.destroy();
        Collection!BaseInterface().update_all();
        Collection!Stream().update_all();
    }
}

unittest
{
    import router.stream.memory : MemoryMode, MemoryStream;

    static struct Receiver
    {
        uint count;
        const(void)* expected_start;
        bool same;
        ubyte[260] pdus;
        size_t length;
    nothrow @nogc:
        void packet(const(Packet)* p, BaseInterface, PacketDirection, void*)
        {
            ++count;
            const(ubyte)[] pdu = cast(const(ubyte)[])p.data;
            same = pdu.ptr == expected_start;
            pdus[length .. length + pdu.length] = pdu[];
            length += pdu.length;
        }
    }

    static void receive(bool test_pages = false)(ModbusProtocol expected, uint count, const(ubyte)[] pdus, scope const(ubyte)[][] reads...)
    {
        MemoryStream wire = Collection!MemoryStream().alloc("modbus-noise-wire");
        Collection!MemoryStream().add(wire);
        wire.tx_mode = MemoryMode.dynamic;
        ModbusInterface iface = Collection!ModbusInterface().alloc("modbus-noise");
        Collection!ModbusInterface().add(iface);
        iface.stream = wire;
        Collection!Stream().update_all();
        Collection!BaseInterface().update_all();
        Receiver receiver;
        iface.subscribe(&receiver.packet, PacketFilter(type: PacketType.modbus));
        foreach (read; reads)
            iface.incoming_bytes(wire, read, getTime());
        assert(iface.protocol == expected);
        assert(receiver.count == count && receiver.pdus[0 .. receiver.length] == pdus);
        assert(count == 0 || iface._tail.length == 0);
        static if (test_pages)
        {
            import urt.mem.pagepool : page_alloc;
            foreach (room; [0, Packet.sizeof + 28])
            {
                Page* page = page_alloc(8, 1, room);
                (cast(ubyte[])page.data)[] = reads[0][];
                receiver.expected_start = page.data.ptr + 1;
                iface.incoming_page(wire, page, getTime());
                assert(receiver.same == (room != 0));
                assert(receiver.pdus[receiver.length - pdus.length .. receiver.length] == pdus);
            }
            assert(receiver.count == 3);
        }
        iface.destroy();
        wire.destroy();
        Collection!BaseInterface().update_all();
        Collection!Stream().update_all();
    }

    static immutable ubyte[8] rtu = [1, 3, 0, 0, 0, 1, 0x84, 0x0A];
    static immutable ubyte[12] tcp = [0, 9, 0, 0, 0, 6, 1, 3, 0, 0, 0, 1];
    static immutable ubyte[10] pdus = [3, 0, 0, 0, 1, 3, 0, 0, 0, 1];
    receive!true(ModbusProtocol.rtu, 1, rtu[1 .. 6], rtu[]);
    static immutable ubyte[][5] noise = [[0x55], [0x55, 0xAA, 0x01], [0x55, 0xAA, 0x01, 0xFF, 0x7E], [0x11, 0x03, 0x7F], [0, 0, 0, 0, 0, 0, 0, 0, 0]];
    ubyte[300] buffer;
    foreach (junk; noise)
    {
        receive(ModbusProtocol.unknown, 0, null, junk);
        foreach (tcp_frame; [false, true])
        {
            const(ubyte)[] frame = tcp_frame ? tcp[] : rtu[];
            ModbusProtocol expected = tcp_frame ? ModbusProtocol.tcp : ModbusProtocol.rtu;
            buffer[0 .. junk.length] = junk;
            foreach (count; 1 .. 3)
            {
                size_t length = junk.length + count * frame.length;
                buffer[length - frame.length .. length] = frame;
                receive(expected, count, pdus[0 .. count * 5], buffer[0 .. length]);
                foreach (split; 1 .. length)
                    receive(expected, count, pdus[0 .. count * 5], buffer[0 .. split], buffer[split .. length]);
                foreach (split; 1 .. frame.length)
                    receive(expected, count, pdus[0 .. count * 5], junk, buffer[junk.length .. length - split], buffer[length - split .. length]);
            }
        }
    }

    // a frame with a function that does not tell its length may follow the recovered one
    static immutable ubyte[24] mixed = [0x55, 0, 9, 0, 0, 0, 6, 1, 3, 0, 0, 0, 1, 0, 10, 0, 0, 0, 5, 1, 0x2B, 0x0E, 1, 0];
    static immutable ubyte[9] mixed_pdus = [3, 0, 0, 0, 1, 0x2B, 0x0E, 1, 0];
    receive(ModbusProtocol.tcp, 2, mixed_pdus, mixed);
    foreach (split; 1 .. mixed.length)
        receive(ModbusProtocol.tcp, 2, mixed_pdus, mixed[0 .. split], mixed[split .. $]);

    // a long response split anywhere arrives whole
    static immutable ubyte[3] head = [1, 3, 250];
    buffer[0 .. 3] = head[];
    foreach (i, ref b; buffer[3 .. 253])
        b = cast(ubyte)(i * 7);
    buffer[253 .. 255][0 .. 2] = buffer[0 .. 253].modbus_crc().nativeToLittleEndian;
    foreach (split; 1 .. 255)
        receive(ModbusProtocol.rtu, 1, buffer[1 .. 253], buffer[0 .. split], buffer[split .. 255]);
}

unittest
{
    // a function whose length only the CRC tells: no part of the CRC is delivered, nor the next frame's start eaten
    ubyte[15] data = [1, 0x2B, 0x0E, 1, 0, 0, 0, 1, 3, 0, 0, 0, 1, 0x84, 0x0A];
    data[5 .. 7][0 .. 2] = data[0 .. 5].modbus_crc().nativeToLittleEndian;
    const(void)[] message;
    ModbusFrameInfo info;
    assert(parse_rtu(data[], message, info) == 7 && cast(const(ubyte)[])message == data[1 .. 5]);
    assert(parse_rtu(data[7 .. $], message, info) == 8 && cast(const(ubyte)[])message == data[8 .. 13]);
}

static if (!is_tiny)
unittest
{
    import router.stream.memory : MemoryMode, MemoryStream;

    // the read request and its LRC are the worked example of the Modbus over serial line specification
    static immutable ubyte[] request = cast(immutable(ubyte)[])":010300000001FB\r\n";
    static immutable ubyte[5] request_pdu = [3, 0, 0, 0, 1];
    static immutable ubyte[2] exception_pdu = [0x83, 2];

    ubyte[64] buffer = void;
    const(void)[] message;
    ModbusFrameInfo info;
    size_t parse(scope const(char)[] text)
    {
        buffer[0 .. text.length] = cast(const(ubyte)[])text;
        return parse_ascii(buffer[0 .. text.length], message, info);
    }
    assert(parse(":010300000001FB\r\n") == 17 && cast(const(ubyte)[])message == request_pdu[] && info.address == 1);
    assert(info.frame_type == ModbusFrameType.request && info.function_code == FunctionCode.read_holding_registers);
    assert(parse(":010304000a000be3\r\n") == 19 && info.frame_type == ModbusFrameType.response && message.length == 6);
    assert(parse(":0183027A\r\n") == 11 && info.frame_type == ModbusFrameType.response && cast(const(ubyte)[])message == exception_pdu[]);
    assert(parse("x:0103:010300000001FB\r\n") == 23 && cast(const(ubyte)[])message == request_pdu[]);
    static immutable string[7] bad_frames = [":010300000001FC\r\n", ":010300000001FB\n\n", ":01030000001FB\r\n", ":F8030000000104\r\n", ":01FF\r\n", "010300000001FB\r\n", ":\r\n"];
    foreach (bad; bad_frames)
        assert(parse(bad) == 0);

    static struct Receiver
    {
        uint count;
        ubyte[253] pdu;
        size_t length;
    nothrow @nogc:
        void packet(const(Packet)* p, BaseInterface, PacketDirection, void*)
        {
            ++count;
            length = p.data.length;
            pdu[0 .. length] = cast(const(ubyte)[])p.data;
        }
    }

    // what is sent arrives, whether the framing is set or detected, and wherever the bytes are split
    ubyte[253] largest = void;
    largest[0] = 3;
    largest[1] = 250;
    foreach (i, ref b; largest[2 .. $])
        b = cast(ubyte)(i * 7);
    const(ubyte)[][3] pdus = [request_pdu[], largest[0 .. 252], largest[]];
    foreach (pdu; pdus)
    {
        foreach (detect; [false, true])
        {
            MemoryStream wire = Collection!MemoryStream().alloc("modbus-ascii-wire");
            Collection!MemoryStream().add(wire);
            wire.tx_mode = MemoryMode.dynamic;
            ModbusInterface iface = Collection!ModbusInterface().alloc("modbus-ascii");
            Collection!ModbusInterface().add(iface);
            iface.protocol = ModbusProtocol.ascii;
            iface.stream = wire;
            Collection!Stream().update_all();
            Collection!BaseInterface().update_all();
            Receiver receiver;
            iface.subscribe(&receiver.packet, PacketFilter(type: PacketType.modbus));

            StackPacket packet;
            packet.init!ModbusFrame(pdu);
            assert(iface.frame_and_send(1, packet_keep(&packet.packet, modbus_frame_headroom)) >= 0);
            Collection!Stream().update_all();
            Array!ubyte sent;
            sent ~= cast(const(ubyte)[])wire.captured;
            assert(sent.length == 2 * pdu.length + 7);
            assert(pdu.length != 5 || sent[] == request);

            foreach (split; 0 .. sent.length)
            {
                if (detect)
                    iface._protocol = ModbusProtocol.unknown;
                iface._awaited_function = 0;
                receiver.count = 0;
                iface.incoming_bytes(wire, "\r\n:01", getTime());
                iface.incoming_bytes(wire, sent[0 .. split], getTime());
                iface.incoming_bytes(wire, sent[split .. $], getTime());
                assert(iface.protocol == ModbusProtocol.ascii && iface._tail.length == 0);
                assert(receiver.count == 1 && receiver.pdu[0 .. receiver.length] == pdu);
            }
            iface.destroy();
            wire.destroy();
            Collection!BaseInterface().update_all();
            Collection!Stream().update_all();
        }
    }
}

unittest
{
    import router.stream.memory : MemoryMode, MemoryStream;

    // a write and its reply look the same: a server takes each write as a request, a listener sees who sent what
    static struct Peer
    {
        ModbusInterface iface;
        bool serve;
        uint requests, responses;
    nothrow @nogc:
        void packet(const(Packet)* p, BaseInterface, PacketDirection, void*)
        {
            ref const ModbusFrame hdr = p.hdr!ModbusFrame();
            if (hdr.type == ModbusFrameType.response)
                ++responses;
            else
            {
                assert(hdr.type == ModbusFrameType.request && hdr.dst_address == 1);
                ++requests;
                if (serve)
                {
                    Packet* reply = alloc_packet!ModbusFrame(p.data.length, modbus_frame_headroom);
                    (cast(ubyte[])reply.payload)[] = cast(const(ubyte)[])p.data;
                    ref ModbusFrame r = reply.hdr!ModbusFrame();
                    r = hdr;
                    r.type = ModbusFrameType.response;
                    r.src_address = hdr.dst_address;
                    r.dst_address = hdr.src_address;
                    assert(iface.forward(reply) >= 0);
                }
            }
        }
    }

    static immutable ubyte[8] rtu_write = [1, 6, 0, 1, 0, 3, 0x98, 0x0B];
    static immutable ubyte[8] rtu_other = [1, 6, 0, 2, 0, 3, 0x68, 0x0B];
    static immutable ubyte[] ascii_write = cast(immutable(ubyte)[])":010600010003F5\r\n";
    static immutable ubyte[] ascii_other = cast(immutable(ubyte)[])":010600020003F4\r\n";
    const(ubyte)[][2][2] writes = [[rtu_write[], rtu_other[]], [ascii_write, ascii_other]];
    foreach (framing, ref pair; writes)
    {
        static if (is_tiny)
        {
            if (framing == 1)
                break;
        }
        foreach (serve; [false, true])
        {
            MemoryStream wire = Collection!MemoryStream().alloc("modbus-write-wire");
            Collection!MemoryStream().add(wire);
            wire.tx_mode = MemoryMode.dynamic;
            ModbusInterface iface = Collection!ModbusInterface().alloc("modbus-write");
            Collection!ModbusInterface().add(iface);
            iface.protocol = cast(ModbusProtocol)(framing * 2);
            iface.stream = wire;
            Collection!Stream().update_all();
            Collection!BaseInterface().update_all();
            Peer peer = Peer(iface, serve);
            iface.subscribe(&peer.packet, PacketFilter(type: PacketType.modbus, direction: PacketDirection.incoming));

            MonoTime now = getTime();
            if (serve)
            {
                // the first frame, the same again at once, and after a silence
                foreach (i, pause; [0, 10, 60_000])
                {
                    now += pause.msecs;
                    iface.incoming_bytes(wire, pair[0], now);
                    assert(peer.requests == i + 1 && peer.responses == 0);
                    Collection!Stream().update_all();
                    assert(wire.captured.length == (i + 1) * pair[0].length && wire.captured[$ - pair[0].length .. $] == pair[0]);
                }
            }
            else
            {
                iface.incoming_bytes(wire, pair[0], now);
                iface.incoming_bytes(wire, pair[0], now + 10.msecs);
                assert(peer.requests == 1 && peer.responses == 1);
                // unanswered, then a different write, its reply, and a retry after a silence
                iface.incoming_bytes(wire, pair[0], now + 20.msecs);
                iface.incoming_bytes(wire, pair[1], now + 30.msecs);
                assert(peer.requests == 3 && peer.responses == 1);
                iface.incoming_bytes(wire, pair[1], now + 40.msecs);
                assert(peer.requests == 3 && peer.responses == 2);
                iface.incoming_bytes(wire, pair[0], now + 50.msecs);
                iface.incoming_bytes(wire, pair[0], now + 60_000.msecs);
                assert(peer.requests == 5 && peer.responses == 2);
            }
            iface.destroy();
            wire.destroy();
            Collection!BaseInterface().update_all();
            Collection!Stream().update_all();
        }
    }
}

version (Tiny)
unittest
{
    import urt.variant : Variant;
    import manager.console.collection_commands : add_collection_commands;
    import manager.console.console : Console;
    import manager.console.session : Session, StringSession;
    import router.stream.memory : MemoryStream;

    Console* console = alloc!Console(null, StringLit!"test.modbus-config");
    scope(exit) free(console);
    add_collection_commands(*console, console.create_scope(ModbusInterface.path), Collection!ModbusInterface()._base);
    StringSession session = console.createSession!StringSession();
    MemoryStream wire = Collection!MemoryStream().alloc("modbus-config-wire");
    Collection!MemoryStream().add(wire);

    Variant result;
    console.execute(session, "/interface/modbus add name=modbus-old stream=modbus-config-wire protocol=ascii", result);
    assert(session.getOutput().contains("protocol=ascii"));
    assert(!Collection!ModbusInterface().get("modbus-old"));

    wire.destroy();
    console.destroy_session(session);
    Collection!Session().update_all();
    Collection!BaseInterface().update_all();
    Collection!Stream().update_all();
}


unittest
{
    import urt.mem.pagepool : page_alloc, page_pool_stats, page_pool_num_categories;
    import router.stream.memory : MemoryMode, MemoryStream;
    static uint in_use()
    {
        uint n;
        foreach (i; 0 .. page_pool_num_categories())
            n += page_pool_stats(cast(ubyte)i).pages_in_use;
        return n;
    }
    static struct Receiver
    {
        uint count;
        ubyte[25] got;
        size_t length;
    nothrow @nogc:
        void packet(const(Packet)* p, BaseInterface, PacketDirection, void*)
        {
            ++count;
            const d = cast(const(ubyte)[])p.data;
            got[length .. length + d.length] = d[];
            length += d.length;
        }
    }
    static immutable ubyte[8] rtu = [1, 3, 0, 0, 0, 1, 0x84, 0x0A];
    MemoryStream wire = Collection!MemoryStream().alloc("rtu-page-wire");
    Collection!MemoryStream().add(wire);
    wire.tx_mode = MemoryMode.dynamic;
    foreach (master; [false, true])
    {
        ModbusInterface iface = Collection!ModbusInterface().alloc("rtu-page");
        Collection!ModbusInterface().add(iface);
        iface.protocol = ModbusProtocol.rtu;
        iface.master = master;
        iface.stream = wire;
        Collection!Stream().update_all();
        Collection!BaseInterface().update_all();
        assert(iface.running);
        Receiver r;
        iface.subscribe(&r.packet, PacketFilter(type: PacketType.modbus));
        ubyte[25] two = void;
        two[0 .. 8] = rtu;
        two[8 .. 16] = rtu;
        two[16] = 0x55;
        two[17 .. 25] = rtu;
        void feed(const(ubyte)[] bytes, size_t room)
        {
            Page* page = page_alloc(bytes.length, 1, room);
            (cast(ubyte[])page.data)[] = bytes[];
            iface.incoming_page(wire, page, getTime());
        }
        const before = in_use();
        foreach (room; [size_t(0), 40, Packet.sizeof - 1, Packet.sizeof, Packet.sizeof + 1, Packet.sizeof + 28, 128])
        {
            r = Receiver.init;
            feed(two[0 .. 8], room);
            feed(two[0 .. 3], room);
            feed(two[3 .. 8], room);
            feed(two[0 .. 16], room);
            feed(two[16 .. 25], room);
            // a response from an unknown unit is dropped by a master
            assert(master ? r.count == 0 : r.count == 5);
            assert(iface._tail.length == 0);
            foreach (i; 0 .. r.count)
                assert(r.got[i * 5 .. i * 5 + 5] == rtu[1 .. 6]);
            assert(in_use() == before);
        }
        iface.destroy();
        Collection!BaseInterface().update_all();
    }
    wire.destroy();
    Collection!Stream().update_all();
}
