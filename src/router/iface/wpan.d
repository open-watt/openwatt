module router.iface.wpan;

import urt.array;
import urt.crypto.aes_ccm;
import urt.endian;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.plugin;

import router.iface;
import router.iface.checksum;
import router.iface.lowpan;
import router.iface.mac;
import router.iface.packet;

nothrow @nogc:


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

enum ushort wpan_broadcast_pan = 0xFFFF;
enum ushort wpan_broadcast_short = 0xFFFF;
enum ushort wpan_no_short_address = 0xFFFE;
enum ushort wpan_max_payload = 125;     // aMaxPhyPacketSize less the FCS; the MHR is inside it
enum ushort lowpan_mtu = 1280;

// the one security suite Thread runs: ENC-MIC-32 under a key named by its index
enum ubyte wpan_security_control = 0x0D;
enum size_t wpan_aux_length = 6;
enum size_t wpan_mic_length = 4;

// frame is the MHR, the auxiliary header and the payload; source is the sender's extended address in display order
bool wpan_seal(ref const ubyte[16] key, ref const ubyte[8] source, ubyte[] frame, size_t payload_offset,
               ref ubyte[wpan_mic_length] mic)
{
    ubyte[13] nonce = security_nonce(source, frame[payload_offset - 5 .. payload_offset - 1]);
    ubyte[] payload = frame[payload_offset .. $];
    return aes_ccm_encrypt(key[], nonce[], frame[0 .. payload_offset], payload, payload, mic[]).succeeded;
}

// frame ends in its MIC; clear takes the payload
bool wpan_unseal(ref const ubyte[16] key, ref const ubyte[8] source, const(ubyte)[] frame, size_t payload_offset,
                 ubyte[] clear)
{
    ubyte[13] nonce = security_nonce(source, frame[payload_offset - 5 .. payload_offset - 1]);
    size_t end = frame.length - wpan_mic_length;
    return aes_ccm_decrypt(key[], nonce[], frame[0 .. payload_offset], frame[payload_offset .. end], frame[end .. $], clear).succeeded;
}

