module protocol.ezsp.ashv2;

version (ezsp):

import urt.array;
import urt.crc;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.mem.pagepool : Page;
import urt.result;
import urt.string;
import urt.time;

import manager.base;
import manager.collection;

import router.iface;
import router.stream;

//version = DebugASHMessageFlow;

alias ezsp_crc = calculate_crc!(Algorithm.crc16_ezsp);

nothrow @nogc:


//
// EZSP over UART wraps the command stream in a carrier protocol called "Asynchronous Serial Host" described here:
// https://www.silabs.com/documents/public/user-guides/ug101-uart-gateway-protocol-reference.pdf
//

final class ASHInterface : BaseInterface
{
    alias Properties = AliasSeq!(Prop!("stream", stream),
                                 Prop!("window", window),
                                 Prop!("retransmits", retransmits),
                                 Prop!("ack-timeout", ack_timeout));
nothrow @nogc:

    ~this() {}

    enum type_name = "ash";
    enum path = "/interface/ezsp/ash";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ASHInterface, id, flags);
        set_l2mtu(ASH_MAX_MSG_LENGTH);
        _caps |= InterfaceCaps.reliable | InterfaceCaps.ordered;
        mark_set!(typeof(this), "caps")();
    }

    // Properties...

    final inout(Stream) stream() inout pure
        => _stream;
    final void stream(Stream stream)
    {
        if (_stream is stream)
            return;
        if (_subscribed)
        {
            _stream.release_rx_handler(&on_bytes);
            _stream.unsubscribe(&stream_state_change);
            _subscribed = false;
        }
        _stream = stream;
        mark_set!(typeof(this), "stream")();
        restart();
    }

    // ASH sliding-window depth: unacked DATA frames we'll keep on the wire (1-7). Reducing it
    // below the current flight count simply prevents new DATA until enough frames are acknowledged.
    final ubyte window() const pure
        => _max_in_flight;
    final StringResult window(ubyte value)
    {
        if (value < 1 || value > 7)
            return StringResult("window must be between 1 and 7");
        _max_in_flight = value;
        mark_set!(typeof(this), "window")();
        return StringResult.success;
    }

    final ubyte retransmits() const pure
        => _max_retransmits;
    final StringResult retransmits(ubyte value)
    {
        if (value < 1 || value > 4)
            return StringResult("retransmits must be between 1 and 4");
        _max_retransmits = value;
        mark_set!(typeof(this), "retransmits")();
        return StringResult.success;
    }

    final ushort ack_timeout() const pure
        => _ack_timeout_ms;
    final StringResult ack_timeout(ushort value)
    {
        if (value < 50 || value > 3200)
            return StringResult("ack-timeout must be between 50ms and 3200ms");
        _ack_timeout_ms = value;
        mark_set!(typeof(this), "ack-timeout")();
        return StringResult.success;
    }

protected:

    override bool validate() const pure
        => _stream !is null;

    override const(char)[] status_message() const
    {
        if (running)
            return super.status_message();
        if (!_stream || !_stream.running)
            return "Waiting for stream";
        if (!_connected)
            return "Waiting for RSTACK from NCP"; // RST attempt count is in the log + tx-packets
        return super.status_message();
    }

    override CompletionStatus startup()
    {
        if (!_stream || !_stream.running)
            return CompletionStatus.continue_;

        if (!_subscribed)
        {
            _stream.rx_handler = &on_bytes;
            _stream.subscribe(&stream_state_change);
            _subscribed = true;
        }

        MonoTime now = getTime();

        // periodically send RST until the NCP answers RSTACK (delivered via on_bytes)
        if (!_connected && now - _last_event > T_RSTACK_MAX.msecs)
        {
            ++_rst_attempts;
            // report what the NCP sent instead of an RSTACK: a stream of valid ASH DATA frames here
            // means the NCP is mid-session and our RST isn't getting through (usually a flow-control
            // misconfig starving the NCP's UART), not a dead dongle.
            if (_rx_since_rst)
            {
                log.warning("no RSTACK from '", _stream.name, "' (attempt ", _rst_attempts, "); NCP sent ",
                            _rx_since_rst, " bytes instead, first ", _rx_sample_len, ": ", cast(void[])_rx_sample[0 .. _rx_sample_len]);
                _rx_since_rst = 0;
                _rx_sample_len = 0;
            }
            else if (_rst_attempts <= 3 || _rst_attempts % 10 == 0)
                log.warning("no RSTACK from '", _stream.name, "' after ", _rst_attempts, " RST attempts; NCP is silent");
            else
                log.debug_("connecting on '", _stream.name, "'...");

            static immutable ubyte[5] RST = [ ASH_CANCEL_BYTE, 0xC0, 0x38, 0xBC, ASH_FLAG_BYTE ];
            if (Page* page = frame_page(RST.length))
            {
                (cast(ubyte[])page.data)[] = RST[];
                send_frame(_stream, page);
            }

            _last_event = now;

            // The reference protocol makes five reset attempts before declaring the serial path
            // unusable. Restart the stream as well as ASH: an ASH-only restart leaves a stopped or
            // saturated tty output queue intact and every later RST fails behind the same bytes.
            if (_rst_attempts >= 5)
            {
                log.error("no RSTACK after five attempts; restarting stream '", _stream.name, "'");
                _stream.restart();
                return CompletionStatus.continue_;
            }
        }

        return _connected ? CompletionStatus.complete : CompletionStatus.continue_;
    }

    override void online()
    {
        super.online();

        if (Stream s = _stream)
            set_link_speed(s.tx_link_speed, s.rx_link_speed);
    }

    override CompletionStatus shutdown()
    {
        _connected = false;

        _tx_seq = _rx_seq = 0;
        _tx_ack = 0;
        discard_frame(false);
        _rx_accum = 0;

        Message* next;
        while (_tx_in_flight)
        {
            next = _tx_in_flight.next;
            free_message(_tx_in_flight);
            _tx_in_flight = next;
        }
        while (_tx_queue)
        {
            next = _tx_queue.next;
            free_message(_tx_queue);
            _tx_queue = next;
        }
        _tx_queue_len = 0;

        _last_event = MonoTime();
        _rst_attempts = 0;
        _rx_since_rst = 0;
        _rx_sample_len = 0;
        _reject_condition = false;

        if (_subscribed)
        {
            _stream.release_rx_handler(&on_bytes);
            _stream.unsubscribe(&stream_state_change);
            _subscribed = false;
        }

        return CompletionStatus.complete;
    }

    override void update()
    {
        super.update();

        // rx arrives via on_bytes (the stream's rx_handler); only the retransmit timer remains.
        // no ack for the oldest unacked DATA frame within T_RX_ACK: resend it (and everything
        // behind it, since the NCP discards out-of-sequence frames) with the reTx bit set.
        MonoTime now = getTime();
        if (_tx_in_flight && now - _tx_in_flight.send_time >= retransmit_timeout(_tx_in_flight.retries))
        {
            if (_tx_in_flight.retries >= _max_retransmits)
            {
                log.error("link failed: no ack for seq ", _tx_in_flight.seq, " after ", _max_retransmits, " retransmits");
                _stream.restart();
                return;
            }
            resend_in_flight(now);
        }

        send_queued_messages();
    }

    override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*)
    {
        if (packet.type != PacketType.raw || packet.length > ASH_MAX_MSG_LENGTH)
        {
            packet_free(packet);
            return -1;
        }

        // bound the tx queue; unbounded growth during a link stall just delays failure detection
        if (_tx_queue_len >= max_tx_queue)
        {
            log.warning("tx queue full (", max_tx_queue, "); rejecting frame");
            add_tx_drop();
            packet_free(packet);
            return -1;
        }

        Packet* kept = packet_keep(packet);
        Message* msg = kept ? alloc_message() : null;
        if (!msg)
        {
            log.warning("out of memory; rejecting frame");
            packet_free(kept);
            add_tx_drop();
            return -1;
        }
        msg.packet = kept;
        msg.queue_time = getTime();
        add_tx_frame(kept.length);
        if (_connected && tx_ahead() < _max_in_flight)
            send_msg(msg);
        else
        {
            if (!_tx_queue)
                _tx_queue = msg;
            else
            {
                Message* m = _tx_queue;
                while (m.next)
                    m = m.next;
                m.next = msg;
            }
            ++_tx_queue_len;
        }
        return 0;
    }

