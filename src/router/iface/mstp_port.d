module router.iface.mstp_port;

version (mstp):

import urt.inet;
import urt.mem;
import urt.mem.pagepool : Page;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.features;
import manager.plugin;
import router.iface;
import router.iface.mstp;
import router.iface.packet;
import router.stream;

private enum mstpIP = has!"sixlowpan";
static if (mstpIP)
{
    import protocol.ip.address : IPv6Address;
    import router.iface.sixlowpan;
}

struct MstpBus
{
nothrow @nogc:
    MonoTime wake;
    uint bits = 10;
    MstpManager manager;
    MstpReceiver* receiver;
    Page* response;
    static if (mstpIP)
        MstpIP ip;

    size_t wire_us(size_t bytes) const pure
        => (bytes * bits * 10_000 + 1151) / 1152;

    static MstpBus* open(Stream stream, bool native, ref const(char)[] reason)
    {
        import router.stream.serial : SerialStream, Parity, StopBits;
        auto serial = dyn_cast!SerialStream(stream);
        if (!serial || serial.baud_rate != 115200 || serial.data_bits != 8 ||
            (native && (serial.parity != Parity.none || serial.stop_bits != StopBits.one)) ||
            (serial.stop_bits != StopBits.one && serial.stop_bits != StopBits.two))
        {
            reason = "shared bus requires 115200, eight data bits and one or two stop bits (8N1 for MS/TP)";
            return null;
        }
        auto bus = alloc!MstpBus();
        if (!bus)
            return null;
        bus.bits = 10 + (serial.parity != Parity.none) + (serial.stop_bits == StopBits.two);
        if (native)
        {
            bus.receiver = alloc!MstpReceiver();
            if (!bus.receiver)
            {
                free(bus);
                return null;
            }
        }
        return bus;
    }

    static if (mstpIP)
    IPv6Address link_local(BaseInterface iface, ubyte station, bool native)
    {
        import manager.expression : NamedArgument;
        import urt.mem.temp : tconcat;
        import protocol.ip : load_ipv6_address;
        ubyte[16] bytes;
        bytes[0] = 0xFE;
        bytes[1] = 0x80;
        auto link = MstpIP.link(station, native);
        lowpan_link_iid(bytes[8 .. 16], link[]);
        auto address = IPv6NetworkAddress(load_ipv6_address(bytes.ptr), 64);
        auto label = Collection!IPv6Address().generate_name(tconcat(iface.name[], ".ll"));
        return Collection!IPv6Address().create(label, ObjectFlags.dynamic, NamedArgument("address", address), NamedArgument("interface", iface));
    }
}