private ubyte[13] security_nonce(ref const ubyte[8] source, const(ubyte)[] counter) pure
{
    ubyte[13] nonce = void;
    nonce[0 .. 8] = source[];
    foreach (i; 0 .. 4)
        nonce[8 + i] = counter[3 - i];
    nonce[12] = wpan_security_control & 7;
    return nonce;
}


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

    enum max_header = 23;

    size_t write(ubyte[] buffer, ubyte sequence) const pure
    {
        buffer[0 .. 2] = frame_control.nativeToLittleEndian;
        size_t offset = 2;
        if (!seq_suppressed)
            buffer[offset++] = sequence;
        if (dst_pan_present)
            write_pan(buffer, offset, dst_pan);
        write_address(buffer, offset, dst_mode, dst);
        if (src_pan_present)
            write_pan(buffer, offset, src_pan);
        write_address(buffer, offset, src_mode, src);
        return offset;
    }

    // a link address in display order, as the 6LoWPAN codec takes it
    const(ubyte)[] link_address(bool source, return ref ubyte[2] short_) const pure return
    {
        WpanAddressMode mode = source ? src_mode : dst_mode;
        if (mode == WpanAddressMode.none)
            return null;
        if (mode == WpanAddressMode.extended)
            return source ? src.b[] : dst.b[];
        short_ = (cast(ushort)(source ? src.ul : dst.ul)).nativeToBigEndian;
        return short_[];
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

    static void write_pan(ubyte[] buffer, ref size_t offset, ushort pan) pure
    {
        buffer[offset .. offset + 2][0 .. 2] = pan.nativeToLittleEndian;
        offset += 2;
    }

    static void write_address(ubyte[] buffer, ref size_t offset, WpanAddressMode mode, ref const EUI64 addr) pure
    {
        if (mode == WpanAddressMode.short_)
        {
            buffer[offset .. offset + 2][0 .. 2] = (cast(ushort)addr.ul).nativeToLittleEndian;
            offset += 2;
        }
        else if (mode == WpanAddressMode.extended)
        {
            foreach (i; 0 .. 8)
                buffer[offset + 7 - i] = addr.b[i];
            offset += 8;
        }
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
                                 Prop!("promiscuous",      promiscuous,      "radio"),
                                 Prop!("lowpan",           lowpan,           "radio"));
nothrow @nogc:

    ~this() {}

    protected this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(type_info, id, flags);
        set_l2mtu(wpan_max_payload);
    }

    final ubyte channel() const pure
        => _channel;
    final void channel(ubyte value)
    {
        if (_channel == value)
            return;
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
        _promiscuous = value;
        mark_set!(typeof(this), "promiscuous")();
        on_promiscuous_changed(value);
    }

    // 6LoWPAN is not self-describing: the frames of a PAN are read as it only where this says they are
    final bool lowpan() const pure
        => _lowpan;
    final void lowpan(bool value)
    {
        if (_lowpan == value)
            return;
        _lowpan = value;
        mark_set!(typeof(this), "lowpan")();
        lowpan_changed();
    }

    // the first key is the one frames are sent under; index 0 empties a slot
    final void set_security_key(size_t slot, ubyte index, ref const ubyte[16] key)
    {
        _keys[slot].key = key;
        _keys[slot].index = index;
    }

    // TODO: the counter must outlive a restart, or the frames after it are replays to every neighbour
    final uint frame_counter() const pure
        => _frame_counter;
    final void frame_counter(uint value)
    {
        _frame_counter = value;
    }

    // a neighbour's frames are opened under its extended address and refused when their counter runs back
    final void set_security_neighbour(EUI64 extended, ushort short_)
    {
        foreach (ref n; _neighbours[])
        {
            if (n.extended != extended)
                continue;
            n.short_ = short_;
            n.heard = false;
            return;
        }
        _neighbours ~= SecurityNeighbour(extended, 0, short_);
    }

    final void remove_security_neighbour(EUI64 extended)
    {
        foreach (i, ref n; _neighbours[])
        {
            if (n.extended != extended)
                continue;
            _neighbours.remove(i);
            return;
        }
    }

    // a layer above that takes the PAN's datagrams as LowpanFrame packets, whatever the lowpan property says
    final void lowpan_listen(bool on)
    {
        _lowpan_listeners += on ? 1 : -1;
        lowpan_changed();
    }

    final void set_lowpan_context(ubyte id, const(ubyte)[] prefix, ubyte bits)
    {
        assert(id < _contexts.length && bits <= 128 && prefix.length * 8 >= bits, "invalid 6LoWPAN context");
        _contexts[id] = LowpanContext.init;
        _contexts[id].prefix[0 .. prefix.length] = prefix[];
        _contexts[id].bits = bits;
    }

