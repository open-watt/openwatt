module protocol.modbus.iface;

version (modbus):

import urt.array;
import urt.conv;
import urt.crc;
import urt.endian;
import urt.inet;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.pagepool : Page;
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
static if (has!"mstp")
{
    import router.iface.mstp : MstpFrame, MstpType, MstpReceiver, MstpManager;
    import router.iface.mstp_port : MstpPort, MstpBus;
}
private enum mstpIP = has!"mstp" && has!"sixlowpan";
static if (mstpIP)
{
    import protocol.ip.address : IPv6Address;
    import router.iface.sixlowpan;
    import router.iface.mstp : MstpIP;
}
import router.stream;

//version = DebugModbusMessageFlow;

alias modbus_crc = calculate_crc!(Algorithm.crc16_modbus);
alias modbus_crc_2 = calculate_crc_2!(Algorithm.crc16_modbus);

// the widest head a frame takes in front of its PDU: the MBAP header
enum ubyte modbus_frame_headroom = 7;

nothrow @nogc:


enum ModbusProtocol : byte
{
    unknown = -1,
    rtu,
    tcp,
    ascii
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

    static if (has!"mstp")
    {
        alias SharedProperties = AliasSeq!(Prop!("station", station), Prop!("bacnet", bacnet));

        ubyte station() const pure
            => _station;
        void station(ubyte value)
        {
            if (_station == value)
                return;
            _station = value;
            mark_set!(typeof(this), "station")();
            restart();
        }

        bool bacnet() const pure
            => _bacnet;
        void bacnet(bool value)
        {
            if (_bacnet == value)
                return;
            _bacnet = value;
            mark_set!(typeof(this), "bacnet")();
            restart();
        }
    }
    else
        alias SharedProperties = AliasSeq!();

    uint baud() const pure
        => _user_baud;
    void baud(uint value)
    {
        _user_baud = value;
        restart();
    }

