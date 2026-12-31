module router.iface.wpan;

import urt.array;
import urt.driver.wpan : num_wpan;
import urt.endian;
import urt.mem : alloc, free;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.plugin;

import router.iface;
import router.iface.address;
import router.iface.mac;
import router.iface.packet;

nothrow @nogc:


version (wpan)
{
    version (unittest) enum has_ping = true;
    else enum has_ping = num_wpan > 0;
}
else
    enum has_ping = false;

enum WpanFrameType : ubyte
{
    beacon,
    data,
    ack,
    command,
    reserved,
    multipurpose,
    fragment,
    extended,
}

enum WpanAddressMode : ubyte
{
    none = 0,
    short_ = 2,
    extended = 3,
}

enum ushort wpan_broadcast_short = 0xFFFF;
enum ushort wpan_no_short_address = 0xFFFE;


// The payload is the whole MAC frame from the frame control field, without FCS; the sequence
// number, security header and IEs are read from there.
struct WpanFrame
{
    enum Type = PacketType.wpan;
nothrow @nogc:

    ushort frame_control;
    byte rssi;              // dBm
    ubyte lqi;
    ushort dst_pan;         // wpan_broadcast_pan where the frame elides it
    ushort src_pan;
    EUI64 dst;              // extended address, or a short address in the low 16 bits of ul
    EUI64 src;

    WpanFrameType frame_type() const pure
        => cast(WpanFrameType)(frame_control & 0x7);
    bool pan_compression() const pure
        => (frame_control & 0x0040) != 0;
    bool seq_suppressed() const pure
        => frame_version == 2 && (frame_control & 0x0100) != 0;
    WpanAddressMode dst_mode() const pure
        => cast(WpanAddressMode)((frame_control >> 10) & 0x3);
    ubyte frame_version() const pure
        => (frame_control >> 12) & 0x3;
    WpanAddressMode src_mode() const pure
        => cast(WpanAddressMode)((frame_control >> 14) & 0x3);

    // 802.15.4-2015 table 7-2; earlier versions carry a PAN with every address unless compressed
    bool dst_pan_present() const pure
    {
        WpanAddressMode dm = dst_mode, sm = src_mode;
        if (frame_version != 2)
            return dm != WpanAddressMode.none;
        if (dm == WpanAddressMode.none)
            return sm == WpanAddressMode.none && pan_compression;
        if (sm == WpanAddressMode.none || (dm == WpanAddressMode.extended && sm == WpanAddressMode.extended))
            return !pan_compression;
        return true;
    }

    bool src_pan_present() const pure
    {
        WpanAddressMode dm = dst_mode, sm = src_mode;
        if (sm == WpanAddressMode.none || pan_compression)
            return false;
        return !(frame_version == 2 && dm == WpanAddressMode.extended && sm == WpanAddressMode.extended);
    }

    // TODO: multipurpose, fragment and extended frames have their own header formats and are refused
    static bool has_general_header(ushort frame_control) pure
    {
        return (frame_control & 0x7) <= WpanFrameType.command && ((frame_control >> 12) & 0x3) != 3 &&
               ((frame_control >> 10) & 0x3) != 1 && ((frame_control >> 14) & 0x3) != 1;
    }

    size_t parse(const(ubyte)[] frame) pure
    {
        if (frame.length < 2)
            return 0;
        frame_control = frame[0 .. 2][0 .. 2].littleEndianToNative!ushort;
        if (!has_general_header(frame_control))
            return 0;
        size_t offset = seq_suppressed ? 2 : 3;
        if (frame.length < offset)
            return 0;

        dst_pan = wpan_broadcast_pan;
        dst = EUI64.init;
        src = EUI64.init;

        if (dst_pan_present && !read_pan(frame, offset, dst_pan))
            return 0;
        if (dst_mode != WpanAddressMode.none && !read_address(frame, offset, dst_mode, dst))
            return 0;
        // an elided source PAN is the destination's
        src_pan = src_mode != WpanAddressMode.none ? dst_pan : wpan_broadcast_pan;
        if (src_pan_present && !read_pan(frame, offset, src_pan))
            return 0;
        if (src_mode != WpanAddressMode.none && !read_address(frame, offset, src_mode, src))
            return 0;
        return offset;
    }