// Both interfaces own a serial link. Only Modbus has a meter request queue.
mixin template MstpPort(bool meter)
{
nothrow @nogc:
    alias SharedBus = MstpBus;
    SharedBus* _bus;
    static if (mstpIP)
        ObjectRef!IPv6Address _linkLocal;
    ubyte _station = 255;

    bool open_bus()
    {
        if (_station == 255 || _bus)
            return true;
        _bus = SharedBus.open(active_stream(), _bacnet, _fail_reason);
        return _bus !is null;
    }

    void start_bus()
    {
        if (_bus)
        {
            _bus.manager.start(_station, getTime(), _bacnet ? 127 : MstpFrame.rtuMax, !_bacnet);
            static if (mstpIP)
            {
                _caps |= InterfaceCaps.lowpan;
                set_l2mtu(lowpan_mtu);
                _linkLocal = _bus.link_local(this, _station, _bacnet);
            }
        }
    }

    void close_bus()
    {
        if (_bus)
        {
            if (_bus.wake && g_app)
                g_app.cancel(&bus_timer);
            if (_bus.response)
            {
                import urt.mem.pagepool : page_free;
                page_free(_bus.response);
            }
            if (_bus.receiver)
                free(_bus.receiver);
            static if (mstpIP)
            {
                if (auto address = _linkLocal.get)
                    address.destroy();
                _linkLocal = null;
                _caps &= ~InterfaceCaps.lowpan;
                static if (meter)
                    set_l2mtu(253);
                else
                    set_l2mtu(maxPayload);
                _bus.ip.reset();
            }
            free(_bus);
            _bus = null;
        }
    }

    bool meter_pending()
    {
        static if (meter)
            return _queue.has_pending;
        else
            return _npdu !is null;
    }

    void shared_frame(ref const MstpFrame frame, MonoTime now)
    {
        static if (mstpIP)
        {
            if (frame.type == MstpType.ipv6 && frame.source != _station && !_bus.manager.duplicate)
            {
                _bus.manager.activity(now, frame.source);
                if (auto packet = _bus.ip.receive(frame, _station, _bacnet, now, _request_timeout))
                    incoming_packet(packet);
                else if (_bus.ip.deliveryFailed)
                    add_tx_drop();
                return;
            }
            _bus.ip.respondTo = 255;
        }
        static if (meter)
            _bus.manager.receiveWire(frame, now);
        else if (receive_bacnet(frame, now))
            return;
        if (frame.type == MstpType.testRequest && frame.destination == _station && !_bus.response && !_bus.manager.duplicate)
        {
            auto echo = MstpFrame(MstpType.testResponse, frame.source, _station, frame.payload);
            size_t overhead = _bus.receiver ? (frame.payload.length ? 10 : 8) : 6;
            Page* page = frame_page(overhead + frame.payload.length);
            if (!page)
                return;
            auto bytes = cast(ubyte[])page.data;
            size_t n = echo.encodeLink(bytes, _bacnet);
            if (n != bytes.length)
            {
                import urt.mem.pagepool : page_free;
                page_free(page);
                return;
            }
            _bus.response = page;
        }
    }

    static if (mstpIP)
    {
        bool send_ip(MonoTime now, bool response)
        {
            ref ip = _bus.ip;
            size_t end;
            size_t n = ip.encode(_station, _bacnet, response, end);
            if (!n)
                return false;
            Page* page = frame_page(n);
            if (!page)
                return false;
            page.data[] = ip.wire[0 .. n];
            if (send_frame(active_stream(), page) != 0)
                return false;
            auto finish = now + _bus.wire_us(n).usecs;
            ip.sent(end, finish, _bacnet, response, _request_timeout);
            _bus.manager.sent(finish);
            return true;
        }
    }

    void bus_timer(MonoTime)
    {
        if (!_bus)
            return;
        _bus.wake = MonoTime.init;
        if (!running)
            return;
        static if (meter)
            _queue.timeout_stale(getTime());
        send_queued_messages();
    }

    void arm_bus()
    {
        if (!_bus || !g_app || _bus.manager.duplicate)
            return;
        auto now = getTime();
        bool pending = meter_pending();
        static if (mstpIP)
            pending = pending || _bus.ip.queued !is null;
        auto next = _bus.manager.nextWake(now, pending);
        static if (!meter)
            if (_replyFrom != broadcast)
                next = _replyDue;
        static if (mstpIP)
        {
            ref ip = _bus.ip;
            if (ip.awaiting != 255)
                next = ip.deadline;
            else if (ip.respondTo != 255 && now + 2.msecs < ip.deadline)
                next = _bus.manager.quiet + 1750.usecs;
        }
        if (_bus.response)
            next = _bus.manager.quiet + (_bacnet ? 350 : 1750).usecs;
        static if (!meter)
            if (return_pending())
                next = _bus.manager.quiet + 350.usecs;
        static if (meter)
        {
            MonoTime due;
            if (_queue.next_due(due) && (_queue.in_flight_count || due < next))
                next = due;
        }
        if (next <= now)
            next = now + 50.usecs;
        if (_bus.wake == next)
            return;
        if (_bus.wake)
            g_app.cancel(&bus_timer);
        _bus.wake = next;
        g_app.schedule(next, &bus_timer);
    }

    bool has_turn(MonoTime now)
    {
        if (_bus.manager.duplicate)
        {
            _fail_reason = "duplicate station or local echo";
            set_state(State.failure);
            return false;
        }
        static if (meter)
            if (_queue.in_flight_count)
                return false;
        static if (!meter)
        {
            if (_replyFrom != broadcast && now < _replyDue)
                return false;
            _replyFrom = broadcast;
        }
        if (_bus.response)
        {
            if (now < _bus.manager.quiet + (_bacnet ? 350 : 1750).usecs)
                return false;
            Page* response = _bus.response;
            _bus.response = null;
            if (now < _bus.manager.quiet + 250.msecs)
                send_frame(active_stream(), response);
            else
            {
                import urt.mem.pagepool : page_free;
                page_free(response);
            }
            return false;
        }
        MstpFrame frame;
        bool pending = meter_pending();
        static if (mstpIP)
        {
            ref ip = _bus.ip;
            if (ip.expiry && now >= ip.expiry)
                ip.expiry = ip.receiver.expire(now);
            if (now >= ip.deadline)
            {
                ip.respondTo = 255;
                if (ip.awaiting != 255)
                {
                    ip.complete(false);
                    if (ip.deliveryFailed)
                        add_tx_drop();
                }
            }
            if (ip.awaiting != 255)
                return false;
            if (ip.respondTo != 255 && now + 2.msecs < ip.deadline)
            {
                if (now < _bus.manager.quiet + 1750.usecs)
                    return false;
                if (!ip.incomplete && ip.queued && !ip.offset && ip.destination == ip.respondTo &&
                    now + 30.msecs < ip.deadline && send_ip(now, true))
                    return false;
                size_t n = ip.encodeStatus(_station);
                ip.respondTo = 255;
                if (n)
                {
                    if (Page* page = frame_page(n))
                    {
                        page.data[] = ip.wire[0 .. n];
                        if (send_frame(active_stream(), page) == 0)
                            _bus.manager.sent(now + _bus.wire_us(n).usecs);
                    }
                }
                return false;
            }
            pending = pending || ip.queued !is null;
        }
        final switch (_bus.manager.step(now, pending, frame))
        {
            case MstpManager.Action.wait:
                return false;
            case MstpManager.Action.data:
                static if (mstpIP)
                {
                    if (ip.queued && (!ip.preferPoll || !meter_pending()))
                    {
                        if (!send_ip(now, false))
                            _bus.manager.failed(now);
                        return false;
                    }
                    ip.preferPoll = false;
                }
                return true;
            case MstpManager.Action.control:
                size_t length = _bus.receiver ? 8 : 5;
                Page* page = frame_page(length);
                if (page)
                {
                    ubyte[] bytes = cast(ubyte[])page.data;
                    size_t n = frame.encodeLink(bytes, _bacnet);
                    assert(n == length);
                    if (send_frame(active_stream(), page) == 0)
                    {
                        _bus.manager.sent(now + _bus.wire_us(n).usecs);
                        return false;
                    }
                }
                _bus.manager.failed(now);
                return false;
        }
    }
}