protected:

    override bool validate() const
        => channel_valid && super.validate();

    override void ingress(Packet* packet)
    {
        if ((_lowpan || _lowpan_listeners) && packet.type == PacketType.wpan)
            lowpan_input(packet);
        dispatch(packet);
    }

    final int transmit_lowpan(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
    {
        scope (exit) packet_free(packet);

        const LowpanFrame hint = packet.hdr!LowpanFrame;
        bool secure = (hint.flags & LowpanFrame.secured) != 0;
        if (secure && _keys[0].index == 0)
            return fail_tx();

        if (packet.length < lowpan_ipv6_header || packet.length > lowpan_max_datagram)
            return fail_tx();
        if (packet.checksum_pending)
        {
            void[] bytes = packet.payload;
            if (!bytes)
                return fail_tx();
            complete_checksum(cast(ubyte[])bytes, EtherType.ip6);
            packet.checksum_pending = false;
        }
        const(ubyte)[] datagram = cast(const(ubyte)[])packet.data;

        WpanFrame mac;
        ubyte[8] dst_link = void;
        size_t dst_length = 2;
        ushort frame_control = WpanFrameType.data | 0x0040 | (1 << 12) | (secure ? 0x0008 : 0);
        if (hint.dst_length != 0)
        {
            dst_length = hint.dst_length;
            dst_link[0 .. dst_length] = hint.dst[0 .. dst_length];
            if (dst_length == 2)
                mac.dst.ul = (dst_link[0] << 8) | dst_link[1];
            else
                mac.dst.b[] = dst_link[];
            if (dst_length != 2 || mac.dst.ul != wpan_broadcast_short)
                frame_control |= 0x0020;
        }
        else if (datagram[24] == 0xFF)
        {
            mac.dst.ul = wpan_broadcast_short;
            dst_link[0 .. 2] = 0xFF;
        }
        else
        {
            dst_length = lowpan_iid_link(datagram[32 .. 40], dst_link[]);
            frame_control |= 0x0020;
            if (dst_length == 2)
                mac.dst.ul = (dst_link[0] << 8) | dst_link[1];
            else
                mac.dst.b[] = dst_link[];
        }

        ubyte[8] iid = void;
        lowpan_link_iid(_extended_address.b[], iid[]);
        bool src_short = hint.src_length ? hint.src_length == 2
                                         : _short_address < wpan_no_short_address && iid[] != datagram[16 .. 24];
        if (src_short)
            mac.src.ul = _short_address;
        else
            mac.src = _extended_address;
        frame_control |= (dst_length == 2 ? WpanAddressMode.short_ : WpanAddressMode.extended) << 10;
        frame_control |= (src_short ? WpanAddressMode.short_ : WpanAddressMode.extended) << 14;
        mac.frame_control = frame_control;
        mac.dst_pan = mac.src_pan = _pan_id;

        ubyte[2] short_ = void;
        LowpanLink link = LowpanLink(mac.link_address(true, short_), dst_link[0 .. dst_length]);
        ubyte[5] mesh_header = void;
        const(ubyte)[] mesh;
        if (hint.flags & LowpanFrame.meshed)
        {
            LowpanMesh m;
            m.origin[0 .. 2] = hint.mesh_origin[];
            m.final_[0 .. 2] = hint.mesh_final[];
            m.origin_length = m.final_length = 2;
            m.hops = hint.hops < 0x0F ? hint.hops : 0x0E;
            mesh = mesh_header[0 .. lowpan_write_mesh(mesh_header[], m)];
            link = LowpanLink(hint.mesh_origin[], hint.mesh_final[]);
        }
        ubyte[lowpan_max_compressed] header = void;
        size_t consumed;
        size_t n = lowpan_compress(datagram, link, _contexts[], header, consumed);
        if (n == 0)
            return fail_tx();

        ubyte[WpanFrame.max_header] mhr = void;
        size_t room = wpan_max_payload - mac.write(mhr[], 0) - mesh.length - (secure ? wpan_aux_length + wpan_mic_length : 0);
        if (n + datagram.length - consumed <= room)
            return emit(mac, mesh, null, header[0 .. n], datagram[consumed .. $], packet.pcp, callback, policy);

        LowpanFragment fragment = LowpanFragment(cast(ushort)datagram.length, _datagram_tag++, 0, true);
        ubyte[lowpan_fragn_size] fragment_header = void;
        size_t covered = (room - lowpan_frag1_size - n + consumed) & ~size_t(7);
        lowpan_write_fragment(fragment_header[], fragment);
        if (emit(mac, mesh, fragment_header[0 .. lowpan_frag1_size], header[0 .. n], datagram[consumed .. covered], packet.pcp, null, policy) < 0)
            return -1;

        fragment.first = false;
        size_t step = (room - lowpan_fragn_size) & ~size_t(7);
        int tag = -1;
        while (covered < datagram.length)
        {
            size_t length = datagram.length - covered < step ? datagram.length - covered : step;
            fragment.offset = cast(ushort)covered;
            lowpan_write_fragment(fragment_header[], fragment);
            covered += length;
            tag = emit(mac, mesh, fragment_header[], null, datagram[covered - length .. covered], packet.pcp,
                       covered == datagram.length ? callback : null, policy);
            if (tag < 0)
                return -1;
        }
        return tag;
    }

    final void lowpan_reset()
    {
        foreach (ref slot; _reassembly)
        {
            packet_free(slot.packet);
            slot.packet = null;
        }
    }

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
    struct Reassembly
    {
        Packet* packet;
        MonoTime started;
        ubyte[8] source;
        ubyte source_length;
        ushort tag;
        ushort received;
    }

    struct SecurityKey
    {
        ubyte[16] key;
        ubyte index;
    }

    struct SecurityNeighbour
    {
        EUI64 extended;
        uint counter;
        ushort short_;
        bool heard;
    }

    enum Duration reassembly_timeout = 60.seconds;

    Array!SecurityNeighbour _neighbours;
    SecurityKey[3] _keys;
    uint _frame_counter;

    LowpanContext[16] _contexts;
    Reassembly[2] _reassembly;
    EUI64 _extended_address;
    ushort _pan_id = wpan_broadcast_pan;
    ushort _short_address = wpan_no_short_address;
    ushort _datagram_tag;
    ubyte _channel;
    byte _tx_power;
    ubyte _sequence;
    byte _lowpan_listeners;
    bool _promiscuous;
    bool _lowpan;

    void lowpan_changed()
    {
        bool on = _lowpan || _lowpan_listeners;
        _caps = cast(InterfaceCaps)(_lowpan ? _caps | InterfaceCaps.lowpan : _caps & ~InterfaceCaps.lowpan);
        set_l2mtu(on ? lowpan_mtu : wpan_max_payload);
        if (!on)
            lowpan_reset();
    }

    int fail_tx()
    {
        add_tx_drop();
        return -1;
    }

    int emit(ref const WpanFrame mac, const(ubyte)[] mesh, const(ubyte)[] fragment, const(ubyte)[] header,
             const(ubyte)[] body_, PCP pcp, MessageCallback callback, const(QueuePolicy)* policy)
    {
        bool secure = (mac.frame_control & 0x0008) != 0;
        size_t mic = secure ? wpan_mic_length : 0;
        ubyte[WpanFrame.max_header] mhr = void;
        size_t m = mac.write(mhr[], _sequence++);
        Packet* p = alloc_packet!WpanFrame(m + (secure ? wpan_aux_length : 0) + mesh.length + fragment.length +
                                           header.length + body_.length + mic);
        if (!p)
            return fail_tx();
        ubyte[] bytes = cast(ubyte[])p.payload;
        bytes[0 .. m] = mhr[0 .. m];
        size_t sealed_from;
        if (secure)
        {
            bytes[m] = wpan_security_control;
            bytes[m + 1 .. m + 5][0 .. 4] = _frame_counter.nativeToLittleEndian;
            bytes[m + 5] = _keys[0].index;
            m += wpan_aux_length;
            sealed_from = m;
        }
        bytes[m .. m + mesh.length] = mesh[];
        m += mesh.length;
        bytes[m .. m + fragment.length] = fragment[];
        m += fragment.length;
        bytes[m .. m + header.length] = header[];
        m += header.length;
        bytes[m .. $ - mic] = body_[];
        if (secure)
        {
            ubyte[wpan_mic_length] tag = void;
            if (!wpan_seal(_keys[0].key, _extended_address.b, bytes[0 .. $ - mic], sealed_from, tag))
            {
                packet_free(p);
                return fail_tx();
            }
            bytes[$ - mic .. $] = tag[];
            ++_frame_counter;
        }
        p.hdr!WpanFrame = mac;
        p.pcp = pcp;
        return transmit(p, callback, policy);
    }

    bool addressed_to_us(ref const WpanFrame mac) const pure
    {
        if (mac.dst_pan != wpan_broadcast_pan && mac.dst_pan != _pan_id)
            return false;
        if (mac.dst_mode == WpanAddressMode.extended)
            return mac.dst == _extended_address;
        ushort address = cast(ushort)mac.dst.ul;
        return mac.dst_mode == WpanAddressMode.short_ && (address == wpan_broadcast_short || address == _short_address);
    }

    void lowpan_input(const(Packet)* packet)
    {
        const(ubyte)[] frame = cast(const(ubyte)[])packet.data;
        WpanFrame mac;
        size_t offset = mac.parse(frame);
        // TODO: header IEs
        if (offset == 0 || mac.frame_type != WpanFrameType.data || (mac.frame_control & 0x0200) != 0 || !addressed_to_us(mac))
            return;

        ubyte[2] src_short = void, dst_short = void;
        LowpanLink link = LowpanLink(mac.link_address(true, src_short), mac.link_address(false, dst_short));
        LowpanFrame info;
        info.src[0 .. link.src.length] = link.src[];
        info.src_length = cast(ubyte)link.src.length;
        info.dst[0 .. link.dst.length] = link.dst[];
        info.dst_length = cast(ubyte)link.dst.length;
        const(ubyte)[] payload = frame[offset .. $];
        ubyte[wpan_max_payload] clear = void;
        if (mac.frame_control & 0x0008)
        {
            if (!open_frame(mac, frame, offset, clear, payload))
                return add_rx_drop();
            info.flags |= LowpanFrame.secured;
        }
        LowpanMesh mesh;
        LowpanFragment fragment;
        bool fragmented;

        while (payload.length != 0)
        {
            final switch (lowpan_dispatch(payload[0]))
            {
                case LowpanDispatch.none:
                    return;

                case LowpanDispatch.mesh:
                {
                    size_t n = lowpan_parse_mesh(payload, mesh);
                    // TODO: a frame whose final address is another node is the mesh router's to forward
                    // TODO: extended mesh addresses; Thread meshes by short address only
                    if (n == 0 || mesh.origin_length != 2 || mesh.final_length != 2 || !mesh_final_is_us(mesh))
                        return;
                    link = LowpanLink(mesh.origin[0 .. 2], mesh.final_[0 .. 2]);
                    info.flags |= LowpanFrame.meshed;
                    info.mesh_origin = mesh.origin[0 .. 2];
                    info.mesh_final = mesh.final_[0 .. 2];
                    info.hops = mesh.hops;
                    payload = payload[n .. $];
                    continue;
                }

                case LowpanDispatch.broadcast:
                    if (payload.length < 2)
                        return;
                    payload = payload[2 .. $];
                    continue;

                case LowpanDispatch.fragment_first:
                case LowpanDispatch.fragment_next:
                {
                    size_t n = lowpan_parse_fragment(payload, fragment);
                    if (n == 0 || fragmented)
                        return;
                    payload = payload[n .. $];
                    if (!fragment.first)
                        return reassemble(link.src, fragment, payload);
                    fragmented = true;
                    continue;
                }

                case LowpanDispatch.ipv6:
                    return datagram_input(info, link.src, fragmented ? &fragment : null, null, payload[1 .. $]);

                case LowpanDispatch.iphc:
                {
                    ubyte[lowpan_max_expanded] header = void;
                    size_t used;
                    size_t n = lowpan_decompress(payload, link, _contexts[], header, used, fragmented ? fragment.size : 0);
                    if (n == 0)
                        return;
                    return datagram_input(info, link.src, fragmented ? &fragment : null, header[0 .. n], payload[used .. $]);
                }
            }
        }
    }

    bool open_frame(ref const WpanFrame mac, const(ubyte)[] frame, size_t offset, ref ubyte[wpan_max_payload] clear,
                    out const(ubyte)[] payload)
    {
        size_t start = offset + wpan_aux_length;
        if (frame.length < start + wpan_mic_length || frame[offset] != wpan_security_control)
            return false;
        uint counter = frame[offset + 1 .. offset + 5][0 .. 4].littleEndianToNative!uint;

        const(SecurityKey)* key;
        foreach (ref k; _keys)
            if (k.index != 0 && k.index == frame[offset + 5])
                key = &k;
        if (!key)
            return false;

        SecurityNeighbour* neighbour;
        foreach (ref n; _neighbours[])
        {
            if (mac.src_mode == WpanAddressMode.extended ? n.extended == mac.src : n.short_ == cast(ushort)mac.src.ul)
                neighbour = &n;
        }
        if (mac.src_mode != WpanAddressMode.extended && !neighbour)
            return false;
        if (neighbour && neighbour.heard && counter <= neighbour.counter)
            return false;

        EUI64 source = neighbour ? neighbour.extended : mac.src;
        size_t length = frame.length - start - wpan_mic_length;
        if (!wpan_unseal(key.key, source.b, frame, start, clear[0 .. length]))
            return false;
        if (neighbour)
        {
            neighbour.counter = counter;
            neighbour.heard = true;
        }
        payload = clear[0 .. length];
        return true;
    }

    bool mesh_final_is_us(ref const LowpanMesh mesh) const pure
        => ((mesh.final_[0] << 8) | mesh.final_[1]) == _short_address;

    void datagram_input(ref const LowpanFrame info, const(ubyte)[] source, const(LowpanFragment)* fragment,
                        const(ubyte)[] header, const(ubyte)[] body_)
    {
        size_t have = header.length + body_.length;
        size_t total = fragment ? fragment.size : have;
        if (total < lowpan_ipv6_header || have > total)
            return;

        Packet* p = alloc_packet!LowpanFrame(total);
        if (!p)
            return add_rx_drop();
        p.hdr!LowpanFrame = info;
        ubyte[] bytes = cast(ubyte[])p.payload;
        bytes[0 .. header.length] = header[];
        bytes[header.length .. have] = body_[];
        if (have == total)
            return datagram_complete(p);

        Reassembly* slot = &_reassembly[0];
        foreach (ref candidate; _reassembly)
        {
            if (candidate.packet && candidate.tag == fragment.tag && candidate.source[0 .. candidate.source_length] == source[])
            {
                slot = &candidate;
                break;
            }
            if (!candidate.packet || (slot.packet && candidate.started < slot.started))
                slot = &candidate;
        }
        packet_free(slot.packet);
        slot.packet = p;
        slot.started = getTime();
        slot.source[0 .. source.length] = source[];
        slot.source_length = cast(ubyte)source.length;
        slot.tag = fragment.tag;
        slot.received = cast(ushort)have;
    }

    // TODO: fragments are taken in order only; one that arrives early abandons its datagram
    void reassemble(const(ubyte)[] source, ref const LowpanFragment fragment, const(ubyte)[] body_)
    {
        foreach (ref slot; _reassembly)
        {
            if (!slot.packet || slot.tag != fragment.tag || slot.packet.length != fragment.size ||
                slot.source[0 .. slot.source_length] != source[])
                continue;
            if (fragment.offset < slot.received)
                return;
            if (fragment.offset > slot.received || fragment.offset + body_.length > fragment.size ||
                getTime() - slot.started > reassembly_timeout)
            {
                packet_free(slot.packet);
                slot.packet = null;
                return add_rx_drop();
            }
            (cast(ubyte[])slot.packet.payload)[fragment.offset .. fragment.offset + body_.length] = body_[];
            slot.received += cast(ushort)body_.length;
            if (slot.received == fragment.size)
            {
                Packet* p = slot.packet;
                slot.packet = null;
                datagram_complete(p);
            }
            return;
        }
    }

    // a layer that listens is the datagram's interface; the radio is only where no layer stands above it
    void datagram_complete(Packet* p)
    {
        fire_subscribers(p);
        if (!_lowpan)
            return packet_free(p);
        p = packet_mutable(p);
        if (!p)
            return add_rx_drop();
        deliver(p);
    }

    bool channel_valid() const pure
        => _channel >= 11 && _channel <= 26;
}