    // a universal address holds 48 bits: a short address under its PAN, or the low 48 of an extended one
    // TODO: EUI-64 does not fit the universal address; an OUI collision aliases two radios in an address table
    static ulong extract_src(const(Packet)* p) pure nothrow @nogc
    {
        ref const f = p.hdr!WpanFrame();
        ulong addr = universal(f.src, f.src_mode, f.src_pan);
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.wpan) << 60;
        return addr;
    }

    static ulong extract_dst(const(Packet)* p) pure nothrow @nogc
    {
        ref const f = p.hdr!WpanFrame();
        ulong addr = universal(f.dst, f.dst_mode, f.dst_pan);
        addr |= ulong(p.vlan & 0xFFF) << 48;
        addr |= ulong(PacketType.wpan) << 60;
        return addr;
    }

    static bool is_multicast(ulong address) pure nothrow @nogc
        => (address & 0xFFFF_FFFF_FFFF) == 0 || (address & 0xFFFF) == wpan_broadcast_short;

    // OW encapsulation wire codec: [fc:2 LE][rssi:1][lqi:1][dst_pan:2 LE][src_pan:2 LE][dst:8][src:8]
    enum ow_header_size = 24;

    static ptrdiff_t encode_ow_header(const(Packet)* p, ubyte[] buffer) nothrow @nogc
    {
        if (buffer.length < ow_header_size)
            return -1;
        ref const f = p.hdr!WpanFrame;
        buffer[0 .. 2] = f.frame_control.nativeToLittleEndian;
        buffer[2] = cast(ubyte)f.rssi;
        buffer[3] = f.lqi;
        buffer[4 .. 6] = f.dst_pan.nativeToLittleEndian;
        buffer[6 .. 8] = f.src_pan.nativeToLittleEndian;
        buffer[8 .. 16] = f.dst.b[];
        buffer[16 .. 24] = f.src.b[];
        return ow_header_size;
    }

    static ptrdiff_t decode_ow_header(Packet* p, const(ubyte)[] header) nothrow @nogc
    {
        if (header.length < ow_header_size)
            return -1;
        ushort frame_control = header[0 .. 2][0 .. 2].littleEndianToNative!ushort;
        if (!has_general_header(frame_control))
            return -1;
        p.type = PacketType.wpan;
        ref f = p.hdr!WpanFrame;
        f.frame_control = frame_control;
        f.rssi = cast(byte)header[2];
        f.lqi = header[3];
        f.dst_pan = header[4 .. 6][0 .. 2].littleEndianToNative!ushort;
        f.src_pan = header[6 .. 8][0 .. 2].littleEndianToNative!ushort;
        f.dst.b[] = header[8 .. 16];
        f.src.b[] = header[16 .. 24];
        return ow_header_size;
    }

private:
    static bool read_pan(const(ubyte)[] frame, ref size_t offset, ref ushort pan) pure
    {
        if (frame.length < offset + 2)
            return false;
        pan = frame[offset .. offset + 2][0 .. 2].littleEndianToNative!ushort;
        offset += 2;
        return true;
    }

    static bool read_address(const(ubyte)[] frame, ref size_t offset, WpanAddressMode mode, ref EUI64 addr) pure
    {
        if (mode == WpanAddressMode.short_)
        {
            if (frame.length < offset + 2)
                return false;
            addr.ul = frame[offset .. offset + 2][0 .. 2].littleEndianToNative!ushort;
            offset += 2;
            return true;
        }
        if (frame.length < offset + 8)
            return false;
        foreach (i; 0 .. 8)
            addr.b[i] = frame[offset + 7 - i];
        offset += 8;
        return true;
    }

    static ulong universal(ref const EUI64 addr, WpanAddressMode mode, ushort pan) pure
    {
        final switch (mode)
        {
            case WpanAddressMode.none:
                return 0;
            case WpanAddressMode.short_:
                return (ulong(pan) << 16) | (addr.ul & 0xFFFF);
            case WpanAddressMode.extended:
                return MACAddress(addr.b[2 .. 8]).ul;
        }
    }
}
static assert(WpanFrame.sizeof == 24);


abstract class WpanInterface : BaseInterface
{
    alias Properties = AliasSeq!(Prop!("channel",          channel,          "radio"),
                                 Prop!("tx-power",         tx_power,         "radio"),
                                 Prop!("pan-id",           pan_id,           "radio"),
                                 Prop!("short-address",    short_address,    "radio"),
                                 Prop!("extended-address", extended_address, "radio"),
                                 Prop!("promiscuous",      promiscuous,      "radio"));
nothrow @nogc:

    ~this() {}