version (bacnet):

import manager.console;
import router.iface.priority_queue;

// The switch carries the NPDU unchanged. Token management and serial
// checksums belong to each port and never cross the bridge.
struct BacnetFrame
{
nothrow @nogc:
    enum Type = PacketType.bacnet;
    MstpType type;
    ubyte source, destination;
    // Local bridge correlation only. Never encoded in the wire header.
    MonoTime requestTime;

    static bool dataType(MstpType kind) pure
        => kind == MstpType.data || kind == MstpType.expectingReply ||
           kind == MstpType.extendedData || kind == MstpType.extendedRequest;

    static ulong extract_src(const(Packet)* p) pure
        => (ulong(Type) << 60) | (ulong(p.vlan & 0xFFF) << 48) | p.hdr!BacnetFrame.source;
    static ulong extract_dst(const(Packet)* p) pure
        => (ulong(Type) << 60) | (ulong(p.vlan & 0xFFF) << 48) | p.hdr!BacnetFrame.destination;
    static bool is_multicast(ulong addr) pure
        => (addr & 255) == broadcast;

    static ptrdiff_t encode_ow_header(const(Packet)* p, ubyte[] buffer)
    {
        ref const f = p.hdr!BacnetFrame;
        if (buffer.length < 3 || !dataType(f.type) || f.source == broadcast)
            return -1;
        buffer[0] = f.type;
        buffer[1] = f.source;
        buffer[2] = f.destination;
        return 3;
    }

    static ptrdiff_t decode_ow_header(Packet* p, const(ubyte)[] header)
    {
        if (header.length != 3 || !dataType(cast(MstpType)header[0]) || header[1] == broadcast)
            return -1;
        p.type = Type;
        p.hdr!BacnetFrame = BacnetFrame(cast(MstpType)header[0], header[1], header[2]);
        return 3;
    }
}

