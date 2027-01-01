module protocol.tesla.iface;

import urt.log;
import urt.map;
import urt.mem;
import urt.mem.pagepool : Page;
import urt.meta.nullable;
import urt.string;
import urt.string.format;
import urt.time;

import manager.base;
import manager.collection;
import manager.console;
import manager.plugin;

import protocol.tesla;
import protocol.tesla.twc;

import router.iface;
import router.iface.packet;
import router.stream;

//version = DebugTeslaInterface;

nothrow @nogc:


// the TWC RS485 bus is 9600 8N1 by design; there is nothing to negotiate
enum twc_baud = 9_600;


struct TWCFrame
{
    enum Type = PacketType.tesla_twc;

    enum ushort broadcast = 0xFFFF;

    ushort src;
    ushort dst;

    static ulong extract_src(const(Packet)* p) pure nothrow @nogc
    {
        ulong addr = p.hdr!TWCFrame().src;
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.tesla_twc) << 60;
        return addr;
    }

    static ulong extract_dst(const(Packet)* p) pure nothrow @nogc
    {
        ulong addr = p.hdr!TWCFrame().dst;
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.tesla_twc) << 60;
        return addr;
    }

    static bool is_multicast(ulong address) pure nothrow @nogc
        => (address & 0xFFFF) == broadcast;

    version (pcap_cli)
    static ptrdiff_t format_text(const(Packet)* p, char[] buffer) nothrow @nogc
    {
        ref const f = p.hdr!TWCFrame;
        char[] result = buffer.concat("tesla-twc src=", f.src, " dst=", f.dst);
        return !buffer.ptr || result.ptr ? cast(ptrdiff_t)result.length : -1;
    }

    // OW encapsulation wire codec: [src:2 BE][dst:2 BE]
    static ptrdiff_t encode_ow_header(const(Packet)* p, ubyte[] buffer) nothrow @nogc
    {
        import urt.endian : nativeToBigEndian;
        if (buffer.length < 4)
            return -1;
        ref const f = p.hdr!TWCFrame;
        buffer[0 .. 2] = f.src.nativeToBigEndian;
        buffer[2 .. 4] = f.dst.nativeToBigEndian;
        return 4;
    }

    static ptrdiff_t decode_ow_header(Packet* p, const(ubyte)[] header) nothrow @nogc
    {
        import urt.endian : bigEndianToNative;
        if (header.length < 4)
            return -1;
        p.type = PacketType.tesla_twc;
        ref f = p.hdr!TWCFrame;
        f.src = header[0 .. 2].bigEndianToNative!ushort;
        f.dst = header[2 .. 4].bigEndianToNative!ushort;
        return 4;
    }
}

final class TeslaInterface : BaseInterface
{
    alias Properties = AliasSeq!(Prop!("stream", stream));
nothrow @nogc:

    ~this() {}

    enum type_name = "tesla-twc";
    enum path = "/interface/tesla-twc";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!TeslaInterface, id, flags);
        set_l2mtu(max_message);
    }

    // Properties...

    inout(Stream) stream() inout pure
        => _stream;
    const(char)[] stream(Stream value)
    {
        if (!value)
            return "stream cannot be null";
        if (_stream is value)
            return null;
        if (Stream old = _stream)
            old.release_rx_handler(&stream_rx);
        _stream = value;
        mark_set!(typeof(this), "stream")();

        restart();
        return null;
    }

    // API...