struct WpanInterfaceModule
{
    mixin DeclareStaticModule!"interface.wpan";
nothrow @nogc:

    static void init()
    {
        register_packet_codec!WpanFrame();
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

    // the MHR written from a parsed header is the one it was parsed from
    ubyte[WpanFrame.max_header] mhr;
    assert(h.parse(ext_frame[]) == 23 && h.write(mhr[], 0x07) == 23 && mhr[] == ext_frame[]);
    assert(h.parse(short_frame[]) == 9 && h.write(mhr[], 0x2A) == 9 && mhr[0 .. 9] == short_frame[]);
    assert(h.parse(v2_ext_ext_compressed[]) == 19 && h.write(mhr[], 0x07) == 19 && mhr[0 .. 19] == v2_ext_ext_compressed[]);

    static final class Radio : WpanInterface
    {
        enum type_name = "lowpan-test-radio";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Radio, id, flags);
            _state = State.running;
        }
        override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
        {
            if (packet.type == PacketType._6lowpan)
                return transmit_lowpan(packet, callback, policy);
            ++frames;
            if (packet.length > longest)
                longest = packet.length;
            if (peer)
                peer.incoming_packet(packet);
            else
                packet_free(packet);
            return 0;
        }

        void inject(Packet* packet)
        {
            incoming_packet(packet);
        }