struct BacnetModule
{
    mixin DeclareStaticModule!"router.iface.bacnet";

    static void init() nothrow @nogc
    {
        register_packet_codec!BacnetFrame();
        g_app.console.register_collection!BacnetInterface();
    }
}

// Native MS/TP link. BACnet application services can be layered above it.
final class BacnetInterface : BaseInterface
{
nothrow @nogc:
    enum type_name = "bacnet";
    enum path = "/interface/bacnet";
    alias Properties = AliasSeq!(Prop!("stream", stream), Prop!("station", station));

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BacnetInterface, id, flags);
        set_l2mtu(maxPayload);
        mark_set!(typeof(this), "max-l2mtu")();
    }

    ~this() {}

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

    inout(Stream) stream() inout pure
        => _stream;
    const(char)[] stream(Stream value)
    {
        if (!value)
            return "stream cannot be null";
        if (_stream is value)
            return null;
        detach();
        _stream = value;
        mark_set!(typeof(this), "stream")();
        restart();
        return null;
    }

protected:
    override bool validate() const
        => _station <= 127 && _stream !is null;

    override CompletionStatus startup()
    {
        auto s = active_stream();
        if (!s || !open_bus())
            return CompletionStatus.error;
        if (!_subscribed)
        {
            if (s.rx_handler)
            {
                _fail_reason = "stream already in use";
                close_bus();
                return CompletionStatus.error;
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
        start_bus();
        arm_bus();
    }

    override CompletionStatus shutdown()
    {
        detach();
        _replyFrom = broadcast;
        _returnWindow = MonoTime.init;
        packet_free(_npdu);
        _npdu = null;
        close_bus();
        return CompletionStatus.complete;
    }

    override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
    {
        static if (mstpIP)
        {
            if (_bus && packet.type == PacketType._6lowpan && _bus.ip.enqueue(packet, true))
            {
                arm_bus();
                return 0;
            }
        }
        if (_bus && packet.type == PacketType.bacnet && !_npdu && packet.length)
        {
            ref const f = packet.hdr!BacnetFrame;
            if (f.requestTime && (f.requestTime != _returnWindow ||
                f.source != _responder || f.destination != _requester))
                return drop_tx(packet);
            if (BacnetFrame.dataType(f.type) && packet.length <= (f.type < 32 ? 501 : maxPayload))
            {
                _npdu = packet_keep(packet);
                if (_npdu)
                {
                    arm_bus();
                    return 0;
                }
            }
        }
        return drop_tx(packet);
    }

private:
    enum _bacnet = true;
    enum uint _request_timeout = 250;
    ObjectRef!Stream _stream;
    bool _subscribed;
    Packet* _npdu;
    ubyte _replyFrom = broadcast;
    ubyte _replyTo = broadcast;
    MonoTime _replyDue;
    MonoTime _requestTime;
    MonoTime _returnWindow;
    ubyte _requester, _responder;
    mixin MstpPort!false;

    Stream active_stream()
        => _stream;

    void stream_state(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.online && _state == State.starting)
            set_state(State.running);
        else if (signal == StateSignal.offline)
            restart();
    }

    void detach()
    {
        if (!_subscribed)
            return;
        if (Stream s = active_stream())
        {
            s.unsubscribe(&stream_state);
            s.release_rx_handler(&incoming_bytes);
        }
        _subscribed = false;
    }

    void send_queued_messages()
    {
        dispatch(getTime());
    }

    void dispatch(MonoTime now)
    {
        if (return_pending())
        {
            if (now >= _bus.manager.quiet + 350.usecs)
                send_npdu(now);
        }
        else if (has_turn(now) && _npdu)
            send_npdu(now);
        arm_bus();
    }

    bool return_pending()
        => _npdu && _npdu.hdr!BacnetFrame.requestTime != MonoTime.init;

    bool receive_bacnet(ref const MstpFrame frame, MonoTime now)
    {
        ubyte dst = frame.destination;
        // A switched request went out under this port's station number.
        // Restore the requester before the bridge looks up its learned port.
        bool answer = _replyFrom != broadcast && now < _replyDue &&
            frame.source == _replyFrom && dst == _station &&
            (frame.type == MstpType.data || frame.type == MstpType.extendedData || frame.type == MstpType.postponed);
        _replyFrom = broadcast;
        if (answer)
            dst = _replyTo;
        else
            _bus.manager.receiveWire(frame, now);
        if (!BacnetFrame.dataType(frame.type) || !frame.payload.length || _bus.manager.duplicate)
            return false;
        if ((flags & ObjectFlags.slave) && dst != broadcast && dst != _station &&
            (frame.type == MstpType.expectingReply || frame.type == MstpType.extendedRequest))
        {
            _returnWindow = now;
            _requester = frame.source;
            _responder = dst;
        }
        StackPacket packet;
        packet.init!BacnetFrame(frame.payload, now) = BacnetFrame(frame.type, frame.source, dst,
            answer && dst != _station ? _requestTime : MonoTime.init);
        incoming_packet(&packet.packet);
        return true;
    }

    void send_npdu(MonoTime now)
    {
        import urt.mem.pagepool : page_free;
        auto packet = _npdu;
        _npdu = null;
        scope (exit) packet_free(packet);
        ref const h = packet.hdr!BacnetFrame;
        size_t capacity = packet.length + (h.type < 32 ? 10 : 14 + packet.length / 254);
        // Only a correlated immediate reply may use the requester's
        // turnaround without a token. Leave a margin for serial latency.
        auto source = _station;
        if (h.requestTime)
        {
            if (h.requestTime != _returnWindow || _bus.manager.duplicate ||
                now + _bus.wire_us(capacity).usecs + 10.msecs >= _returnWindow + _request_timeout.msecs)
            {
                add_tx_drop();
                return;
            }
            _returnWindow = MonoTime.init;
            source = h.source;
        }
        auto f = MstpFrame(h.type, h.destination, source, cast(const(ubyte)[])packet.data);
        if (auto page = frame_page(capacity))
        {
            size_t n = f.encode(cast(ubyte[])page.data);
            if (n)
            {
                page.length = cast(ushort)n;
                if (send_frame(active_stream(), page) == 0)
                {
                    auto end = now + _bus.wire_us(n).usecs;
                    _bus.manager.sent(end);
                    if (h.destination != broadcast && (h.type == MstpType.expectingReply || h.type == MstpType.extendedRequest))
                    {
                        _replyFrom = h.destination;
                        _replyTo = h.source;
                        _requestTime = packet.creation_time;
                        _replyDue = end + _request_timeout.msecs;
                    }
                    return;
                }
            }
            else
            {
                page_free(page);
                add_tx_drop();
            }
        }
        _bus.manager.failed(now);
    }

    void incoming_bytes(Stream source, const(void)[] data, MonoTime now)
    {
        if (!_bus || !data.length)
            return;
        if (now >= _bus.manager.quiet + 1750.usecs)
            _bus.receiver.reset();
        _bus.manager.activity(now);
        foreach (b; cast(const(ubyte)[])data)
        {
            // A completed request opens a window only until the next
            // byte, even if that byte arrived in this same read.
            _returnWindow = MonoTime.init;
            MstpFrame frame;
            auto result = _bus.receiver.push(b, frame);
            if (result == MstpReceiver.Result.complete)
                shared_frame(frame, now);
            else if (result == MstpReceiver.Result.invalid)
                add_rx_drop();
        }
        arm_bus();
    }
}