protected:

    override bool validate() const
        => _stream !is null;

    override CompletionStatus startup()
    {
        if (!_stream)
            return CompletionStatus.error;
        if (!_stream.running)
            return CompletionStatus.continue_;
        _stream.rx_handler(&stream_rx);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (Stream s = _stream)
            s.release_rx_handler(&stream_rx);
        _rx_length = 0;
        _rx_escaped = false;
        return CompletionStatus.complete;
    }

    override void online()
    {
        super.online();

        // reached over an RS485-to-TCP bridge the bus still runs at the TWC rate whatever the transport
        // does, so only a local serial port gets to state the rate itself
        import router.stream.serial : SerialStream;
        auto serial = dyn_cast!SerialStream(_stream.get);
        set_link_speed(serial ? serial.baud_rate : twc_baud);
    }

    override void update()
    {
        super.update();

        if (!_stream || !_stream.running)
            return restart();
    }

    override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*) nothrow @nogc
    {
        scope (exit) packet_free(packet);
        if (packet.type != PacketType.tesla_twc || packet.length > max_message)
        {
            add_tx_drop();
            return -1;
        }

        ubyte[2 * (max_message + 1) + 3] frame = void;
        size_t length;
        void put(ubyte b)
        {
            if (b == frame_end || b == escape)
            {
                frame[length++] = escape;
                b = b == frame_end ? escaped_end : escaped_escape;
            }
            frame[length++] = b;
        }

        const(ubyte)[] msg = cast(ubyte[])packet.data;
        frame[length++] = frame_end;
        foreach (b; msg)
            put(b);
        put(checksum(msg));
        frame[length++] = frame_end;
        // It works without this byte, but I always receive it from a real device!
        frame[length++] = 0xFD;

        Page* page = frame_page(length);
        if (!page)
            return -1;
        page.data[] = frame[0 .. length];
        if (send_frame(_stream, page) < 0)
            return -1;

        version (DebugTeslaInterface) {
            import urt.io;
            writef("{4} - {0}: TWC packet sent {1,04x}-->{2,04x} [{3}]\n", name, packet.hdr!TWCFrame.src, packet.hdr!TWCFrame.dst, packet.data, packet.creation_time);
        }

        return 0;
    }

private:
    enum ushort max_message = 30;

    // SLIP framing
    enum ubyte frame_end = 0xC0;
    enum ubyte escape = 0xDB;
    enum ubyte escaped_end = 0xDC;
    enum ubyte escaped_escape = 0xDD;

    ObjectRef!Stream _stream;
    ubyte[max_message + 1] _rx;     // a message and its checksum
    ubyte _rx_length;               // past the buffer once the frame is spoilt
    bool _rx_escaped;

    // every frame byte ends what came before it; whatever is not a valid message is dropped
    void stream_rx(Stream, const(void)[] data, MonoTime rx_time)
    {
        foreach (ubyte b; cast(const(ubyte)[])data)
        {
            if (b == frame_end)
            {
                if (!_rx_escaped && _rx_length <= _rx.length)
                    frame_received(_rx[0 .. _rx_length], rx_time);
                _rx_length = 0;
                _rx_escaped = false;
                continue;
            }
            if (_rx_escaped)
            {
                _rx_escaped = false;
                if (b == escaped_end)
                    b = frame_end;
                else if (b == escaped_escape)
                    b = escape;
                else
                    _rx_length = ubyte.max;
            }
            else if (b == escape)
            {
                _rx_escaped = true;
                continue;
            }
            if (_rx_length < _rx.length)
                _rx[_rx_length++] = b;
            else
                _rx_length = ubyte.max;
        }
    }

    void frame_received(const(ubyte)[] frame, MonoTime rx_time)
    {
        debug assert(running, "Shouldn't receive packets while not running...?");

        if (!frame.length || checksum(frame[0 .. $ - 1]) != frame[$ - 1])
            return;
        TWCMessage msg = TWCMessage(frame[0 .. $ - 1]);
        if (!msg.valid)
            return;

        StackPacket p;
        ref TWCFrame twc = p.init!TWCFrame(msg.data, rx_time);
        twc.src = msg.sender;
        ushort receiver = msg.receiver;
        twc.dst = receiver ? receiver : TWCFrame.broadcast;

        incoming_packet(&p.packet);
    }

    // the first byte is left out
    static ubyte checksum(const(ubyte)[] msg) pure
    {
        ubyte sum = 0;
        foreach (i, b; msg)
            if (i)
                sum += b;
        return sum;
    }
}