        Radio peer;
        uint frames, longest;
    }

    static struct Stack
    {
    nothrow @nogc:
        ubyte[lowpan_mtu] datagram;
        size_t length;
        uint count;

        void input(Packet* packet, BaseInterface)
        {
            ++count;
            length = packet.length;
            datagram[0 .. length] = cast(const(ubyte)[])packet.data;
            packet_free(packet);
        }
    }

    Radio a = Collection!Radio().create("lowpan-test-a");
    Radio b = Collection!Radio().create("lowpan-test-b");
    Stack stack;
    assert(register_frame_handler(PacketType._6lowpan, &stack.input));
    scope (exit)
    {
        unregister_frame_handler(PacketType._6lowpan);
        a.destroy();
        b.destroy();
        Collection!BaseInterface().update_all();
    }
    a.peer = b;
    a._pan_id = b._pan_id = 0x1234;
    a._extended_address = EUI64(0x02, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x0A);
    b._extended_address = EUI64(0x02, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x0B);
    a.lowpan = true;
    assert(a.actual_mtu == lowpan_mtu && (a.caps & InterfaceCaps.lowpan));

    ubyte[lowpan_mtu] datagram;
    foreach (i, ref x; datagram)
        x = cast(ubyte)(i * 7);
    void address(size_t at, ushort prefix, const(ubyte)[] link)
    {
        datagram[at .. at + 8] = 0;
        datagram[at .. at + 2] = prefix.nativeToBigEndian;
        lowpan_link_iid(link, datagram[at + 8 .. at + 16]);
    }
    int send(size_t length)
    {
        datagram[0 .. 4] = 0;
        datagram[0] = 0x60;
        datagram[4 .. 6] = (cast(ushort)(length - 40)).nativeToBigEndian;
        datagram[6] = 17;
        datagram[7] = 64;
        datagram[44 .. 46] = (cast(ushort)(length - 40)).nativeToBigEndian;
        StackPacket p;
        p.init!LowpanFrame(datagram[0 .. length]) = LowpanFrame.init;
        return a.forward(&p.packet);
    }

    // the receiver reads 6LoWPAN only where it is told the PAN carries it
    address(8, 0xFE80, a._extended_address.b[]);
    address(24, 0xFE80, b._extended_address.b[]);
    assert(send(100) == 0 && a.frames == 1 && stack.count == 0);
    b.lowpan = true;

    // link-local between extended addresses: one frame, 21 bytes of MHR, 2 of IPHC, 7 of UDP header
    assert(send(100) == 0 && a.frames == 2 && a.longest == 21 + 9 + 52);
    assert(stack.count == 1 && stack.datagram[0 .. stack.length] == datagram[0 .. 100]);

    // the minimum IPv6 MTU crosses in fragments that each fit the radio
    a.longest = 0;
    assert(send(lowpan_mtu) == 0 && a.frames > 12 && a.longest <= wpan_max_payload);
    assert(stack.count == 2 && stack.datagram[0 .. stack.length] == datagram[]);

    // short addresses under a context, to all nodes, and to a node that is not there
    static immutable ubyte[8] mesh_local = [0xFD, 0x00, 0x0D, 0xB8, 0, 0, 0, 0];
    a.set_lowpan_context(0, mesh_local[], 64);
    b.set_lowpan_context(0, mesh_local[], 64);
    a._short_address = 0x0400;
    b._short_address = 0x0401;
    static immutable ubyte[2] short_a = [0x04, 0x00], short_b = [0x04, 0x01], short_c = [0x04, 0x02];
    address(8, 0xFD00, short_a[]);
    datagram[10 .. 12] = mesh_local[2 .. 4];
    datagram[24 .. 40] = datagram[8 .. 24];
    datagram[39] = 0x01;
    a.longest = 0;
    assert(send(100) == 0 && a.longest == 9 + 9 + 52);
    assert(stack.count == 3 && stack.datagram[0 .. stack.length] == datagram[0 .. 100]);

    datagram[39] = 0x02;
    assert(send(100) == 0 && stack.count == 3);

    datagram[24 .. 40] = 0;
    datagram[24] = 0xFF;
    datagram[25] = 0x02;
    datagram[39] = 0x01;
    assert(send(lowpan_mtu) == 0);
    assert(stack.count == 4 && stack.datagram[0 .. stack.length] == datagram[]);

    // a layer above names the link for an address that does not, meshes it, and sees the link it arrived over
    static struct Above
    {
    nothrow @nogc:
        LowpanFrame seen;
        uint count;

        void input(const(Packet)* packet, BaseInterface, PacketDirection, void*)
        {
            ++count;
            seen = packet.hdr!LowpanFrame;
        }
    }
    Above above;
    b.subscribe(&above.input, PacketFilter(type: PacketType._6lowpan), null);
    scope (exit) b.unsubscribe(&above.input);

    address(24, 0xFD00, short_c[]);
    datagram[26 .. 28] = mesh_local[2 .. 4];
    datagram[32 .. 40] = 0xA5;
    datagram[4 .. 6] = ushort(60).nativeToBigEndian;
    datagram[44 .. 46] = ushort(60).nativeToBigEndian;
    {
        StackPacket meshed;
        ref hint = meshed.init!LowpanFrame(datagram[0 .. 100]);
        hint = LowpanFrame.init;
        hint.dst[0 .. 2] = short_b[];
        hint.dst_length = 2;
        hint.flags = LowpanFrame.meshed;
        hint.mesh_origin = short_a;
        hint.mesh_final = short_b;
        hint.hops = 5;
        a.longest = 0;
        assert(a.forward(&meshed.packet) == 0 && a.longest == 9 + 5 + 2 + 8 + 7 + 52);
    }
    assert(stack.count == 5 && stack.datagram[0 .. stack.length] == datagram[0 .. 100]);
    assert(above.count == 1 && above.seen.src[0 .. above.seen.src_length] == short_a[]);
    assert(above.seen.flags == LowpanFrame.meshed && above.seen.mesh_origin == short_a && above.seen.hops == 5);

    // secured: the payload crosses sealed, short sources open under the neighbour's extended address, replays do not
    static immutable ubyte[16] mac_key = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF];
    static struct Tap
    {
    nothrow @nogc:
        ubyte[wpan_max_payload] frame;
        size_t length;

        void input(const(Packet)* packet, BaseInterface, PacketDirection, void*)
        {
            length = packet.length;
            frame[0 .. length] = cast(const(ubyte)[])packet.data;
        }
    }
    Tap tap;
    b.subscribe(&tap.input, PacketFilter(type: PacketType.wpan), null);
    scope (exit) b.unsubscribe(&tap.input);
    int send_secured(size_t length)
    {
        datagram[4 .. 6] = (cast(ushort)(length - 40)).nativeToBigEndian;
        datagram[44 .. 46] = (cast(ushort)(length - 40)).nativeToBigEndian;
        StackPacket sealed;
        ref hint = sealed.init!LowpanFrame(datagram[0 .. length]);
        hint = LowpanFrame.init;
        hint.dst[0 .. 2] = short_b[];
        hint.dst_length = 2;
        hint.flags = LowpanFrame.secured;
        return a.forward(&sealed.packet);
    }

    ulong drops = a.tx_dropped;
    assert(send_secured(100) < 0 && a.tx_dropped == drops + 1);
    a.set_security_key(0, 1, mac_key);
    a.frame_counter = 0x1000;
    a.longest = 0;
    drops = b.rx_dropped;
    assert(send_secured(100) == 0 && a.longest == 9 + 6 + 2 + 8 + 7 + 52 + 4 && a.frame_counter == 0x1001);
    assert(stack.count == 5 && b.rx_dropped == drops + 1);
    assert(tap.frame[9] == wpan_security_control && tap.frame[14] == 1 && tap.frame[15 + 17 .. 15 + 69] != datagram[48 .. 100]);

    b.set_security_key(1, 1, mac_key);
    assert(send_secured(100) == 0 && stack.count == 5);
    b.set_security_neighbour(a._extended_address, 0x0400);
    assert(send_secured(100) == 0 && stack.count == 6 && stack.datagram[0 .. stack.length] == datagram[0 .. 100]);
    assert(above.count == 2 && (above.seen.flags & LowpanFrame.secured));
    assert(send_secured(lowpan_mtu) == 0 && stack.count == 7 && stack.datagram[0 .. stack.length] == datagram[]);

    a.frame_counter = 0x1002;
    assert(send_secured(100) == 0 && stack.count == 7);

    Packet* forged = alloc_packet!WpanFrame(tap.frame[0 .. tap.length]);
    forged.hdr!WpanFrame.parse(tap.frame[0 .. tap.length]);
    b.remove_security_neighbour(a._extended_address);
    b.set_security_neighbour(a._extended_address, 0x0400);
    (cast(ubyte[])forged.payload)[$ - 1] ^= 1;
    b.inject(forged);
    assert(stack.count == 7);

    datagram[4 .. 6] = ushort(60).nativeToBigEndian;
    datagram[44 .. 46] = ushort(60).nativeToBigEndian;

    // with the property off the layer above still listens, and the stack is left out
    datagram[24 .. 40] = datagram[8 .. 24];
    datagram[39] = 0x01;
    uint stacked = stack.count, listened = above.count;
    b.lowpan = false;
    assert(send(100) == 0 && stack.count == stacked && above.count == listened);
    b.lowpan_listen(true);
    assert(send(100) == 0 && stack.count == stacked && above.count == listened + 1);
    b.lowpan_listen(false);
}