    bool estimate_baud() const pure
        => _estimate_baud;
    void estimate_baud(bool value)
    {
        _estimate_baud = value;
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
                                     Prop!("master", master), SharedProperties);
    }
    else
        alias Properties = AliasSeq!(Prop!("stream", stream),
                                     Prop!("protocol", protocol),
                                     Prop!("master", master), SharedProperties);


    // API...

    final override void abort(int msg_handle, MessageState reason = MessageState.aborted)
    {
        debug assert(msg_handle > 0, "Invalid message handle");

        ubyte t = cast(ubyte)msg_handle;
        if (auto pm = t in _pending)
        {
            if (pm.callback)
                pm.callback(msg_handle, reason);
            _pending.remove(t);
        }
        _queue.abort(t);
    }

    final override MessageState msg_state(int msg_handle) const
    {
        if (cast(ubyte)msg_handle in _pending)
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
        static if (has!"mstp")
        {
            if (_bacnet || _station != 255)
            {
                if (!master || _protocol != ModbusProtocol.rtu || !_stream)
                    return false;
                return _station <= (_bacnet ? 127 : MstpFrame.rtuMax);
            }
        }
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

        static if (has!"mstp")
            if (!open_bus())
                return CompletionStatus.error;
        Stream s = active_stream();
        debug assert(s); // validate should prevent this!
        if (!_subscribed)
        {
            static if (has!"mstp")
            {
                if (s.rx_handler)
                {
                    _fail_reason = "stream already in use";
                    close_bus();
                    return CompletionStatus.error;
                }
            }
            s.rx_handler = &incoming_bytes;
            s.subscribe(&stream_state);
            _subscribed = true;
        }
        return s.running ? CompletionStatus.complete : CompletionStatus.continue_;
    }

    override void online()
    {
        super.online();
        static if (has!"mstp")
            start_bus();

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
                _baud_estimated = true;
            }
            else
            {
                uint baud = _user_baud != 0 ? _user_baud : _estimated_baud != 0 ? _estimated_baud : 9_600;
                compute_timing(baud);
                _gap_time_us = 0;
                _baud_estimated = _user_baud != 0 || _estimated_baud != 0;
            }
        }

        update_link_speed();

        _queue.init(_support_simultaneous_requests ? 8 : 1, 0, PCP.be, this);
        _queue.set_queue_timeout(_queue_timeout.msecs);
        _queue.set_transport_timeout(_request_timeout.msecs);
        static if (has!"mstp")
            arm_bus();
    }

    override CompletionStatus shutdown()
    {
        unsubscribe_stream();
        _sequence_number = 0;
        _expect_message_type = ModbusFrameType.unknown;
        _last_receive_event = MonoTime();
        _baud_estimated = false;
        _tail_bytes = 0;

        foreach (kvp; _pending[])
        {
            if (kvp.value.callback)
                kvp.value.callback(kvp.key, MessageState.aborted);
        }
        _pending.clear();
        _queue.abort_all();
        static if (has!"mstp")
            close_bus();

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

        // estimate remote baud rate for TCP bridges after collecting stats
        if (_estimate_baud && !_baud_estimated && !_support_simultaneous_requests && _status.tx_packets >= 20)
            estimate_remote_baud();

        send_queued_messages();
    }

    override int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null) nothrow @nogc
    {
        static if (mstpIP)
        {
            if (_bus && packet.type == PacketType._6lowpan)
            {
                if (!_bus.ip.enqueue(packet, _bacnet))
                    return drop_tx(packet);
                arm_bus();
                return 0;
            }
            if (_bus && packet.length > 253)
                return drop_tx(packet);
        }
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

            PendingModbus pending = { request_from_address: hdr.src_address, sequence_number: hdr.sequence_number, local_server_address: local_address, callback: callback };
            int tag = _queue.enqueue(packet, &on_frame_complete, null, modbus_frame_headroom);
            if (tag < 0)
            {
                log.debug_("tx-drop: queue full");
                add_tx_drop();
                return -1;
            }

            _pending[cast(ubyte)tag] = pending;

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
            return frame_and_send(wire_address, packet, hdr.sequence_number);
        }
    }

    override ushort pcap_type() const
        => 147; // DLT_USER

    override void pcap_write(const(Packet)* packet, PacketDirection dir, scope void delegate(const void[] packetData) nothrow @nogc sink) const
    {
        if (packet.type != PacketType.modbus)
            return;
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
    static if (has!"mstp")
    {
        mixin MstpPort!true;
        bool _bacnet;
    }
    bool _is_bus_master;
    bool _support_simultaneous_requests = false;
    uint _request_timeout = 800;   // ms - computed from baud rate in startup()
    uint _queue_timeout = 2500;    // ms - computed from baud rate in startup()
    uint _gap_time_us = 4000;      // microseconds - computed from baud rate in startup()
    uint _user_baud;               // explicit remote baud rate (0 = not set)
    uint _estimated_baud;          // estimated remote baud rate for TCP bridges
    bool _estimate_baud;           // enable auto-estimation of remote baud rate
    bool _baud_estimated;
    MonoTime _last_receive_event;

    // bus master: message queue and pending metadata
    PriorityPacketQueue _queue;
    Map!(ubyte, PendingModbus) _pending;

    // if we are not the bus master
    package(router.iface) ubyte _master_address;
    ushort _sequence_number;
    ModbusFrameType _expect_message_type = ModbusFrameType.unknown;

    ubyte[260] _tail;
    ushort _tail_bytes;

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

    void incoming_bytes(Stream source, const(void)[] data, MonoTime rx_time)
    {
        scope (exit)
        {
            static if (has!"mstp")
                arm_bus();
        }
        const(ubyte)[] src = cast(const(ubyte)[])data;
        static if (has!"mstp")
        {
            if (_bus)
            {
                if (rx_time - _last_receive_event >= _gap_time_us.usecs)
                {
                    _tail_bytes = 0;
                    if (_bus.receiver)
                        _bus.receiver.reset();
                }
                _last_receive_event = rx_time;
                _bus.manager.activity(rx_time);
            }
        }

        ubyte[1024] buffer = void;
        size_t length = _tail_bytes;
        if (_tail_bytes)
            buffer[0 .. _tail_bytes] = _tail[0 .. _tail_bytes];
        _tail_bytes = 0;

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

                static if (has!"mstp")
                {
                    if (_bus)
                    {
                        auto chunk = buffer[offset .. length];
                        if (_bus.receiver && (_bus.receiver.partial || (chunk.length >= 2 && chunk[0] == 0x55 && chunk[1] == 0xFF)))
                        {
                            MstpFrame frame;
                            auto result = _bus.receiver.push(buffer[offset++], frame);
                            if (result == MstpReceiver.Result.complete)
                                shared_frame(frame, rx_time);
                            else if (result == MstpReceiver.Result.invalid)
                                add_rx_drop();
                            continue;
                        }
                        if (!_bus.receiver && MstpFrame.rtuSize(chunk))
                        {
                            size_t n = MstpFrame.rtuSize(chunk);
                            if (chunk.length < n)
                            {
                                memmove(buffer.ptr, buffer.ptr + offset, chunk.length);
                                length = chunk.length;
                                partial = true;
                                break;
                            }
                            MstpFrame frame;
                            if (frame.decodeRTU(chunk[0 .. n]))
                                shared_frame(frame, rx_time);
                            else
                            {
                                add_rx_drop();
                                static if (mstpIP)
                                    if (!_bus.manager.duplicate && !_queue.in_flight_count)
                                        _bus.ip.damagedTail(chunk[0 .. n], _station, _bus.manager.holder, rx_time, _request_timeout);
                            }
                            offset += n;
                            continue;
                        }
                    }
                }
                final switch (protocol)
                {
                    case ModbusProtocol.unknown:
                        taken = parse_rtu(buffer[offset .. length], message, frame_info);
                        if (taken > 0)
                        {
                            protocol = ModbusProtocol.rtu;
                            goto set_running;
                        }
                        taken = parse_tcp(buffer[offset .. length], message, frame_info);
                        if (taken > 0)
                        {
                            protocol = ModbusProtocol.tcp;
                            goto set_running;
                        }
                        taken = parse_ascii(buffer[offset .. length], message, frame_info);
                        if (taken > 0)
                        {
                            protocol = ModbusProtocol.ascii;
                            goto set_running;
                        }
                        // TODO: when should we fail? initial test might fail if we haven't received enough bytes yet....
                        restart();
                        return;
                    case ModbusProtocol.rtu:
                        taken = parse_rtu(buffer[offset .. length], message, frame_info);
                        break;
                    case ModbusProtocol.tcp:
                        taken = parse_tcp(buffer[offset .. length], message, frame_info);
                        break;
                    case ModbusProtocol.ascii:
                        taken = parse_ascii(buffer[offset .. length], message, frame_info);
                        break;
                    set_running:
                        set_state(State.running);
                        break;
                }

                if (taken == 0)
                {
                    // split packet; keep at most one message worth at the front
                    import urt.util : min;
                    size_t remain = length - offset;
                    size_t keep = min(remain, 259);
                    size_t trunc = remain - keep;
                    memmove(buffer.ptr, buffer.ptr + offset + trunc, keep);
                    length = keep;
                    partial = true;
                    break;
                }
                offset += taken;
                static if (has!"mstp")
                    if (_bus && !_queue.in_flight_count)
                    {
                        if (_bus.manager.state == MstpManager.State.owner)
                            _bus.manager.failed(rx_time);
                        continue;
                    }
                incoming_frame(message, rx_time, frame_info);
            }
            if (!partial)
                length = 0;

            if (src.length == 0)
            {
                if (length)
                {
                    _tail[0 .. length] = buffer[0 .. length];
                    _tail_bytes = cast(ushort)length;
                }
                return;
            }
        }
    }

    int frame_and_send(ubyte address, Packet* packet, ushort tx_id = 0)
    {
        assert(protocol != ModbusProtocol.unknown, "Modbus protocol not specified");
        static immutable ubyte[3] head = [ 1, modbus_frame_headroom, 3 ];
        static immutable ubyte[3] tail = [ 2, 0, 4 ];
        size_t pdu_length = packet.data.length;
        Page* page = packet_page(packet, head[protocol], tail[protocol] + (protocol == ModbusProtocol.ascii ? pdu_length : 0), framing_site!__FUNCTION__);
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
            case ModbusProtocol.ascii:
                static void put_hex(char[] text, ubyte b)
                {
                    text[0] = hex_digits[b >> 4];
                    text[1] = hex_digits[b & 0xF];
                }
                char[] text = cast(char[])frame;
                ubyte lrc = address;
                for (size_t i = pdu_length; i-- > 0; )
                {
                    ubyte b = frame[3 + i];
                    lrc += b;
                    put_hex(text[3 + 2 * i .. $], b);
                }
                text[0] = ':';
                put_hex(text[1 .. $], address);
                put_hex(text[$ - 4 .. $], cast(ubyte)-lrc);
                text[$ - 2 .. $] = "\r\n";
        }

        return send_frame(active_stream(), page);
    }

    void send_queued_messages()
    {
        scope (exit)
        {
            static if (has!"mstp")
                arm_bus();
        }
        static if (has!"mstp")
            if (_bus && !has_turn(getTime()))
                return;
        if (!_support_simultaneous_requests && getTime() - _last_receive_event < _gap_time_us.usecs)
            return;

        for (QueuedFrame* frame = _queue.dequeue(); frame !is null; frame = _queue.dequeue())
        {
            ubyte tag = frame.tag;
            auto pm = tag in _pending;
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

            static if (has!"mstp")
                if (_bus)
                    _bus.manager.sent(getTime());
            if (pm.callback)
                pm.callback(tag, MessageState.in_flight);
        }
    }

    void on_frame_complete(int tag, MessageState state)
    {
        if (state != MessageState.complete && state != MessageState.in_flight)
            log.debug_("queue event: tag=", tag, " state=", cast(int)state);

        ubyte t = cast(ubyte)tag;
        if (auto pm = t in _pending)
        {
            if (pm.callback)
                pm.callback(tag, state);
            _pending.remove(t);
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
            return tag in _pending;
        }
        // RTU and ASCII carry no transaction id; at most one request is in flight
        foreach (kvp; _pending[])
        {
            if (_queue.find_in_flight(kvp.key))
            {
                tag = kvp.key;
                return &kvp.value();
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
        // max RTU frame = 256 bytes x 11 bits/char
        uint max_frame_us = 256 * 11 * (1_000_000 / baud);
        _request_timeout = max_frame_us * 2 / 1000 + 200;

        // queue timeout: full queue drain time + 1s safety margin
        uint single_tx_us = max_frame_us + _gap_time_us;
        _queue_timeout = 32 * (single_tx_us / 1000) + 1000;
    }

    void estimate_remote_baud()
    {
        if (_status.tx_packets < 20 || _status.avg_service_us == 0)
            return;

        uint avg_bytes = cast(uint)((_status.tx_bytes + _status.rx_bytes) / _status.tx_packets);
        if (avg_bytes == 0)
            return;

        // subtract estimated device processing overhead (5ms)
        uint serial_time_us = _status.avg_service_us > 5000 ? _status.avg_service_us - 5000 : _status.avg_service_us;
        if (serial_time_us == 0)
            return;

        uint estimated = avg_bytes * 11 * (1_000_000 / serial_time_us);

        // snap to nearest standard baud rate
        static immutable uint[8] standard_bauds = [1_200, 2_400, 4_800, 9_600, 19_200, 38_400, 57_600, 115_200];
        uint closest = standard_bauds[0];
        uint min_diff = uint.max;
        foreach (baud; standard_bauds)
        {
            uint diff = estimated > baud ? estimated - baud : baud - estimated;
            if (diff < min_diff)
            {
                min_diff = diff;
                closest = baud;
            }
        }

        _estimated_baud = closest;
        _baud_estimated = true;

        // recompute timeouts from estimated baud (but keep gap=0 for TCP)
        compute_timing(closest);
        _gap_time_us = 0;

        // TCP bridges add network latency on top of serial time;
        // increase transport timeout to avoid premature eviction
        _request_timeout = _request_timeout * 3 / 2;

        _queue.set_queue_timeout(_queue_timeout.msecs);
        _queue.set_transport_timeout(_request_timeout.msecs);

        update_link_speed();

        log.info("estimated remote baud rate: ", closest);
    }

    void update_link_speed()
    {
        import router.stream.serial : SerialStream;

        // across a bridge the far-side serial bus is the bottleneck and the transport rate would wildly
        // overstate it, so report only a baud we were told or measured; native Modbus/TCP has no serial
        // segment, and there the transport rate is the honest answer
        if (auto serial = dyn_cast!SerialStream(_stream))
            set_link_speed(serial.baud_rate);
        else if (_protocol != ModbusProtocol.tcp)
            set_link_speed(_user_baud != 0 ? _user_baud : _estimated_baud);
        else if (Stream s = active_stream())
            set_link_speed(s.tx_link_speed, s.rx_link_speed);
        else
            set_link_speed(0);
    }

    final void incoming_frame(const(void)[] message, MonoTime recvTime, ref ModbusFrameInfo frame_info)
    {
        debug assert(running, "Shouldn't receive packets while not running...?");

        // TODO: some debug logging of the incoming packet stream?
        version (DebugModbusMessageFlow)
            log.debug_("packet received: (", message.length, ")[ ", message[], " ]");

        // if we are the bus master, then we can only receive responses...
        ModbusFrameType type = _is_bus_master ? ModbusFrameType.response : frame_info.frame_type;
        if (type == ModbusFrameType.unknown && _expect_message_type != ModbusFrameType.unknown)
        {
            // if we haven't seen a packet for longer than the timeout interval, then we can't trust our guess
            if (recvTime - _last_receive_event > _request_timeout.msecs)
                _expect_message_type = ModbusFrameType.unknown;
            else
                type = _expect_message_type;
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
                    log.debug_("rx-drop: unknown local address ", frame_info.address, " on bus ", name[]);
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
        ref ModbusFrame hdr = p.init!ModbusFrame(message, recvTime);
        hdr.type = type;
        hdr.function_code = cast(ubyte)frame_info.function_code;

        if (_is_bus_master)
        {
            if (!_support_simultaneous_requests)
            {
                ubyte matched_tag;
                PendingModbus* pm = find_request(frame_info, matched_tag);
                if (pm is null)
                {
                    log.debug_("rx-drop: response but no in-flight request");
                    add_rx_drop();
                    return;
                }

                if (pm.local_server_address != frame_info.address)
                {
                    log.debug_("rx-drop: address mismatch (got ", frame_info.address, " expected ", pm.local_server_address, ")");
                    add_rx_drop();
                }
                else if (!validate_response_length(*pm, message))
                {
                    log.debug_("rx-drop: response length mismatch (late response after timeout?)");
                    add_rx_drop();
                }
                else
                {
                    hdr.src_address = address;
                    hdr.dst_address = pm.request_from_address;
                    hdr.sequence_number = pm.sequence_number;
                    incoming_packet(&p.packet);
                    _queue.complete(matched_tag, MessageState.complete);
                }

                send_queued_messages();
            }
            else
            {
                if (!frame_info.has_sequence_number)
                    assert(false);

                ubyte tag;
                PendingModbus* pm = find_request(frame_info, tag);

                if (pm !is null && pm.local_server_address == frame_info.address)
                {
                    hdr.src_address = address;
                    hdr.dst_address = pm.request_from_address;
                    hdr.sequence_number = pm.sequence_number;
                    incoming_packet(&p.packet);
                    _queue.complete(tag, MessageState.complete);
                }
                else
                {
                    log.debug_("rx-drop: no pending match for addr=", frame_info.address, " tag=", tag);
                    add_rx_drop();
                }

                send_queued_messages();
            }
        }
        else
        {
            if (type != ModbusFrameType.request)
            {
                if (type == ModbusFrameType.unknown)
                {
                    log.debug_("rx-drop: unknown modbus frame type, can't dispatch");
                    add_rx_drop();
                    return;
                }
            }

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

            incoming_packet(&p.packet);

            _expect_message_type = type == ModbusFrameType.request ? ModbusFrameType.response : ModbusFrameType.request;
        }
    }
}


private:

struct ModbusFrameInfo
{
    bool has_sequence_number;
    bool has_crc;
    ushort sequence_number;
    ushort crc;
    ModbusFrameType frame_type = ModbusFrameType.unknown;
    ubyte address;
    FunctionCode function_code;
    ExceptionCode exception_code = ExceptionCode.none;
}

__gshared immutable ushort[25] function_lens = [
    0x0000, 0x2306, 0x2306, 0x2306, 0x2306, 0x0606, 0x0606, 0x0302,
    0xFFFF, 0xFFFF, 0xFFFF, 0x0602, 0x2302, 0xFFFF, 0xFFFF, 0x0667,
    0x0667, 0x2302, 0xFFFF, 0xFFFF, 0x3232, 0x3232, 0x0808, 0x23AB,
    0x3404
];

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
    frame_info.has_crc = true;

    // exceptions are always 3 bytes
    ubyte req_length = void;
    ubyte res_length = void;
    if (f & 0x80) // @unlikely
    {
        frame_info.exception_code = cast(ExceptionCode)data[2];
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
        // TODO: we can instead load these bytes separately if the bit-shifting is worse than loads...
        req_length = fn_data & 0xF;
        ubyte req_extra = (fn_data >> 4) & 0xF;
        res_length = (fn_data >> 8) & 0xF;
        ubyte res_extra = fn_data >> 12;
        if (req_extra && req_extra < data.length)
            req_length += data[req_extra];
        if (res_extra)
            res_length += data[res_extra];
    }
    else
    {
        // function length can't be determined; scan for a CRC...

        // realistically, this is almost always a result of stream corruption...
        // and the implementation is quite a lot of code!
        const(ubyte)[] message = crawl_for_rtu(data, &frame_info.crc);
        if (message != null)
            return cast(int)message.length;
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
                frame_info.crc = crc2 >> 16;
                return smaller_length;
            }
            if ((crc2 & 0xFFFF) == (data[length] | cast(ushort)data[length + 1] << 8))
            {
                frame_info.frame_type = type;
                frame_info.crc = crc2 & 0xFFFF;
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
        frame_info.crc = crc;
        return req_length;
    }

    return fail_result;
}


size_t parse_rtu(const(ubyte)[] data, out const(void)[] message, out ModbusFrameInfo frame_info)
{
    if (data.length < 4)
        return 0;

    // the stream might have corruption or noise, RTU frames could be anywhere, so we'll scan forward searching for the next frame...
    size_t offset = 0;
    for (; offset < data.length - 4; ++offset)
    {
        int length = parse_frame(data[offset .. data.length], frame_info);
        if (length < 0)
            return 0;
        if (length == 0)
            continue;

        message = data[offset + 1 .. offset + length];
        return offset + length + 2;
    }

    // no packet was found in the stream... how odd!
    return 0;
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
    if (len < 2) // must have at least unit ID + function code
        return 0;

    const size_t frame_length = 6 + len;

    if (data.length < frame_length)
        return 0; // incomplete frame, wait for more data


    frame_info.has_sequence_number = true;
    frame_info.sequence_number = data[0..2].bigEndianToNative!ushort;
    frame_info.has_crc = false;
    frame_info.address = data[6];
    frame_info.frame_type = ModbusFrameType.response;

    ubyte fn = data[7];
    frame_info.function_code = cast(FunctionCode)(fn & 0x7F);
    if ((fn & 0x80) && len >= 3)
        frame_info.exception_code = cast(ExceptionCode)data[8];

    message = data[7 .. frame_length]; // PDU only (skips unit ID)
    return frame_length;
}

size_t parse_ascii(const(ubyte)[] data, out const(void)[] message, out ModbusFrameInfo frame_info)
{
    assert(false);
    return 0;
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

version (unittest)
version (mstp)
public void test_serial_claims(Stream serial, scope CompletionStatus delegate() nothrow @nogc acquire,
                        scope CompletionStatus delegate() nothrow @nogc release) nothrow @nogc
{
    auto plain = Collection!ModbusInterface().alloc("ordinary-rtu");
    Collection!ModbusInterface().add(plain);
    plain.master = true;
    plain.protocol = ModbusProtocol.rtu;
    plain.stream = serial;
    assert(acquire() == CompletionStatus.continue_);
    auto original = serial.rx_handler;
    assert(original && plain.startup() == CompletionStatus.error && serial.rx_handler is original);
    assert(release() == CompletionStatus.complete && !serial.rx_handler);
    assert(plain.startup() == CompletionStatus.continue_);
    assert(acquire() == CompletionStatus.error && serial.rx_handler is &plain.incoming_bytes);
    assert(plain.shutdown() == CompletionStatus.complete && !serial.rx_handler);
    assert(acquire() == CompletionStatus.continue_);
    assert(release() == CompletionStatus.complete && !serial.rx_handler);
    plain.destroy();
}

version (mstp)
unittest
{
    import router.stream.serial : SerialStream;
    auto serial = Collection!SerialStream().alloc("shared-offline");
    Collection!SerialStream().add(serial);
    serial.baud_rate = 115200;
    auto sharedBus = Collection!ModbusInterface().alloc("shared-rtu");
    Collection!ModbusInterface().add(sharedBus);
    sharedBus.master = true;
    sharedBus.protocol = ModbusProtocol.rtu;
    sharedBus.station = 4;
    sharedBus.stream = serial;
    test_serial_claims(serial, &sharedBus.startup, &sharedBus.shutdown);
    sharedBus.destroy();
    serial.destroy();
    Collection!BaseInterface().update_all();
    Collection!Stream().update_all();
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
            iface._pending[cast(ubyte)tag] = ModbusInterface.PendingModbus(local_server_address: unit, callback: &probe.status);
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
        assert(probe.delivered == 0 && live in iface._pending);

        ubyte queued = submit(0);
        reply(queued, 0);
        assert(probe.delivered == 0 && probe.state[queued] != MessageState.complete && queued in iface._pending);

        reply(live, 0);
        assert(probe.delivered == 1 && probe.state[live] == MessageState.complete && live !in iface._pending);
        assert(iface._queue.find_in_flight(queued));
        reply(queued, 0);
        assert(probe.delivered == 2 && probe.state[queued] == MessageState.complete);

        // a reply naming a mapped unit needs the protocol module, which unittests run without; unit 0 skips that lookup
        ubyte other = submit(5);
        iface.send_queued_messages();
        reply(other, 0);
        assert(probe.delivered == 2 && probe.state[other] == MessageState.in_flight);
        assert(iface._queue.find_in_flight(other) && other in iface._pending);
        iface._queue.complete(other);
        assert(probe.state[other] == MessageState.complete && iface._pending.empty);

        static if (has!"mstp")
        {
            if (!simultaneous)
            {
                iface._protocol = ModbusProtocol.rtu;
                iface._gap_time_us = 0;
                iface._bus = alloc!(ModbusInterface.SharedBus)();
                foreach (native; [false, true])
                {
                    if (native)
                        iface._bus.receiver = alloc!MstpReceiver();
                    MonoTime now = getTime();
                    iface._station = 1;
                    iface._bacnet = native;
                    iface._bus.manager.start(1, now, native ? 127 : MstpFrame.rtuMax, !native);
                    ubyte held = submit(0);
                    iface.send_queued_messages();
                    assert(iface._queue.is_queued(held));

                    MstpFrame token = MstpFrame(MstpType.token, 1, 2);
                    ubyte[8] control;
                    size_t n = native ? token.encode(control[]) : token.encodeRTU(control[]);
                    iface._gap_time_us = 1750;
                    iface.incoming_bytes(wire, control[0 .. 1], now);
                    assert(iface._bus.manager.state == MstpManager.State.idle);
                    iface.incoming_bytes(wire, control[1 .. n], now);
                    assert(iface._bus.manager.state == MstpManager.State.owner);
                    iface._bus.manager.quiet = now - 2.msecs;
                    iface._last_receive_event = now - 2.msecs;
                    iface.send_queued_messages();
                    assert(iface._queue.find_in_flight(held));
                    assert(!iface.has_turn(now + 3.msecs));
                    iface._queue.complete(held);
                    assert(!iface.has_turn(now + 4.msecs));
                    if (native)
                        assert(iface._bus.manager.state == MstpManager.State.polling);
                    else
                        assert(iface._bus.manager.state == MstpManager.State.passing);
                    static if (mstpIP)
                    {
                        ubyte[48] datagram;
                        datagram[0] = 0x60;
                        datagram[5] = 8;
                        datagram[6] = 58;
                        datagram[7] = 64;
                        datagram[8] = 0xFE;
                        datagram[9] = 0x80;
                        auto link = MstpIP.link(1, native);
                        lowpan_link_iid(datagram[16 .. 24], link[]);
                        datagram[24] = 0xFF;
                        datagram[25] = 2;
                        datagram[39] = 1;
                        StackPacket ip;
                        ip.init!LowpanFrame(datagram[]);
                        assert(iface.transmit(&ip.packet) == 0);
                        assert(!iface.has_turn(now + 5.msecs) && iface._bus.ip.queued);
                        iface.incoming_bytes(wire, control[0 .. n], now + 8.msecs);
                        assert(!iface.has_turn(now + 11.msecs) && !iface._bus.ip.queued);
                    }
                }
            }
        }
        iface.destroy();
        wire.destroy();
        Collection!BaseInterface().update_all();
        Collection!Stream().update_all();
    }
}