private:

    enum T_RSTACK_MAX           = 3200;

    enum ASH_CANCEL_BYTE        = 0x1A;
    enum ASH_FLAG_BYTE          = 0x7E;
    enum ASH_ESCAPE_BYTE        = 0x7D;
    enum ASH_SUBSTITUTE_BYTE    = 0x18;
    enum ASH_XON_BYTE           = 0x11;
    enum ASH_XOFF_BYTE          = 0x13;
    enum ASH_TIMEOUT            = -1;
    enum ASH_MAX_LENGTH         = 131;
    enum ASH_MAX_MSG_LENGTH     = 128;
    enum ASH_MAX_CONTROL_LENGTH = 5;

    enum max_tx_queue = 64;

    enum DataAction : ubyte
    {
        accept,
        acknowledge_duplicate,
        reject
    }

    Duration retransmit_timeout(ubyte retries) const
    {
        uint timeout = cast(uint)_ack_timeout_ms << retries;
        if (timeout > 3200)
            timeout = 3200;
        return msecs(timeout);
    }

    struct Message
    {
        Message* next;
        Packet* packet;
        MonoTime queue_time;
        MonoTime send_time;
        ubyte seq;
        ubyte retries;

        const(ubyte)[] payload() const nothrow @nogc
            => cast(const(ubyte)[])packet.data;
    }

    ObjectRef!Stream _stream;
    MonoTime _last_event;
    uint _rst_attempts;     // RST frames sent without an RSTACK; surfaced in status_message
    uint _rx_since_rst;     // bytes received since the last RST while still unconnected
    ubyte _rx_sample_len;
    ubyte[64] _rx_sample;   // first bytes of that pre-connect RX, for diagnosis

    bool _connected;
    bool _subscribed;
    ubyte _ash_version;

    ubyte _max_in_flight = 3; // how many frames we will send without being ack-ed (1-7)
    ubyte _max_retransmits = 3; // resend attempts before declaring the link dead
    ushort _ack_timeout_ms = 800; // base T_RX_ACK; backs off 2x per retry

    ubyte _tx_seq; // the next frame to be sent
    ubyte _tx_ack = 0; // the next frame we expect an ack for

    ubyte tx_ahead() => _tx_seq >= _tx_ack ? cast(ubyte)(_tx_seq - _tx_ack) : cast(ubyte)(_tx_seq - _tx_ack + 8);

    ubyte _rx_seq = 0; // the next frame we expect to receive

    // TODO: received frames pending delivery because we missed one and sent a NAK
    Message* _tx_in_flight; // frames that have been sent but not yet ack-ed
    Message* _tx_queue;    // frames waiting to be sent
    Message* _free_list;
    ushort _tx_queue_len;
    bool _reject_condition;
    uint _tx_retired;   // frames acked; unlike _tx_ack, nested acks cannot bring it back to a value a caller saved

    Packet* _rx_frame;  // the DATA frame being received; any other fits _rx_control, so an ack needs no page
    uint _rx_accum;     // stream bytes seen since the last completed frame (rx-rate stats)
    ubyte _rx_length;
    bool _rx_escape;
    bool _rx_error;     // the frame is lost, and passed over up to its flag
    ubyte[ASH_MAX_CONTROL_LENGTH] _rx_control;

    void stream_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    void on_bytes(Stream, const(void)[] data, MonoTime rx_time)
    {
        const(ubyte)[] input = cast(const(ubyte)[])data;

        // before we're connected, keep a sample of whatever the NCP sends instead of RSTACK, so a
        // wedged/garbage dongle is diagnosable (logged each RST cycle before any hardware reset)
        if (!_connected)
        {
            _rx_since_rst += cast(uint)input.length;
            size_t take = _rx_sample.length - _rx_sample_len;
            if (take > input.length)
                take = input.length;
            _rx_sample[_rx_sample_len .. _rx_sample_len + take] = input[0 .. take];
            _rx_sample_len += cast(ubyte)take;
        }

        foreach (b; input)
        {
            ++_rx_accum;
            switch (b)
            {
                case ASH_XON_BYTE:
                case ASH_XOFF_BYTE:
                    break;
                case ASH_CANCEL_BYTE:
                    discard_frame(false);
                    break;
                case ASH_SUBSTITUTE_BYTE:
                    discard_frame(true);
                    break;
                case ASH_FLAG_BYTE:
                    end_frame(rx_time);
                    if (!_subscribed)
                        return; // torn down beneath the callback; the rest of the input is no longer ours
                    break;
                case ASH_ESCAPE_BYTE:
                    if (!_rx_escape)
                    {
                        _rx_escape = true;
                        break;
                    }
                    goto default;
                default:
                    append_byte(_rx_escape ? b ^ 0x20 : b);
                    _rx_escape = false;
            }
        }
    }

    void append_byte(ubyte b)
    {
        if (_rx_error)
            return;
        if (_rx_length == 0 && (b & 0x80) == 0)
        {
            _rx_frame = alloc_packet!RawFrame(ASH_MAX_LENGTH, 0);
            if (!_rx_frame)
                return discard_frame(true);
        }
        ubyte[] frame = rx_bytes(_rx_frame);
        if (_rx_length == frame.length)
            return discard_frame(true);
        frame[_rx_length++] = b;
    }

    ubyte[] rx_bytes(Packet* packet)
        => packet ? cast(ubyte[])packet.payload : _rx_control[];

    void discard_frame(bool error)
    {
        packet_free(_rx_frame);
        _rx_frame = null;
        _rx_length = 0;
        _rx_escape = false;
        _rx_error = error;
    }

    void end_frame(MonoTime rx_time)
    {
        Packet* packet = _rx_frame;
        size_t length = _rx_length;
        bool lost = _rx_error || _rx_escape;
        _rx_frame = null;
        discard_frame(false);

        if (!lost && length < 3)
        {
            packet_free(packet);
            if (length != 0)
                add_rx_drop();
            return;
        }
        ubyte[] frame = rx_bytes(packet)[0 .. length];
        if (lost || frame[0 .. $ - 2].ezsp_crc() != frame[$ - 2 .. $][0 .. 2].bigEndianToNative!ushort)
        {
            packet_free(packet);
            add_rx_drop();
            reject_frame();
            return;
        }

        add_rx_frame(_rx_accum);
        _rx_accum = 0;
        if (!process_frame(frame[0 .. $ - 2], rx_time))
        {
            packet_free(packet);
            return;
        }

        packet.consume_prefix(1);
        packet.truncate(length - 3);
        packet.creation_time = rx_time;
        ubyte[] data = cast(ubyte[])packet.payload;
        randomise(data, data);

        version (DebugASHMessageFlow)
            log.tracef("<-- DATA: {0}", cast(void[])data);

        incoming_packet(packet);
    }

    // true for a DATA frame to deliver
    bool process_frame(const(ubyte)[] frame, MonoTime timestamp)
    {
        ubyte control = frame.popFront;

        // check for RSTACK
        if (control == 0xC1)
        {
            if (frame.length == 2)
            {
                _ash_version = frame[0];
                ubyte code = frame[1];

                if (_ash_version == 2)
                    _connected = true;

                if (_connected)
                {
                    log.info("connected, code=", code, " (after ", _rst_attempts, " RST attempts)");
                    _rst_attempts = 0;
                    _rx_since_rst = 0;
                    _rx_sample_len = 0;
                }
                else
                    log.warning("connection failed; unsupported ASH version=", _ash_version, " code=", code);
                return false;
            }
        }
        if (!_connected)
            return false;

        // check for ERROR
        if (control == 0xC2)
        {
            if (frame.length == 2)
            {
                ubyte ver = frame[0];
                ubyte code = frame[1];
                log.warning("received ERROR frame, code=", code);
            }
            _stream.restart();
            return false;
        }

        bool data_frame = (control & 0x80) == 0;
        bool ack_frame = (control & 0xE0) == 0x80;
        bool nak_frame = (control & 0xE0) == 0xA0;
        if (!data_frame && !ack_frame && !nak_frame)
        {
            reject_frame();
            return false;
        }

        ubyte ack_num = control & 7;
        int ack_ahead = ack_num >= _tx_ack ? ack_num - _tx_ack : ack_num - _tx_ack + 8;
        if (ack_ahead > tx_ahead())
        {
            reject_frame();
            return false;
        }

        // ackNum is independent from the DATA payload and frmNum. It remains valid even when the
        // payload is a duplicate or out of sequence, so process it before DATA disposition.
        ack_in_flight(ack_num, timestamp);

        if (ack_frame)
        {
            version (DebugASHMessageFlow)
                log.tracef("<-- ACK [{0,02x}]", control);
            send_queued_messages();
            return false;
        }
        if (nak_frame)
        {
            version (DebugASHMessageFlow)
                log.tracef("<-- NAK [{0,02x}]", control);
            if (_tx_in_flight)
            {
                log.debug_("NAK received; resending from seq ", _tx_in_flight.seq);
                resend_in_flight(getTime());
            }
            send_queued_messages();
            return false;
        }

        // DATA frame
        if (frame.length < 3)
        {
            reject_frame();
            return false;
        }

        ubyte frm_num = (control >> 4) & 7;
        bool retransmit = (control & 0x08) != 0;

        final switch (data_action(frm_num, _rx_seq, retransmit))
        {
            case DataAction.acknowledge_duplicate:
                ash_ack(_rx_seq, false);
                return false;
            case DataAction.reject:
                reject_frame();
                return false;
            case DataAction.accept:
                break;
        }

        _rx_seq = (_rx_seq + 1) & 7;
        _reject_condition = false;
        ash_ack(_rx_seq, false);
        send_queued_messages();
        return true;
    }

    // a send can deliver an ack that retires frames and queues new ones, so an ack ends the pass and the timer resends what is still due
    void resend_in_flight(MonoTime now)
    {
        immutable uint retired = _tx_retired;
        for (Message* m = _tx_in_flight; m; m = m.next)
        {
            log.warning("retransmit seq ", m.seq, " (attempt ", m.retries + 1, " of ", _max_retransmits, ")");
            m.send_time = now;
            ++m.retries;
            if (!ash_send(m.payload(), m.seq, _rx_seq, true) || !_connected || _tx_retired != retired)
                break;
        }
    }

    void reject_frame()
    {
        if (!_connected || _reject_condition)
            return;
        _reject_condition = true;
        ash_nak(_rx_seq, false);
    }

    void ack_in_flight(ubyte ack_num, MonoTime timestamp)
    {
        while (_tx_ack != ack_num)
        {
            if (!_tx_in_flight || _tx_in_flight.seq != _tx_ack)
            {
                log.errorf("ASH acknowledgement stream corrupt: expected seq {0}, got ack {1}; restarting link", _tx_ack, ack_num);
                restart();
                return;
            }

            Message* msg = _tx_in_flight;
            update_time_stats(msg, timestamp);
            ++_tx_retired;
            _tx_in_flight = _tx_in_flight.next;
            free_message(msg);

            _tx_ack = (_tx_ack + 1) & 7;
        }

    }

    void send_queued_messages()
    {
        while (_connected && _tx_queue && tx_ahead < _max_in_flight)
        {
            Message* msg = _tx_queue;
            _tx_queue = msg.next;
            --_tx_queue_len;
            send_msg(msg);
        }
    }

    Message* alloc_message()
    {
        Message* msg = _free_list;
        if (msg)
            _free_list = msg.next;
        else
        {
            msg = alloc!Message();
            if (!msg)
                return null;
        }
        *msg = Message();
        return msg;
    }

    void free_message(Message* message)
    {
        packet_free(message.packet);
        message.packet = null;
        message.next = _free_list;
        _free_list = message;
    }

    void update_time_stats(Message* msg, MonoTime now)
    {
        uint wait_us = cast(uint)(msg.send_time - msg.queue_time).as!"usecs";
        uint service_us = cast(uint)(now - msg.send_time).as!"usecs";

        update_service_times(wait_us, service_us);
    }

    // the frame is in flight before it is sent: a send the line refuses is a lost frame, which the retransmit timer resends
    void send_msg(Message* msg)
    {
        msg.next = null;
        msg.send_time = getTime();
        msg.seq = _tx_seq;
        if (!_tx_in_flight)
            _tx_in_flight = msg;
        else
        {
            Message* m = _tx_in_flight;
            while (m.next)
                m = m.next;
            m.next = msg;
        }
        _tx_seq = (_tx_seq + 1) & 7;
        ash_send(msg.payload(), msg.seq, _rx_seq, false);
    }

    bool ash_ack(ubyte ack, bool ready, bool nak = false)
    {
        ubyte control = 0x80 | (nak ? 0x20 : 0) | (ready << 3) | (ack & 7);

        version (DebugASHMessageFlow)
            log.tracef("--> {0} [x{1, 02x}]", nak ? "NAK" : "ACK", control);

        ubyte[3] raw = [ control, 0, 0 ];
        raw[1 .. 3] = raw[0 .. 1].ezsp_crc().nativeToBigEndian;
        return ash_frame(raw[]);
    }

    bool ash_nak(ubyte ack, bool ready)
        => ash_ack(ack, ready, true);

    bool ash_send(const(ubyte)[] msg, ubyte seq, ubyte ack, bool retransmit)
    {
        ubyte[256] frame = void;

        ubyte control = ((seq & 7) << 4) | (ack & 7) | (retransmit << 3);
        frame[0] = control;

        randomise(msg, frame[1..$]);

        ushort crc = frame[0 .. 1 + msg.length].ezsp_crc();
        frame[1 + msg.length .. 3 + msg.length][0..2] = crc.nativeToBigEndian;

        version (DebugASHMessageFlow)
            log.tracef("--> [x{0, 02x}]: {1}", control, cast(void[])msg);

        return ash_frame(frame[0 .. 1 + msg.length + 2]);
    }

    // every frame but RST is stuffed, the CRC included
    bool ash_frame(const(ubyte)[] raw)
    {
        size_t length = raw.length + 1;
        foreach (b; raw)
            length += needs_escape(b);
        Page* page = frame_page(length);
        if (!page)
            return false;
        ubyte[] stuffed = cast(ubyte[])page.data;
        stuffed[stuff_bytes(raw, stuffed)] = ASH_FLAG_BYTE;
        return send_frame(_stream, page) == 0;
    }

    static bool needs_escape(ubyte b) pure
        => b == ASH_FLAG_BYTE || b == ASH_ESCAPE_BYTE || b == ASH_XON_BYTE || b == ASH_XOFF_BYTE ||
           b == ASH_SUBSTITUTE_BYTE || b == ASH_CANCEL_BYTE;

    static size_t stuff_bytes(const(ubyte)[] input, ubyte[] output) pure
    {
        size_t len;
        foreach (b; input)
        {
            if (needs_escape(b))
            {
                output[len++] = ASH_ESCAPE_BYTE;
                output[len++] = b ^ 0x20;
            }
            else
                output[len++] = b;
        }
        return len;
    }

    static DataAction data_action(ubyte frame_number, ubyte expected, bool retransmit) pure
    {
        if (frame_number == expected)
            return DataAction.accept;
        return retransmit ? DataAction.acknowledge_duplicate : DataAction.reject;
    }

    static void randomise(const(ubyte)[] data, ubyte[] buffer) pure
    {
        ubyte rand = 0x42;
        foreach (i, b; data)
        {
            buffer[i] = b ^ rand;
            ubyte b1 = cast(ubyte)-(rand & 1) & 0xB8;
            rand = (rand >> 1) ^ b1;
        }
    }
}