unittest
{
    import urt.mem.pagepool : page_free;

    static final class TestStream : Stream
    {
        enum type_name = "twc-test-stream";
    nothrow @nogc:

        ~this() {}
        ubyte[80] output;
        size_t output_length;
        ubyte[32] message;
        size_t message_length;
        uint messages;
        TWCFrame header;

        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TestStream, id, flags); }
        void start() { _state = State.running; }
        override size_t tx_request() const => 1024;
        void receive(const(Packet)* p, BaseInterface, PacketDirection, void*)
        {
            ++messages;
            header = p.hdr!TWCFrame;
            message_length = p.length;
            message[0 .. p.length] = cast(const(ubyte)[])p.data;
        }

    protected:
        override void queue_tx_page(Page* page)
        {
            output_length = page.length;
            output[0 .. page.length] = cast(const(ubyte)[])page.data;
            page_free(page);
        }
    }

    TestStream stream = Collection!TestStream().alloc("twc-test-stream");
    Collection!TestStream().add(stream);
    stream.start();
    TeslaInterface iface = Collection!TeslaInterface().alloc("twc-test-framing");
    iface.stream = stream;
    Collection!TeslaInterface().add(iface);
    foreach (_; 0 .. 4)
        Collection!BaseInterface().update_all();
    assert(iface.running);
    iface.subscribe(&stream.receive, PacketFilter(type: PacketType.tesla_twc));

    // both framing bytes in the message, and a checksum that needs escaping
    static immutable ubyte[15] message = [0xFB, 0xE0, 0xC0, 0xDB, 0x12, 0x34, 0x05, 0x01, 0xF4, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05];
    static immutable ubyte[22] framed = [
        0xC0, 0xFB, 0xE0, 0xDB, 0xDC, 0xDB, 0xDD, 0x12, 0x34, 0x05, 0x01,
        0xF4, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0xDB, 0xDC, 0xC0, 0xFD
    ];
    StackPacket p;
    ref TWCFrame twc = p.init!TWCFrame(message[]);
    twc.src = 0xC0DB;
    twc.dst = 0x1234;
    assert(iface.forward(&p.packet) == 0);
    assert(stream.output[0 .. stream.output_length] == framed[]);

    // the longest message, with every byte escaped
    ubyte[TeslaInterface.max_message + 1] longest = 0xC0;
    ref TWCFrame full = p.init!TWCFrame(longest[0 .. $ - 1]);
    full.dst = 0x1234;
    assert(iface.forward(&p.packet) == 0);
    assert(stream.output_length == 1 + 2 * longest.length + 2);
    assert(stream.output[0] == 0xC0 && stream.output[stream.output_length - 2] == 0xC0 && stream.output[stream.output_length - 1] == 0xFD);
    foreach (i; 0 .. longest.length)
        assert(stream.output[1 + i * 2] == 0xDB && stream.output[2 + i * 2] == 0xDC);

    // one byte more is dropped whole, whether or not the sender went through forward()
    stream.output_length = 0;
    ulong dropped = iface.tx_dropped;
    ref TWCFrame over = p.init!TWCFrame(longest[]);
    over.dst = 0x1234;
    assert(iface.forward(&p.packet) == -1);
    assert(iface.transmit(alloc_packet!TWCFrame(longest[]), null, null) == -1);
    assert(stream.output_length == 0 && iface.tx_dropped == dropped + 2);

    void receive(const(ubyte)[] bytes)
    {
        foreach (ref b; bytes)
            iface.stream_rx(stream, (&b)[0 .. 1], getTime());
    }
    receive(framed[]);
    assert(stream.messages == 1 && stream.message[0 .. stream.message_length] == message[]);
    assert(stream.header.src == 0xC0DB && stream.header.dst == 0x1234);

    // damaged frames are dropped, and none spoils the one after it
    static immutable ubyte[3] unknown_escape = [0xDB, 0x00, 0xC0];
    static immutable ubyte[3] cut_escape = [0xFB, 0xDB, 0xC0];
    static immutable ubyte[17] too_short = [0xC0, 0xFD, 0xE0, 0x12, 0x34, 0xDB, 0xDC, 0xDB, 0xDD, 0x01, 0x0C, 0x80, 0x0C, 0x1C, 0x00, 0x76, 0xC0];
    ubyte[300] too_long = 0;
    ubyte[framed.length] wrong = framed[];
    wrong[7] ^= 1;
    foreach (i, damaged; [unknown_escape[], cut_escape[], too_short[], cast(const(ubyte)[])too_long[], cast(const(ubyte)[])wrong[]])
    {
        receive(damaged);
        assert(stream.messages == i + 1);
        receive(framed[]);
        assert(stream.messages == i + 2);
    }

    // a protocol 1 heartbeat ends at 13 bytes
    static immutable ubyte[18] heartbeat = [0xC0, 0xFD, 0xE0, 0x12, 0x34, 0xDB, 0xDC, 0xDB, 0xDD, 0x01, 0x0C, 0x80, 0x0C, 0x1C, 0x00, 0x00, 0x76, 0xC0];
    receive(heartbeat[]);
    assert(stream.messages == 7 && stream.message_length == 13);
    assert(stream.header.src == 0x1234 && stream.header.dst == 0xC0DB);

    iface.unsubscribe(&stream.receive);
    iface.destroy();
    Collection!BaseInterface().update_all();
    stream.destroy();
    Collection!Stream().update_all();
}