    protected this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(type_info, id, flags);
        set_l2mtu(125); // aMaxPhyPacketSize less the FCS; the MHR is inside it
    }

    final ubyte channel() const pure
        => _channel;
    final void channel(ubyte value)
    {
        if (_channel == value)
            return;
        cancel_pings();
        _channel = value;
        mark_set!(typeof(this), "channel")();
        if (channel_valid)
            on_channel_changed(value);
        else
            restart();
    }

    final byte tx_power() const pure
        => _tx_power;
    final void tx_power(byte value)
    {
        if (_tx_power == value)
            return;
        _tx_power = value;
        mark_set!(typeof(this), "tx-power")();
        on_tx_power_changed(value);
    }

    final ushort pan_id() const pure
        => _pan_id;
    final void pan_id(ushort value)
    {
        if (_pan_id == value)
            return;
        cancel_pings();
        _pan_id = value;
        mark_set!(typeof(this), "pan-id")();
        on_pan_id_changed(value);
    }

    final ushort short_address() const pure
        => _short_address;
    final void short_address(ushort value)
    {
        if (_short_address == value)
            return;
        cancel_pings();
        _short_address = value;
        mark_set!(typeof(this), "short-address")();
        on_short_address_changed(value);
    }

    final EUI64 extended_address() const pure
        => _extended_address;
    final void extended_address(EUI64 value)
    {
        if (_extended_address == value)
            return;
        cancel_pings();
        _extended_address = value;
        mark_set!(typeof(this), "extended-address")();
        restart();
    }

    final bool promiscuous() const pure
        => _promiscuous;
    final void promiscuous(bool value)
    {
        if (_promiscuous == value)
            return;
        cancel_pings();
        _promiscuous = value;
        mark_set!(typeof(this), "promiscuous")();
        on_promiscuous_changed(value);
    }

    static if (has_ping)
    static CommandState ping(Session session, WpanAddress destination, uint count, BaseInterface selected)
    {
        if (!WpanInterfaceModule.listening())
        {
            session.write_line("WPAN echo handler unavailable");
            return null;
        }
        if (!destination.extended && destination.pan == wpan_broadcast_pan && !selected)
        {
            session.write_line("short WPAN address requires a PAN or interface");
            return null;
        }
        auto state = alloc!WpanPing(session, destination, count);
        foreach (iface; Collection!BaseInterface().values)
            if (!selected || selected is iface)
                if (auto radio = dyn_cast!WpanInterface(iface))
                    state.add(radio);
        if (state.targets.length)
            return state;
        free(state);
        session.write_line("no eligible WPAN radio for this unicast destination");
        return null;
    }

protected:

    override bool validate() const
        => channel_valid && super.validate();

    override const(char)[] status_message() const
    {
        if (_channel == 0)
            return "channel is not set";
        if (!channel_valid)
            return "channel must be 11 to 26";
        return super.status_message();
    }

    // the driver reports the address it actually runs, which is the factory EUI-64 unless one was assigned
    final void adopt_extended_address(EUI64 value)
    {
        if (_extended_address == value)
            return;
        _extended_address = value;
        mark_set!(typeof(this), "extended-address")();
    }

    void on_channel_changed(ubyte channel) {}

    void on_tx_power_changed(byte power) {}

    void on_pan_id_changed(ushort pan_id) {}

    void on_short_address_changed(ushort address) {}

    void on_promiscuous_changed(bool enabled) {}

    final override ushort pcap_type() const
        => 230; // LINKTYPE_IEEE802_15_4_NOFCS

    final override void pcap_write(const(Packet)* packet, PacketDirection dir, scope void delegate(scope const void[] packet_data) nothrow @nogc sink) const
    {
        if (packet.type == PacketType.wpan)
            sink(packet.data);
    }