unittest
{
    static size_t unstuff_bytes(ubyte[] buffer, size_t start, size_t end) pure
    {
        size_t len;
        for (size_t i = start; i < end; ++i)
        {
            ubyte b = buffer[i];
            if (b == ASHInterface.ASH_ESCAPE_BYTE)
            {
                if (++i == end)
                    return size_t.max;
                b = buffer[i] ^ 0x20;
            }
            buffer[start + len++] = b;
        }
        return len;
    }

    enum max_encoded_length = ASHInterface.ASH_MAX_LENGTH * 2 + 1;

    immutable ubyte[6] reserved = [ 0x7E, 0x7D, 0x11, 0x13, 0x18, 0x1A ];
    ubyte[131] original;
    foreach (i, ref b; original)
        b = reserved[i % reserved.length];

    ubyte[263] encoded = void;
    size_t encoded_len = ASHInterface.stuff_bytes(original[], encoded[]);
    assert(encoded_len == original.length * 2);

    size_t decoded_len = unstuff_bytes(encoded[], 0, encoded_len);
    assert(decoded_len == original.length);
    assert(encoded[0 .. decoded_len] == original[]);

    encoded[0] = 0x7D;
    assert(unstuff_bytes(encoded[], 0, 1) == size_t.max);

    assert(ASHInterface.data_action(3, 3, false) == ASHInterface.DataAction.accept);
    assert(ASHInterface.data_action(2, 3, true) == ASHInterface.DataAction.acknowledge_duplicate);
    assert(ASHInterface.data_action(4, 3, false) == ASHInterface.DataAction.reject);

    // ACK 0x8B's CRC carries XOFF and NAK 0xA0's a Cancel; every ACK and NAK reaches the line stuffed
    static class Line : Stream
    {
    nothrow @nogc:
        ~this() {}
        enum type_name = "ash-test-line";
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Line, id, flags);
        }
        override ptrdiff_t transmit(const(void)[] data)
        {
            output ~= cast(const(ubyte)[])data;
            if (auto hook = on_transmit)
            {
                on_transmit = null;
                hook();
            }
            return data.length;
        }
        void push(const(void)[] data)
        {
            incoming(data, getTime());
        }
        Array!ubyte output;
        void delegate() nothrow @nogc on_transmit;
    }

    Line line = Collection!Line().create("ash-test-line");
    ASHInterface ash = Collection!ASHInterface().create("ash-test");
    scope (exit)
    {
        ash.destroy();
        line.destroy();
        foreach (_; 0 .. 4)
            Collection!Stream().update_all();
    }
    foreach (_; 0 .. 4)
        Collection!Stream().update_all();
    assert(line.running);
    ash._stream = line;

    foreach (ubyte ack; 0 .. 8)
    {
        foreach (ready; [false, true])
        {
            foreach (nak; [false, true])
            {
                line.output.clear();
                assert(ash.ash_ack(ack, ready, nak));
                ubyte[8] wire = 0;
                assert(line.output.length <= wire.length && line.output[$ - 1] == ASHInterface.ASH_FLAG_BYTE);
                wire[0 .. line.output.length] = line.output[];
                foreach (b; wire[0 .. line.output.length - 1])
                    assert(b == ASHInterface.ASH_ESCAPE_BYTE || !ASHInterface.needs_escape(b));
                size_t length = unstuff_bytes(wire[], 0, line.output.length - 1);
                assert(length == 3 && wire[0] == (0x80 | (nak ? 0x20 : 0) | (ready << 3) | ack));
                assert(wire[1 .. 3] == wire[0 .. 1].ezsp_crc().nativeToBigEndian);
            }
        }
    }

    // an EZSP command goes through the client's queue and ASH's framing to the line, and its response back to the caller
    {
        import manager.expression : NamedArgument;
        import protocol.ezsp.client : EZSPClient;
        import protocol.ezsp.commands : EZSP_GetConfigurationValue, EzspConfigId, EzspStatus;

        static void put(ref Array!ubyte wire, ubyte control, const(ubyte)[] data)
        {
            ubyte[ASHInterface.ASH_MAX_LENGTH] raw = void;
            raw[0] = control;
            if (control & 0x80)
                raw[1 .. 1 + data.length] = data[];
            else
                ASHInterface.randomise(data, raw[1 .. $]);
            size_t n = 1 + data.length;
            raw[n .. n + 2] = raw[0 .. n].ezsp_crc().nativeToBigEndian;
            ubyte[max_encoded_length] stuffed = void;
            size_t m = ASHInterface.stuff_bytes(raw[0 .. n + 2], stuffed[]);
            stuffed[m++] = ASHInterface.ASH_FLAG_BYTE;
            wire ~= stuffed[0 .. m];
        }

        static void ncp_frame(Line wire, ubyte control, const(ubyte)[] data)
        {
            Array!ubyte frame;
            put(frame, control, data);
            wire.push(frame[]);
        }

        static size_t host_data(Line wire, ref ubyte control, ubyte[] payload, size_t nth = size_t.max, bool clear = true)
        {
            size_t found, start, k;
            ubyte[max_encoded_length] frame = void;
            foreach (i, b; wire.output[])
            {
                if (b == ASHInterface.ASH_CANCEL_BYTE)
                    start = i + 1;
                if (b != ASHInterface.ASH_FLAG_BYTE)
                    continue;
                size_t n = i - start;
                frame[0 .. n] = wire.output[start .. i];
                start = i + 1;
                n = unstuff_bytes(frame[], 0, n);
                if (n < 3 || (frame[0] & 0x80) || frame[n - 2 .. n] != frame[0 .. n - 2].ezsp_crc().nativeToBigEndian)
                    continue;
                if (nth != size_t.max && k++ != nth)
                    continue;
                control = frame[0];
                found = n - 3;
                ASHInterface.randomise(frame[1 .. n - 2], payload);
            }
            if (clear)
                wire.output.clear();
            return found;
        }

        static struct Caller
        {
        nothrow @nogc:
            void read(EzspStatus status, ushort value)
            {
                ++calls;
                got_status = status;
                got = value;
            }
            void read_for(void*, EzspStatus status, ushort value)
            {
                read(status, value);
            }
            uint calls;
            ushort got;
            EzspStatus got_status = EzspStatus.SPI_ERR_FATAL;
        }
        static immutable ubyte[2] rstack = [ 0x02, 0x0B ];
        static immutable ubyte[7] version_reply = [ 0, 0x80, 0x00, 13, 2, 0x00, 0x74 ];
        static immutable ubyte[6] request = [ 1, 0x00, 0x01, 0x52, 0x00, EzspConfigId.NEIGHBOR_TABLE_SIZE ];
        static immutable ubyte[8] response = [ 1, 0x80, 0x01, 0x52, 0x00, EzspStatus.SUCCESS, 0x10, 0x00 ];

        Line wire = Collection!Line().create("ash-loop-line");
        foreach (_; 0 .. 2)
            Collection!Stream().update_all();
        ASHInterface link = Collection!ASHInterface().create("ash-loop", ObjectFlags.none, NamedArgument("stream", wire));
        Collection!BaseInterface().update_all();
        ncp_frame(wire, 0xC1, rstack[]);
        Collection!BaseInterface().update_all();
        assert(link.running);

        EZSPClient client = Collection!EZSPClient().create("ezsp-loop", ObjectFlags.none, NamedArgument("ash-interface", link));
        scope (exit)
        {
            client.destroy();
            link.destroy();
            wire.destroy();
            foreach (_; 0 .. 4)
            {
                Collection!EZSPClient().update_all();
                Collection!BaseInterface().update_all();
                Collection!Stream().update_all();
            }
        }
        Collection!EZSPClient().update_all();
        ubyte control;
        ubyte[ASHInterface.ASH_MAX_LENGTH] payload;
        assert(host_data(wire, control, payload[]) == 4 && control == 0x00 && payload[0 .. 4] == [ 0, 0x00, 0x00, 13 ]);
        ncp_frame(wire, 0x01, version_reply[]);
        Collection!EZSPClient().update_all();
        assert(client.running);

        wire.output.clear();
        Caller caller;
        assert(client.send_command!EZSP_GetConfigurationValue(&caller.read, EzspConfigId.NEIGHBOR_TABLE_SIZE));
        assert(host_data(wire, control, payload[]) == request.length && control == 0x11);
        assert(payload[0 .. request.length] == request[], "the header sits in front of the serialised parameters");
        ncp_frame(wire, 0x12, response[]);
        assert(caller.calls == 1 && caller.got_status == EzspStatus.SUCCESS && caller.got == 16);
        assert(client.queued_count == 0);

        // an observer of the outgoing frame submits or cancels while the request is on its way down
        static struct Observer
        {
        nothrow @nogc:
            void sent(const(Packet)*, BaseInterface, PacketDirection, void*)
            {
                if (!armed)
                    return;
                armed = false;
                if (cancel)
                    client.cancel_request(sending);
                else
                    assert(client.send_command!EZSP_GetConfigurationValue(&nested.read, EzspConfigId.NEIGHBOR_TABLE_SIZE));
            }
            EZSPClient client;
            void* sending;
            Caller nested;
            bool armed, cancel;
        }
        static void exchange(Line wire, ubyte frame, ubyte seq)
        {
            ubyte control;
            ubyte[ASHInterface.ASH_MAX_LENGTH] payload;
            ubyte[request.length] expect = request;
            expect[0] = seq;
            assert(host_data(wire, control, payload[]) == request.length && control == (frame << 4 | frame));
            assert(payload[0 .. request.length] == expect[]);
            ubyte[response.length] reply = response;
            reply[0] = seq;
            ncp_frame(wire, cast(ubyte)(frame << 4 | (frame + 1)), reply[]);
        }
        Observer observer = Observer(client);
        PacketFilter outgoing;
        outgoing.type = PacketType.raw;
        outgoing.direction = PacketDirection.outgoing;
        link.subscribe(&observer.sent, outgoing);
        scope (exit) link.unsubscribe(&observer.sent);

        Caller first;
        observer.armed = true;
        assert(client.send_command!EZSP_GetConfigurationValue(&first.read, EzspConfigId.NEIGHBOR_TABLE_SIZE));
        assert(client.queued_count == 2, "a request submitted under a send waits behind it");
        exchange(wire, 2, 2);
        assert(first.calls == 1 && first.got_status == EzspStatus.SUCCESS && observer.nested.calls == 0);
        exchange(wire, 3, 3);
        assert(observer.nested.calls == 1 && observer.nested.got_status == EzspStatus.SUCCESS && client.queued_count == 0);

        Caller cancelled;
        observer.armed = observer.cancel = true;
        observer.sending = &cancelled;
        assert(client.send_command!EZSP_GetConfigurationValue(&cancelled.read_for, EzspConfigId.NEIGHBOR_TABLE_SIZE, &cancelled));
        assert(cancelled.calls == 1 && cancelled.got_status != EzspStatus.SUCCESS, "a request cancelled under its own send fails once");
        exchange(wire, 4, 4);
        assert(cancelled.calls == 1 && client.queued_count == 0, "its response is consumed in order and reaches no one");

        // with two outstanding, a request submitted under a send still reaches the line behind it, and both replies resolve in order
        assert(client.concurrency(2));
        Caller ahead;
        observer.armed = true;
        observer.cancel = false;
        observer.nested = Caller();
        assert(client.send_command!EZSP_GetConfigurationValue(&ahead.read, EzspConfigId.NEIGHBOR_TABLE_SIZE));
        ubyte[request.length] expect = request;
        expect[0] = 5;
        assert(host_data(wire, control, payload[], 0, false) == request.length && control == 0x55 && payload[0 .. request.length] == expect[]);
        expect[0] = 6;
        assert(host_data(wire, control, payload[], 1) == request.length && control == 0x65 && payload[0 .. request.length] == expect[]);
        ubyte[response.length] reply = response;
        reply[0] = 5;
        ncp_frame(wire, 0x57, reply[]);
        reply[0] = 6;
        ncp_frame(wire, 0x67, reply[]);
        assert(ahead.calls == 1 && ahead.got_status == EzspStatus.SUCCESS && observer.nested.calls == 1 && observer.nested.got_status == EzspStatus.SUCCESS);
        assert(client.queued_count == 0);
        assert(client.concurrency(1));

        // a full queue admits a request in place of a queued DEI request, which fails once
        Caller flood;
        foreach (_; 0 .. 32)
            assert(client.send_command!EZSP_GetConfigurationValue(&flood.read, EzspConfigId.NEIGHBOR_TABLE_SIZE, null, 0, true));
        Caller urgent;
        assert(client.send_command!EZSP_GetConfigurationValue(&urgent.read, EzspConfigId.NEIGHBOR_TABLE_SIZE));
        assert(flood.calls == 1 && flood.got_status != EzspStatus.SUCCESS && urgent.calls == 0);
        assert(client.queued_count == 32);

        // a request failed by shutdown may cancel itself or another from its callback
        static struct Canceller
        {
        nothrow @nogc:
            void read_for(void* user_data, EzspStatus, ushort)
            {
                ++calls;
                client.cancel_request(user_data);
            }
            EZSPClient client;
            uint calls;
        }
        Canceller sent = Canceller(client), waiting = Canceller(client);
        assert(client.send_command!EZSP_GetConfigurationValue(&sent.read_for, EzspConfigId.NEIGHBOR_TABLE_SIZE, &waiting));
        assert(client.send_command!EZSP_GetConfigurationValue(&waiting.read_for, EzspConfigId.NEIGHBOR_TABLE_SIZE, &waiting));
        client.restart();
        assert(sent.calls == 1 && waiting.calls == 1 && client.queued_count == 0);

        // the link going down under a send, or under a retransmit, leaves nothing linked and its frames released
        Line line2 = Collection!Line().create("ash-reenter-line");
        foreach (_; 0 .. 2)
            Collection!Stream().update_all();
        ASHInterface link2 = Collection!ASHInterface().create("ash-reenter", ObjectFlags.none, NamedArgument("stream", line2));
        scope (exit)
        {
            link2.destroy();
            line2.destroy();
            foreach (_; 0 .. 4)
            {
                Collection!BaseInterface().update_all();
                Collection!Stream().update_all();
            }
        }
        static struct Restarter
        {
        nothrow @nogc:
            void restart()
            {
                link.restart();
            }
            ASHInterface link;
        }
        Restarter restarter = Restarter(link2);
        foreach (nak; [false, true])
        {
            Collection!BaseInterface().update_all();
            ncp_frame(line2, 0xC1, rstack[]);
            Collection!BaseInterface().update_all();
            assert(link2.running && link2._connected);
            foreach (_; 0 .. 4)
                assert(link2.forward(alloc_packet!RawFrame(request[])) == 0);
            assert(link2.tx_ahead() == 3 && link2._tx_queue_len == 1);
            line2.on_transmit = &restarter.restart;
            ncp_frame(line2, nak ? 0xA0 : 0x81, null);
            assert(!link2._connected && !link2._tx_in_flight && !link2._tx_queue && !link2._tx_queue_len);
            for (ASHInterface.Message* m = link2._free_list; m; m = m.next)
                assert(!m.packet);
        }

        // an ack delivered under a retransmit ends the pass: the frames it queues go out fresh, and the timer resends what is still due
        static struct Acker
        {
        nothrow @nogc:
            void ack()
            {
                ubyte control = controls[sent++];
                if (sent < count)
                    line.on_transmit = &ack;
                ncp_frame(line, control, null);
            }
            Line line;
            ubyte[2] controls;
            uint count, sent;
        }
        Acker acker = Acker(line2, [ 0x82, 0 ], 1);
        Collection!BaseInterface().update_all();
        ncp_frame(line2, 0xC1, rstack[]);
        Collection!BaseInterface().update_all();
        assert(link2.running && link2._connected);
        foreach (_; 0 .. 3)
            assert(link2.forward(alloc_packet!RawFrame(request[])) == 0);
        ncp_frame(line2, 0x81, null);
        assert(link2._tx_in_flight.seq == 1 && link2._free_list && !link2._free_list.packet);
        line2.on_transmit = &acker.ack;
        link2._ack_timeout_ms = 0;
        link2.update();
        assert(link2._tx_in_flight && link2._tx_in_flight.seq == 2 && !link2._tx_in_flight.next && link2._tx_in_flight.retries == 0);
        link2.update();
        assert(link2._tx_in_flight.seq == 2 && link2._tx_in_flight.retries == 1);

        void reconnect()
        {
            link2.restart();
            Collection!BaseInterface().update_all();
            ncp_frame(line2, 0xC1, rstack[]);
            Collection!BaseInterface().update_all();
            assert(link2.running && link2._connected);
            link2._max_in_flight = 7;
        }
        foreach (acks; [ 1, 2 ])
        {
            // fifteen messages exist, so fourteen submitted leave one spare to recycle
            reconnect();
            foreach (_; 0 .. 15)
                assert(link2.forward(alloc_packet!RawFrame(request[])) == 0);
            reconnect();
            foreach (_; 0 .. 14)
                assert(link2.forward(alloc_packet!RawFrame(request[])) == 0);
            assert(link2.tx_ahead() == 7 && link2._tx_queue_len == 7);
            acker = Acker(line2, [ 0x87, 0x80 ], acks);
            line2.on_transmit = &acker.ack;
            link2.update();
            uint fresh;
            for (ASHInterface.Message* m = link2._tx_in_flight; m; m = m.next, ++fresh)
                assert(m.packet && m.retries == 0, "frames queued under a retransmit go out fresh, though their sequence numbers wrap onto the batch's");
            assert(acker.sent == acks && fresh == 8 - acks && !link2._tx_queue_len);
        }

        static struct Receiver
        {
        nothrow @nogc:
            void received(const(Packet)* packet, BaseInterface, PacketDirection, void*)
            {
                ++frames;
                bytes ~= cast(const(ubyte)[])packet.data;
                if (keep)
                {
                    kept = packet_retain(packet);
                    shared_page = kept is packet;
                    keep = false;
                }
                if (teardown)
                    teardown.restart();
            }
            uint frames;
            Array!ubyte bytes;
            Packet* kept;
            bool keep, shared_page;
            ASHInterface teardown;
        }
        Receiver receiver;
        PacketFilter incoming;
        incoming.type = PacketType.raw;
        link2.subscribe(&receiver.received, incoming);
        scope (exit) link2.unsubscribe(&receiver.received);

        ubyte[256] data = void;
        foreach (i, ref b; data)
            b = cast(ubyte)i;
        Array!ubyte bytes;
        void begin()
        {
            reconnect();
            receiver.frames = 0;
            receiver.bytes.clear();
            line2.output.clear();
            bytes.clear();
        }

        begin();
        put(bytes, 0x00, reserved[]);
        put(bytes, 0x80, null);
        size_t first_flag;
        while (bytes[first_flag] != ASHInterface.ASH_FLAG_BYTE)
            ++first_flag;
        foreach (split; 0 .. bytes.length + 1)
        {
            link2._rx_seq = 0;
            receiver.frames = 0;
            receiver.bytes.clear();
            line2.push(bytes[0 .. split]);
            assert((link2._rx_frame !is null) == (split > 0 && split <= first_flag), "a page is held only while a DATA frame is partly received");
            line2.push(bytes[split .. $]);
            assert(receiver.frames == 1 && receiver.bytes[] == reserved[] && !link2._rx_frame && !link2._rx_length);
        }

        foreach (bytewise; [false, true])
        {
            begin();
            foreach (ubyte i; 0 .. 4)
                put(bytes, cast(ubyte)(i << 4), data[i * 64 .. (i + 1) * 64]);
            if (bytewise)
            {
                foreach (ref b; bytes[])
                    line2.push((&b)[0 .. 1]);
            }
            else
                line2.push(bytes[]);
            assert(receiver.frames == 4 && receiver.bytes[] == data[]);
        }

        begin();
        ulong dropped = link2.rx_dropped;
        immutable ubyte[13] noise = [ 0x55, 0xAA, 0x33, 0x44, 0x7E, 0x01, 0x02, 0x1A, 0x03, 0x18, 0x7E, 0x7D, 0x7E ];
        bytes ~= noise[];
        size_t start = bytes.length;
        put(bytes, 0x00, data[0x20 .. 0x30]);
        bytes.insert(start + 3, cast(ubyte)ASHInterface.ASH_XOFF_BYTE);
        line2.push(bytes[]);
        assert(receiver.frames == 1 && receiver.bytes[] == data[0x20 .. 0x30]);
        assert(link2.rx_dropped == dropped + 3);

        begin();
        put(bytes, 0x00, data[0 .. ASHInterface.ASH_MAX_MSG_LENGTH]);
        line2.push(bytes[]);
        assert(receiver.frames == 1 && receiver.bytes[] == data[0 .. ASHInterface.ASH_MAX_MSG_LENGTH]);
        foreach (ubyte lead; [ 0x15, 0xFF ])
        {
            begin();
            dropped = link2.rx_dropped;
            foreach (_; 0 .. ASHInterface.ASH_MAX_LENGTH + 1)
                bytes ~= lead;
            line2.push(bytes[]);
            assert(link2._rx_error && !link2._rx_frame && line2.output.length == 0);
            bytes.clear();
            bytes ~= cast(ubyte)ASHInterface.ASH_FLAG_BYTE;
            put(bytes, 0x00, reserved[]);
            line2.push(bytes[]);
            assert(link2.rx_dropped == dropped + 1 && receiver.frames == 1 && receiver.bytes[] == reserved[]);
        }

        begin();
        put(bytes, 0x00, reserved[]);
        line2.push(bytes[0 .. 4]);
        assert(link2._rx_frame);
        immutable ubyte[1] substitute = [ ASHInterface.ASH_SUBSTITUTE_BYTE ];
        line2.push(substitute[]);
        assert(!link2._rx_frame && link2._rx_error);
        line2.push(bytes[4 .. $]);
        assert(receiver.frames == 0 && line2.output[0] == 0xA0);
        line2.output.clear();
        line2.push(bytes[]);
        assert(receiver.frames == 1 && receiver.bytes[] == reserved[] && line2.output[0] == 0x81);

        // the pool cannot be made to refuse a page, so this sets the state a refusal leaves
        begin();
        assert(link2.forward(alloc_packet!RawFrame(request[])) == 0);
        line2.output.clear();
        put(bytes, 0x00, reserved[]);
        line2.push(bytes[0 .. 1]);
        link2.discard_frame(true);
        line2.push(bytes[1 .. $]);
        assert(receiver.frames == 0 && link2._reject_condition && line2.output[0] == 0xA0);
        ncp_frame(line2, 0x81, null);
        assert(!link2._tx_in_flight);
        ncp_frame(line2, 0x09, reserved[]);
        assert(receiver.frames == 1 && receiver.bytes[] == reserved[] && !link2._reject_condition);

        begin();
        receiver.keep = true;
        put(bytes, 0x00, data[0 .. 16]);
        put(bytes, 0x10, data[16 .. 32]);
        line2.push(bytes[]);
        assert(receiver.frames == 2 && receiver.shared_page);
        assert(cast(const(ubyte)[])receiver.kept.data == data[0 .. 16] && receiver.kept.payload.ptr);
        packet_free(receiver.kept);

        begin();
        receiver.teardown = link2;
        put(bytes, 0x00, reserved[]);
        put(bytes, 0x10, reserved[]);
        line2.push(bytes[]);
        assert(receiver.frames == 1 && !link2._subscribed && !link2._rx_frame && !link2._rx_length);
        receiver.teardown = null;
        begin();
        put(bytes, 0x00, reserved[]);
        line2.push(bytes[0 .. 4]);
        assert(link2._rx_frame);
        link2.restart();
        assert(!link2._rx_frame && !link2._rx_length);
    }
}