unittest
{
    import router.stream.memory : MemoryStream, MemoryMode;
    version (modbus) {}
    else
        static assert(!__traits(hasMember, MstpFrame, "encodeRTU"));
    import router.stream.serial : SerialStream;
    bool registered;
    foreach (ref entry; registrations)
        if (entry.name == BacnetModule.ModuleName)
            registered = entry.hooks[ModulePhase.init] is &BacnetModule.init;
    assert(registered);
    assert(collection_type_info!BacnetInterface.path[] == "/interface/bacnet");

    // Exercise the real stream subscription without starting a UART.
    auto serial = Collection!SerialStream().alloc("mstp-offline");
    Collection!SerialStream().add(serial);
    auto owner = Collection!BacnetInterface().alloc("mstp-owner");
    Collection!BacnetInterface().add(owner);
    auto contender = Collection!BacnetInterface().alloc("mstp-contender");
    Collection!BacnetInterface().add(contender);
    owner.stream = serial;
    contender.stream = serial;
    owner.station = 128;
    assert(!owner.validate());
    owner.station = 0;
    contender.station = 127;
    assert(owner.validate() && contender.validate());
    serial.baud_rate = 9600;
    assert(owner.startup() == CompletionStatus.error && !serial.rx_handler);
    serial.baud_rate = 115200;
    assert(owner.startup() == CompletionStatus.continue_);
    assert(owner._bus.receiver && serial.rx_handler is &owner.incoming_bytes);
    assert(contender.startup() == CompletionStatus.error && !contender._bus);
    assert(serial.rx_handler is &owner.incoming_bytes);
    assert(owner.shutdown() == CompletionStatus.complete && !serial.rx_handler && !owner._bus);
    assert(contender.startup() == CompletionStatus.continue_);
    assert(contender.shutdown() == CompletionStatus.complete && !serial.rx_handler);
    version (modbus)
    {
        import protocol.modbus.iface : test_serial_claims;
        test_serial_claims(serial, &owner.startup, &owner.shutdown);
    }
    owner.destroy();
    contender.destroy();
    serial.destroy();
    Collection!BaseInterface().update_all();
    Collection!Stream().update_all();

    auto wire = Collection!MemoryStream().alloc("mstp-wire");
    Collection!MemoryStream().add(wire);
    wire.tx_mode = MemoryMode.dynamic;
    auto link = Collection!BacnetInterface().alloc("mstp-native");
    Collection!BacnetInterface().add(link);
    link.stream = wire;
    assert(!link.validate());
    link.station = 7;
    assert(link.validate());
    // Use the memory stream for a split native poll without touching a UART.
    link._bus = alloc!(BacnetInterface.SharedBus)();
    link._bus.receiver = alloc!MstpReceiver();
    Collection!Stream().update_all();
    auto t = getTime();
    link._bus.manager.start(7, t);
    auto poll = MstpFrame(MstpType.poll, 7, 2);
    ubyte[8] bytes;
    assert(poll.encode(bytes[]) == 8);
    link.incoming_bytes(wire, bytes[0 .. 1], t);
    assert(link._bus.manager.state == MstpManager.State.idle);
    link.incoming_bytes(wire, bytes[1 .. $], t);
    assert(link._bus.manager.state == MstpManager.State.answering);
    assert(!link.has_turn(t + 1.msecs));
    assert(link._bus.manager.state == MstpManager.State.idle);
    auto response = MstpFrame(MstpType.reply, 2, 7);
    assert(response.encode(bytes[]) == bytes.length);
    assert(wire.captured() == bytes[]);

    static struct Probe
    {
        uint count;
        void packet(const(Packet)* p, BaseInterface iface, PacketDirection dir, void*) nothrow @nogc
        {
            assert(p.hdr!BacnetFrame == BacnetFrame(MstpType.data, 2, 9));
            static immutable ubyte[] content = [1, 0, 42];
            assert(cast(const(ubyte)[])p.data == content);
            ++count;
        }
    }
    Probe probe;
    link.subscribe(&probe.packet, PacketFilter(type: PacketType.bacnet));
    static immutable ubyte[] body = [1, 0, 42];
    auto data = MstpFrame(MstpType.data, 9, 2, body);
    ubyte[32] buffer;
    auto n = data.encode(buffer[]);
    link.incoming_bytes(wire, buffer[0 .. n], t + 4.msecs);
    assert(probe.count == 1);
    link.unsubscribe(&probe.packet);

    StackPacket outgoing;
    outgoing.init!BacnetFrame(body) = BacnetFrame(MstpType.extendedData, 2, broadcast);
    ubyte[3] header;
    assert(BacnetFrame.encode_ow_header(&outgoing.packet, header[]) == 3);
    assert(BacnetFrame.is_multicast(BacnetFrame.extract_dst(&outgoing.packet)));
    assert(BacnetFrame.decode_ow_header(&outgoing.packet, header[]) == 3);
    header[0] = MstpType.token;
    assert(BacnetFrame.decode_ow_header(&outgoing.packet, header[]) < 0);
    assert(link.transmit(&outgoing.packet, null, null) == 0);
    assert(!link.has_turn(t + 5.msecs) && link._npdu);
    auto grant = MstpFrame(MstpType.token, 7, 2);
    assert(grant.encode(bytes[]) == 8);
    link.incoming_bytes(wire, bytes[], t + 6.msecs);
    assert(link.has_turn(t + 7.msecs));
    link.send_npdu(t + 7.msecs);
    auto expected = MstpFrame(MstpType.extendedData, broadcast, 7, body);
    n = expected.encode(buffer[]);
    assert(n && wire.captured()[8 .. $] == buffer[0 .. n] && !link._npdu);

    // No token handoff while a remote station has a reply opportunity.
    link._bus.manager.start(7, t + 10.msecs);
    link.incoming_bytes(wire, bytes[], t + 11.msecs);
    outgoing.hdr!BacnetFrame = BacnetFrame(MstpType.expectingReply, 7, 2);
    assert(link.transmit(&outgoing.packet, null, null) == 0);
    assert(link.has_turn(t + 12.msecs));
    link.send_npdu(t + 12.msecs);
    assert(link._replyFrom == 2 && !link.has_turn(t + 20.msecs));
    data.destination = 7;
    n = data.encode(buffer[]);
    link.incoming_bytes(wire, buffer[0 .. n], t + 21.msecs);
    assert(link._replyFrom == broadcast && link._bus.manager.state == MstpManager.State.owner);
    link.shutdown();
    assert(!link._bus);
    link.destroy();
    wire.destroy();
    Collection!BaseInterface().update_all();
    Collection!Stream().update_all();
}