private:
    EUI64 _extended_address;
    ushort _pan_id = wpan_broadcast_pan;
    ushort _short_address = wpan_no_short_address;
    ubyte _channel;
    byte _tx_power;
    bool _promiscuous;

    bool channel_valid() const pure
        => _channel >= 11 && _channel <= 26;

    // queued requests must not leave with the new settings
    void cancel_pings()
    {
        static if (has_ping)
            while (_pings.length)
                _pings[0].radio_changed();
    }

    static if (has_ping):

    enum ping_gap = 20.msecs;

    Array!WpanPing _pings;
    MonoTime _request_time;
    uint _request_token;
    int _request_tag;
    ubyte _sequence;

    bool can_ping() const
        => running && !promiscuous && !(flags & ObjectFlags.slave);

    EUI64 local(bool extended) const
    {
        if (extended)
            return extended_address;
        EUI64 address;
        address.ul = short_address;
        return address;
    }

    // Version 2006 data with PAN compression and no ACK request. The payload is
    // the signature, whose first byte selects non-LoWPAN dispatch, then 1 for a
    // request or 2 for a reply, then a little-endian token the reply returns.
    enum ushort short_echo = 0x9841;
    enum ushort extended_echo = 0xDC41;
    static immutable ubyte[4] signature = [0x3F, 'O', 'W', 'P'];

    int echo(bool extended, ushort pan, EUI64 peer, uint token, bool reply, MessageCallback callback = null)
    {
        const width = extended ? 8 : 2;
        const offset = 5 + width * 2;
        Packet* packet = alloc_packet!WpanFrame(offset + 9);
        if (!packet)
            return -1;
        ubyte[] data = cast(ubyte[])packet.payload;
        data[0 .. 2] = (extended ? extended_echo : short_echo).nativeToLittleEndian;
        data[2] = _sequence++;
        data[3 .. 5] = pan.nativeToLittleEndian;
        if (extended)
        {
            foreach (i; 0 .. 8)
            {
                data[5 + i] = peer.b[7 - i];
                data[13 + i] = _extended_address.b[7 - i];
            }
        }
        else
        {
            data[5 .. 7] = (cast(ushort)peer.ul).nativeToLittleEndian;
            data[7 .. 9] = short_address.nativeToLittleEndian;
        }
        data[offset .. offset + 4] = signature[];
        data[offset + 4] = reply ? 2 : 1;
        data[offset + 5 .. $] = token.nativeToLittleEndian;
        packet.hdr!WpanFrame.parse(data);
        QueuePolicy policy;
        policy.set_deadline(1.seconds, PCP.be);
        return forward(packet, callback, &policy);
    }

    // The radio cannot receive a reply while it sends the next request.
    bool can_request() const
        => !_request_tag && getTime() - _request_time >= ping_gap;

    // A queued request expires after a second, so the driver has lost this one.
    bool request_stuck() const
        => _request_tag && getTime() - _request_time >= 2.seconds;

    int request(bool extended, ushort pan, EUI64 peer, uint token)
    {
        _request_token = token;
        _request_time = getTime();
        // forward can retire a tag synchronously, before returning it.
        _request_tag = -1;
        int tag = echo(extended, pan, peer, token, false, &request_retired);
        if (tag <= 0)
            request_retired(tag, MessageState.complete);
        else if (_request_tag < 0)
            _request_tag = tag;
        return tag;
    }

    void request_retired(int, MessageState state)
    {
        if (state < MessageState.complete)
            return;
        _request_tag = 0;
        _request_time = getTime();
    }

    // A request on the air still holds the radio, so it is left to finish.
    void abort_request(uint token)
    {
        if (token == _request_token && _request_tag > 0 && msg_state(_request_tag) == MessageState.queued)
            abort(_request_tag);
    }

    void receive_echo(const(ubyte)[] data)
    {
        if (!can_ping || (data.length != 18 && data.length != 30))
            return;
        WpanFrame frame;
        immutable offset = frame.parse(data);
        bool extended = frame.frame_control == extended_echo;
        if ((!extended && frame.frame_control != short_echo) ||
            (frame.dst_pan == wpan_broadcast_pan ? !extended : frame.dst_pan != pan_id) ||
            offset + 9 != data.length || data[offset .. offset + 4] != signature[])
            return;
        if (frame.dst != local(extended) || !valid_pair(extended, frame.src, frame.dst))
            return;
        uint token = data[offset + 5 .. $][0 .. 4].littleEndianToNative!uint;
        if (data[offset + 4] == 1)
            echo(extended, frame.dst_pan, frame.src, token, true);
        else if (data[offset + 4] == 2)
            foreach (ping; _pings[])
                if (ping.receive(this, extended, frame.dst_pan, frame.src, token))
                    return;
    }

    static final class WpanPing : CommandState
    {
    nothrow @nogc:

        this(Session session, WpanAddress destination, uint count)
        {
            super(session);
            this.count = count;
            peer = destination;
        }

        ~this() { request_cancel(); }

        void add(WpanInterface radio)
        {
            ushort wire_pan = !peer.extended && peer.pan == wpan_broadcast_pan ? radio.pan_id : peer.pan;
            if (!radio.can_ping || (wire_pan == wpan_broadcast_pan ? !peer.extended : radio.pan_id != wire_pan))
                return;
            if (valid_pair(peer.extended, peer.addr, radio.local(peer.extended)))
            {
                targets ~= Target(radio, wire_pan);
                radio._pings ~= this;
                radio.subscribe(&changed);
            }
        }

        override void request_cancel()
        {
            if (cancelled)
                return;
            cancelled = true;
            foreach (ref target; targets[])
            {
                auto radio = target.radio;
                radio.abort_request(target.token);
                radio.unsubscribe(&changed);
                foreach (i, ping; radio._pings[])
                    if (ping is this)
                    {
                        radio._pings.removeSwapLast(i);
                        break;
                    }
            }
        }

        override CommandCompletionState update()
        {
            if (cancelled)
                return CommandCompletionState.cancelled;
            if (started)
            {
                if (getTime() - sent < 1.seconds)
                    return CommandCompletionState.in_progress;
                foreach (ref target; targets[])
                    if (target.pending)
                    {
                        target.pending = false;
                        label(target);
                        session.write_line(": timeout");
                    }
                foreach (ref target; targets[])
                    target.radio.abort_request(target.token);
                if (rounds == count && count)
                {
                    request_cancel();
                    foreach (ref target; targets[])
                    {
                        label(target);
                        session.write_line(": ", target.replies, " replies for ", rounds, " requests");
                    }
                    return CommandCompletionState.finished;
                }
            }
            foreach (ref target; targets[])
                if (!target.radio.can_request && !target.radio.request_stuck)
                    return CommandCompletionState.in_progress;
            started = true;
            ++rounds;
            sent = getTime();
            foreach (ref target; targets[])
            {
                if (!target.radio.can_ping)
                    radio_changed();
                if (cancelled)
                    return CommandCompletionState.cancelled;
                if (!target.radio.can_request)
                {
                    label(target);
                    session.write_line(": radio has not finished an earlier request");
                    continue;
                }
                target.token = ++next_token;
                target.pending = true;
                int tag = target.radio.request(peer.extended, target.wire_pan, peer.addr, target.token);
                if (cancelled)
                {
                    target.radio.abort_request(target.token);
                    return CommandCompletionState.cancelled;
                }
                if (tag < 0)
                {
                    target.pending = false;
                    label(target);
                    session.write_line(": send failed");
                }
            }
            return CommandCompletionState.in_progress;
        }

    private:
        struct Target
        {
            WpanInterface radio;
            ushort wire_pan;
            uint token, replies;
            bool pending;
        }

        static __gshared uint next_token;
        Array!Target targets;
        WpanAddress peer;
        uint count, rounds;
        MonoTime sent;
        bool started, cancelled;

        void label(ref Target target)
        {
            session.write(target.radio.name[], " ", peer);
        }

        void changed(ActiveObject, StateSignal signal)
        {
            if (signal == StateSignal.offline || signal == StateSignal.destroyed)
                radio_changed();
        }

        void radio_changed()
        {
            if (cancelled)
                return;
            request_cancel();
            foreach (ref target; targets[])
            {
                label(target);
                session.write_line(": cancelled after radio change, replies=", target.replies);
            }
        }

        bool receive(WpanInterface radio, bool mode, ushort received_pan, EUI64 source, uint token)
        {
            if (mode != peer.extended || source != peer.addr)
                return false;
            foreach (ref target; targets[])
            {
                if (radio !is target.radio || target.wire_pan != received_pan || !target.pending || target.token != token)
                    continue;
                Duration elapsed = getTime() - sent;
                if (elapsed >= 1.seconds)
                    return false;
                target.pending = false;
                ++target.replies;
                label(target);
                session.write_line(": reply time=", elapsed);
                return true;
            }
            return false;
        }
    }
}


static if (has_ping)
private bool valid_pair(bool extended, EUI64 peer, EUI64 local) pure
{
    if (peer == local)
        return false;
    if (extended)
        return peer.ul && local.ul && !peer.is_multicast && !local.is_multicast;
    return peer.ul < wpan_no_short_address && local.ul < wpan_no_short_address;
}


version (wpan)
struct WpanInterfaceModule
{
    mixin DeclareStaticModule!"interface.wpan";
nothrow @nogc:

    static if (has_ping)
    {
        static __gshared WpanInterfaceModule module_state;

        void init()
        {
            register_packet_codec!WpanFrame();
            if (!register_frame_handler(PacketType.wpan, &input))
                return;
        }

        void deinit()
        {
            if (_frame_handlers[PacketType.wpan] == &input)
                unregister_frame_handler(PacketType.wpan);
        }

        static bool listening()
            => _frame_handlers[PacketType.wpan] == &module_state.input;

    private:
        void input(Packet* packet, BaseInterface iface)
        {
            scope(exit) packet_free(packet);
            if (auto radio = dyn_cast!WpanInterface(iface))
                radio.receive_echo(cast(const(ubyte)[])packet.data);
        }
    }
    else
    {
        static void init() { register_packet_codec!WpanFrame(); }
    }
}