version (unittest)
version (bridge)
void test_bacnet_switch() nothrow @nogc
{
    import router.iface.bridge : BridgeInterface, BridgePort;
    import router.stream.memory : MemoryStream, MemoryMode;
    register_packet_codec!BacnetFrame();
    auto master = Collection!BridgeInterface().create("bacnet-switch");
    MemoryStream[3] wire;
    BacnetInterface[3] link;
    BridgePort[2] port;
    foreach (i; 0 .. 3)
    {
        wire[i] = Collection!MemoryStream().alloc(i == 2 ? "origin-wire" : i ? "east-wire" : "west-wire");
        Collection!MemoryStream().add(wire[i]);
        wire[i].tx_mode = MemoryMode.dynamic;
        link[i] = Collection!BacnetInterface().alloc(i == 2 ? "origin" : i ? "east" : "west");
        Collection!BacnetInterface().add(link[i]);
        link[i].stream = wire[i];
        link[i].station = cast(ubyte)(i == 2 ? 2 : 7 + i);
        link[i]._bus = alloc!(BacnetInterface.SharedBus)();
        link[i]._bus.receiver = alloc!MstpReceiver();
    }
    Collection!Stream().update_all();
    Collection!BaseInterface().update_all();
    foreach (i; 0 .. 2)
    {
        port[i] = Collection!BridgePort().alloc(i ? "east-port" : "west-port");
        assert(!port[i].bridge(master.name[]));
        assert(!port[i].interface_name(link[i].name[]));
        Collection!BridgePort().add(port[i]);
        assert(link[i].running && (link[i].flags & ObjectFlags.slave));
    }

    auto now = getTime();
    ubyte[64] bytes;
    void inject(size_t i, MstpFrame f) nothrow @nogc
    {
        auto n = f.encode(bytes[]);
        assert(n);
        now += 3.msecs;
        wire[i].rx_handler()(wire[i], bytes[0 .. n], now);
    }
    void grant(size_t i, ubyte from) nothrow @nogc
    {
        inject(i, MstpFrame(MstpType.token, link[i].station, from));
        now += 1.msecs;
        assert(link[i].has_turn(now) && link[i]._npdu);
        link[i].send_npdu(now);
    }

    static immutable ubyte[] request = [1, 4, 3, 0, 9];
    static immutable ubyte[] response = [1, 0, 2, 9];
    alias State = MstpManager.State;
    auto origin = link[2];
    StackPacket outgoing;
    outgoing.init!BacnetFrame(request) = BacnetFrame(MstpType.expectingReply, 2, 12);
    assert(origin.transmit(&outgoing.packet, null, null) == 0);
    grant(2, 7);
    assert(origin._replyFrom == 12 && !origin.has_turn(now));
    now += 3.msecs;
    link[0].incoming_bytes(wire[0], wire[2].captured(), now);
    assert(!wire[1].captured().length && !link[0]._npdu);
    grant(1, 3);
    auto sent = MstpFrame(MstpType.expectingReply, 12, 8, request);
    size_t n = sent.encode(bytes[]);
    assert(wire[1].captured() == bytes[0 .. n] && !link[0]._npdu);
    inject(1, MstpFrame(MstpType.data, 8, 12, response));
    assert(!wire[0].captured().length);
    assert(link[0].return_pending() && link[0]._bus.manager.state == State.idle);
    link[0].dispatch(now + 1.msecs);
    auto answer = MstpFrame(MstpType.data, 2, 12, response);
    n = answer.encode(bytes[]);
    assert(wire[0].captured() == bytes[0 .. n] && !link[1]._npdu);
    assert(link[0]._bus.manager.state == State.idle);
    assert(link[1]._bus.manager.state == State.owner);
    assert(now + 3.msecs < origin._replyDue && origin._replyFrom == 12);
    static struct Recipient
    {
        uint count;
        void received(const(Packet)* p, BaseInterface iface, PacketDirection dir, void*) nothrow @nogc
        {
            assert(p.hdr!BacnetFrame == BacnetFrame(MstpType.data, 12, 2));
            assert(cast(const(ubyte)[])p.data == response);
            ++count;
        }
    }
    Recipient recipient;
    origin.subscribe(&recipient.received, PacketFilter(type: PacketType.bacnet));
    origin.incoming_bytes(wire[2], wire[0].captured(), now + 3.msecs);
    origin.unsubscribe(&recipient.received);
    assert(recipient.count == 1);
    assert(origin._replyFrom == broadcast && origin._bus.manager.state == State.owner);

    // A delayed response must never be sent as unsolicited token data.
    inject(1, MstpFrame(MstpType.token, 3, 4));
    inject(0, MstpFrame(MstpType.expectingReply, 12, 2, request));
    grant(1, 3);
    inject(1, MstpFrame(MstpType.data, 8, 12, response));
    assert(link[0].return_pending());
    link[0].dispatch(now + 251.msecs);
    assert(!link[0]._npdu && wire[0].captured().length == n);

    // Even an otherwise timely reply loses its slot on new bus traffic.
    inject(1, MstpFrame(MstpType.token, 3, 4));
    inject(0, MstpFrame(MstpType.expectingReply, 12, 2, request));
    grant(1, 3);
    inject(1, MstpFrame(MstpType.data, 8, 12, response));
    assert(link[0].return_pending());
    inject(0, MstpFrame(MstpType.token, 7, 2));
    link[0].dispatch(now + 1.msecs);
    assert(!link[0]._npdu && wire[0].captured().length == n);

    // The serial driver can return the request and any prefix of the
    // next frame together. Even the first preamble byte ends the slot.
    ubyte[64] batch;
    auto query = MstpFrame(MstpType.expectingReply, 12, 2, request);
    auto token = MstpFrame(MstpType.token, 9, 2);
    size_t end = query.encode(batch[]);
    size_t length = token.encode(batch[end .. $]);
    assert(end && length == 8);
    foreach (prefix; 1 .. length + 1)
    {
        inject(1, MstpFrame(MstpType.token, 3, 4));
        now += 3.msecs;
        wire[0].rx_handler()(wire[0], batch[0 .. end + prefix], now);
        assert(!link[0]._returnWindow);
        if (prefix < length)
        {
            now += 500.usecs;
            wire[0].rx_handler()(wire[0], batch[end + prefix .. end + length], now);
        }
        grant(1, 3);
        inject(1, MstpFrame(MstpType.data, 8, 12, response));
        link[0].dispatch(now + 1.msecs);
        assert(!link[0]._npdu && wire[0].captured().length == n);
    }
    foreach (i; 0 .. 3)
    {
        if (i < 2)
            port[i].destroy();
        link[i].destroy();
        wire[i].destroy();
    }
    master.destroy();
    Collection!BaseInterface().update_all();
    Collection!Stream().update_all();
}