unittest
{
    // data frame, v2006, pan compression, short dst + short src
    static immutable ubyte[9] short_frame = [0x41, 0x88, 0x2A, 0x34, 0x12, 0xFF, 0xFF, 0x01, 0x00];
    WpanFrame h;
    assert(h.parse(short_frame[]) == 9);
    assert(h.frame_type == WpanFrameType.data);
    assert(h.dst_pan == 0x1234 && h.src_pan == 0x1234);
    assert(h.dst_mode == WpanAddressMode.short_ && h.dst.ul == 0xFFFF);
    assert(h.src_mode == WpanAddressMode.short_ && h.src.ul == 0x0001);
    assert(h.parse(short_frame[0 .. 8]) == 0);

    // beacon request: command frame, short dst, no src
    static immutable ubyte[8] beacon_req = [0x03, 0x08, 0x05, 0xFF, 0xFF, 0xFF, 0xFF, 0x07];
    assert(h.parse(beacon_req[]) == 7);
    assert(h.frame_type == WpanFrameType.command);
    assert(h.src_mode == WpanAddressMode.none && h.src_pan == wpan_broadcast_pan);

    // inter-PAN: the source is learned in its own PAN, not the destination's
    static immutable ubyte[11] inter_pan = [0x01, 0x98, 0x07, 0x34, 0x12, 0x02, 0x00, 0x78, 0x56, 0x01, 0x00];
    assert(h.parse(inter_pan[]) == 11);
    assert(h.dst_pan == 0x1234 && h.src_pan == 0x5678);
    StackPacket ip;
    ip.init!WpanFrame(inter_pan[]) = h;
    assert((WpanFrame.extract_src(&ip.packet) & 0xFFFF_FFFF_FFFF) == 0x5678_0001);
    assert((WpanFrame.extract_dst(&ip.packet) & 0xFFFF_FFFF_FFFF) == 0x1234_0002);

    // source only
    static immutable ubyte[7] src_only = [0x01, 0x90, 0x07, 0x78, 0x56, 0x01, 0x00];
    assert(h.parse(src_only[]) == 7);
    assert(h.dst_mode == WpanAddressMode.none && h.src_pan == 0x5678 && h.src.ul == 0x0001);

    // extended dst and src without compression: 2 + 1 + 2 + 8 + 2 + 8
    static immutable ubyte[23] ext_frame = [0x01, 0xCC, 0x07,
                                            0x34, 0x12, 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
                                            0x78, 0x56, 0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11];
    assert(h.parse(ext_frame[]) == 23);
    assert(h.dst_pan == 0x1234 && h.src_pan == 0x5678);
    assert(h.dst == EUI64(0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08));
    assert(h.src == EUI64(0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18));

    StackPacket p;
    p.init!WpanFrame(ext_frame[]) = h;
    ubyte[32] wire = void;
    assert(WpanFrame.encode_ow_header(&p.packet, wire[]) == WpanFrame.ow_header_size);
    StackPacket q;
    assert(WpanFrame.decode_ow_header(&q.packet, wire[0 .. WpanFrame.ow_header_size]) == WpanFrame.ow_header_size);
    assert(q.hdr!WpanFrame.dst == h.dst && q.hdr!WpanFrame.frame_control == h.frame_control);
    assert(q.hdr!WpanFrame.src_pan == 0x5678);
    assert(WpanFrame.extract_dst(&q.packet) == WpanFrame.extract_dst(&p.packet));
    assert(WpanFrame.extract_src(&q.packet) == WpanFrame.extract_src(&p.packet));

    // 802.15.4-2015, table 7-2
    static immutable ubyte[5] v2_dst_compressed = [0x41, 0x28, 0x01, 0x34, 0x12];
    assert(h.parse(v2_dst_compressed[]) == 5);
    assert(h.dst.ul == 0x1234 && h.dst_pan == wpan_broadcast_pan);

    static immutable ubyte[2] v2_bare = [0x01, 0x21];
    assert(h.parse(v2_bare[]) == 2 && h.seq_suppressed);
    assert(h.parse(v2_bare[0 .. 1]) == 0);

    static immutable ubyte[5] v2_pan_only = [0x41, 0x20, 0x01, 0x34, 0x12];
    assert(h.parse(v2_pan_only[]) == 5);
    assert(h.dst_mode == WpanAddressMode.none && h.dst_pan == 0x1234);

    static immutable ubyte[21] v2_ext_ext = [0x01, 0xEC, 0x07, 0x34, 0x12,
                                             0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
                                             0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11];
    assert(h.parse(v2_ext_ext[]) == 21);
    assert(h.dst_pan == 0x1234 && h.src_pan == 0x1234);
    assert(h.src == EUI64(0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18));

    static immutable ubyte[19] v2_ext_ext_compressed = [0x41, 0xEC, 0x07,
                                                        0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
                                                        0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11];
    assert(h.parse(v2_ext_ext_compressed[]) == 19);
    assert(h.dst_pan == wpan_broadcast_pan);

    // the legacy seq-suppression bit is reserved: a v2006 frame still carries its sequence number
    static immutable ubyte[9] legacy_bit8 = [0x41, 0x89, 0x2A, 0x34, 0x12, 0xFF, 0xFF, 0x01, 0x00];
    assert(h.parse(legacy_bit8[]) == 9 && !h.seq_suppressed);

    // reserved address mode, reserved version and non-general frame types are refused at both ingress formats
    static immutable ubyte[13] reserved_mode = [0x01, 0x14, 0x07, 0x34, 0x12, 1, 2, 3, 4, 5, 6, 7, 8];
    assert(h.parse(reserved_mode[]) == 0);
    static immutable ubyte[13] reserved_version = [0x01, 0x38, 0x07, 0x34, 0x12, 1, 2, 3, 4, 5, 6, 7, 8];
    assert(h.parse(reserved_version[]) == 0);
    static immutable ubyte[13] multipurpose = [0x05, 0x08, 0x07, 0x34, 0x12, 1, 2, 3, 4, 5, 6, 7, 8];
    assert(h.parse(multipurpose[]) == 0);
    wire[0] = 0x01;
    wire[1] = 0x14;
    assert(WpanFrame.decode_ow_header(&q.packet, wire[0 .. WpanFrame.ow_header_size]) == -1);
}

version (Tiny) {} else
version (wpan)
unittest
{
    import urt.string;
    import urt.mem.temp : tconcat;
    import urt.variant : Variant;
    static final class Radio : WpanInterface
    {
        enum type_name = "test-wpan-ping";
    nothrow @nogc:
        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Radio, id, flags);
            _state = State.running;
            channel = 25;
            pan_id = 0x1234;
        }
        ubyte[30][8] frames;
        size_t sent;
        Packet* queued;
        MessageCallback done;
        bool defer_send, on_air;
        override void on_channel_changed(ubyte) { assert(!queued); }
        override void on_pan_id_changed(ushort) { assert(!queued); }
        override void on_short_address_changed(ushort) { assert(!queued); }
        override void on_promiscuous_changed(bool) { assert(!queued); }
        override void abort(int handle, MessageState reason)
        {
            assert(handle == 11 && queued);
            packet_free(queued);
            queued = null;
            auto notify = done;
            done = null;
            notify(handle, reason);
        }
        override MessageState msg_state(int handle) const
            => handle != 11 || !queued ? MessageState.complete : on_air ? MessageState.in_flight : MessageState.queued;
        void rest() { _request_time = getTime() - ping_gap; }
        override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)*)
        {
            if (defer_send)
            {
                assert(!queued && callback);
                queued = packet;
                done = callback;
                return 11;
            }
            frames[sent++][0 .. packet.length] = cast(const(ubyte)[])packet.data;
            packet_free(packet);
            return 0;
        }
        void inject(Packet* packet) { incoming_packet(packet); }
        void stop() { _state = State.disabled; set_offline(); }
    }
    auto a = Collection!Radio().create("test-wpan-a");
    auto b = Collection!Radio().create("test-wpan-b");
    scope(exit)
    {
        a.destroy();
        b.destroy();
        Collection!BaseInterface().update_all();
    }
    Console* console = alloc!Console(null, StringLit!"test.wpan-ping");
    scope(exit) free(console);
    StringSession session = console.createSession!StringSession();
    scope(exit)
    {
        console.destroy_session(session);
        Collection!Session().update_all();
    }

    auto single = WpanAddress(wpan_broadcast_pan, 2);
    assert(!WpanInterface.ping(session, single, 1, a));
    a.short_address = 1;
    WpanInterfaceModule listener;
    assert(register_frame_handler(PacketType.wpan, &listener.input));
    auto owner = &WpanInterfaceModule.module_state;
    (*owner).init();
    assert(!WpanInterface.ping(session, single, 1, a));
    owner.deinit();
    assert(_frame_handlers[PacketType.wpan] == &listener.input);
    listener.deinit();
    (*owner).init();
    scope(exit) owner.deinit();
    b.short_address = 2;
    EUI64 addr;
    addr.fromString("02:11:22:33:44:55:66:77");
    a.adopt_extended_address(addr);
    addr.fromString("02:11:22:33:44:55:66:88");
    b.adopt_extended_address(addr);
    enum peers = "wpan:0002,02:11:22:33:44:55:66:88";
    InterfaceModule router;
    console.register_command!(InterfaceModule.ping, "ping")("/", &router);
    Variant result;
    foreach (invalid; ["wpan:0001", "wpan:0002,wpan:0002", "wpan:0002,wpan:1234:0002", "wpan:ffff", "wpan:fffe",
                       "wpan:012g", "wpan:123", "wpan:ffffffffffffffff", "wpan:0211223344556677"])
        assert(!console.execute(session, tconcat("/ping iface=test-wpan-a address=", invalid), result));
    assert(!console.execute(session, "/ping address=wpan:0002", result));
    assert(!console.execute(session, "/ping iface=test-wpan-a address=wpan:0002 count=0", result));
    assert(session.getOutput().contains("interactive") && a.sent == 0);
    auto context = console.execute(session, "/ping iface=test-wpan-a address=" ~ peers ~ " count=1", result);
    scope(exit) free(context);
    WpanInterface radio = a;
    assert(context && a.sent == 1 && radio._pings.length == 2);
    auto cmd = radio._pings[0];
    auto ext = radio._pings[1];
    assert(context.update() == CommandCompletionState.in_progress && a.sent == 1);
    a.rest();
    assert(context.update() == CommandCompletionState.in_progress && a.sent == 2);
    assert(a.frames[1][3] == 0xff && a.frames[1][4] == 0xff);
    static immutable ubyte[14] prefix = [0x41, 0x98, 0, 0x34, 0x12, 2, 0, 1, 0, 0x3f, 0x4f, 0x57, 0x50, 1];
    assert(a.frames[0][0 .. 14] == prefix[]);
    assert(a.frames[1][1] == 0xdc && a.frames[1][5] == 0x88 && a.frames[1][13] == 0x77);
    // Wrong frame type, security, PAN, destination, dispatch, operation or length.
    foreach (i; [0, 1, 3, 5, 9, 13])
    {
        auto bad = a.frames[0];
        bad[i] ^= i == 0 ? 8 : 1;
        b.receive_echo(bad[0 .. 18]);
    }
    b.receive_echo(a.frames[0][0 .. 17]);
    b.promiscuous = true;
    b.receive_echo(a.frames[0][0 .. 18]);
    b.promiscuous = false;
    assert(!b.sent);
    b.inject(alloc_packet!WpanFrame(a.frames[1][]));
    b.receive_echo(a.frames[0][0 .. 18]);
    assert(b.sent == 2 && b.frames[0][25] == 2 && b.frames[1][13] == 2);
    foreach (i; [7, 14])
    {
        auto bad = b.frames[1];
        bad[i] ^= 1;
        a.receive_echo(bad[0 .. 18]);
    }
    a.receive_echo(b.frames[0][]);
    a.receive_echo(b.frames[0][]);
    assert(ext.targets[0].replies == 1 && !cmd.targets[0].replies);
    cmd.sent = ext.sent = getTime() - 1.seconds;
    a.receive_echo(b.frames[1][0 .. 18]);
    assert(!cmd.targets[0].replies);
    assert(context.update() == CommandCompletionState.finished);
    assert(session.getOutput().contains("wpan:0002: timeout"));
    assert(session.getOutput().contains(": 1 replies for 1 requests"));
    a.defer_send = true;
    foreach (i; 0 .. 4)
    {
        session.clearOutput();
        a.rest();
        auto pending = console.execute(session, "/ping iface=test-wpan-a address=wpan:0002 count=1", result);
        scope(exit) free(pending);
        assert(pending && a.queued);
        if (i == 0)
            a.channel = 26;
        else if (i == 1)
            a.pan_id = 0x1235;
        else if (i == 2)
            a.short_address = 3;
        else
            a.promiscuous = true;
        assert(a.running && !a.queued && !radio._pings.length);
        assert(pending.update() == CommandCompletionState.cancelled);
        assert(session.getOutput().contains("wpan:0002: cancelled after radio change, replies=0"));
        a.channel = 25;
        a.pan_id = 0x1234;
        a.short_address = 1;
        a.promiscuous = false;
    }
    a.defer_send = false;
    a.rest();
    auto loop = cast(WpanInterface.WpanPing)WpanInterface.ping(session, single, 0, a);
    scope(exit) free(loop);
    assert(loop.update() == CommandCompletionState.in_progress);
    loop.sent = getTime() - 1.seconds;
    a.rest();
    assert(loop.update() == CommandCompletionState.in_progress && a.sent == 4);
    a.receive_echo(b.frames[1][0 .. 18]);
    assert(!loop.targets[0].replies);
    auto other = cast(WpanInterface.WpanPing)WpanInterface.ping(session, single, 1, a);
    scope(exit) free(other);
    a.rest();
    assert(other.update() == CommandCompletionState.in_progress);
    b.receive_echo(a.frames[4][0 .. 18]);
    a.receive_echo(b.frames[2][0 .. 18]);
    assert(other.targets[0].replies == 1 && !loop.targets[0].replies);
    other.request_cancel();
    assert(other.update() == CommandCompletionState.cancelled);
    a.rest();
    auto flood = cast(WpanInterface.WpanPing)WpanInterface.ping(session, WpanAddress(wpan_broadcast_pan, EUI64(2,1,2,3,4,5,6,7)), 1, null);
    scope(exit) free(flood);
    assert(flood && flood.targets.length == 2);
    assert(flood.update() == CommandCompletionState.in_progress && a.sent == 6 && b.sent == 4);
    a.rest();
    a.defer_send = true;
    // The next request waits for the one on the air to finish, even when that one is cancelled.
    auto held = cast(WpanInterface.WpanPing)WpanInterface.ping(session, single, 1, a);
    scope(exit) free(held);
    assert(held.update() == CommandCompletionState.in_progress && a.queued);
    a.on_air = true;
    a.rest();
    auto next = cast(WpanInterface.WpanPing)WpanInterface.ping(session, single, 1, a);
    scope(exit) free(next);
    assert(next.update() == CommandCompletionState.in_progress && !next.started);
    held.request_cancel();
    assert(a.queued && next.update() == CommandCompletionState.in_progress && !next.started);
    a.on_air = false;
    a.abort(11, MessageState.complete);
    assert(next.update() == CommandCompletionState.in_progress && !next.started);
    a.rest();
    assert(next.update() == CommandCompletionState.in_progress && next.started && a.queued);
    next.request_cancel();
    assert(!a.queued);
    a.rest();
    // A radio that never finishes a request fails later pings without holding up other radios.
    auto lost = cast(WpanInterface.WpanPing)WpanInterface.ping(session, single, 1, a);
    assert(lost.update() == CommandCompletionState.in_progress && a.queued);
    a.on_air = true;
    lost.sent = getTime() - 1.seconds;
    assert(lost.update() == CommandCompletionState.finished && a.queued);
    free(lost);
    auto wide = cast(WpanInterface.WpanPing)WpanInterface.ping(session, WpanAddress(wpan_broadcast_pan, EUI64(2,1,2,3,4,5,6,7)), 1, null);
    scope(exit) free(wide);
    assert(wide.update() == CommandCompletionState.in_progress && !wide.started);
    radio._request_time = getTime() - 2.seconds;
    b.rest();
    session.clearOutput();
    assert(wide.update() == CommandCompletionState.in_progress && wide.started && b.sent == 5);
    assert(session.getOutput().contains("test-wpan-a wpan:02:01:02:03:04:05:06:07: radio has not finished"));
    wide.sent = getTime() - 1.seconds;
    assert(wide.update() == CommandCompletionState.finished && a.queued && !radio.can_request);
    a.on_air = false;
    a.abort(11, MessageState.complete);
    a.rest();
    assert(radio.can_request && !a.queued);
    auto queued = console.execute(session, "/ping iface=test-wpan-a address=wpan:0002", result);
    scope(exit) free(queued);
    assert(queued && a.queued && a.done);
    queued.request_cancel();
    assert(queued.update() == CommandCompletionState.cancelled);
    assert(!a.queued && !a.done && a.sent == 6);
    a.stop();
    assert(loop.update() == CommandCompletionState.cancelled);
    assert(flood.update() == CommandCompletionState.cancelled);
    assert(session.getOutput().contains("cancelled after radio change"));
    assert(!radio._pings.length && !(cast(WpanInterface)b)._pings.length);
}
