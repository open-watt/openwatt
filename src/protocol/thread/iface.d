module protocol.thread.iface;

import urt.crypto.random;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.secret;

import router.iface;
import router.iface.checksum;
import router.iface.lowpan;
import router.iface.mac;
import router.iface.packet;
import router.iface.wpan;

import protocol.thread.mle;

nothrow @nogc:


enum ThreadRole : ubyte
{
    detached,
    child,
}

// A Thread node over an 802.15.4 radio: it attaches to the network the radio's channel and PAN select, keys the
// radio's MAC security, and is the IPv6 interface of what it has joined. An end device that stays awake, for now.
final class ThreadInterface : BaseInterface
{
    alias Properties = AliasSeq!(Prop!("radio",  radio),
                                 Prop!("secret", secret),
                                 Prop!("role",   role,   "status", "d"),
                                 Prop!("rloc16", rloc16, "status", "d"));
nothrow @nogc:

    ~this() {}

    enum type_name = "thread";
    enum path = "/interface/thread";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ThreadInterface, id, flags);
    }

    final inout(WpanInterface) radio() inout pure
        => _radio.get;
    final void radio(WpanInterface value)
    {
        if (_radio.get is value)
            return;
        unsubscribe_radio();
        _radio = value;
        mark_set!(typeof(this), "radio")();
        restart();
    }

    // the network key, as 32 hex digits
    final inout(Secret) secret() inout pure
        => _secret.get;
    final void secret(Secret value)
    {
        if (_secret.get is value)
            return;
        _secret = value;
        mark_set!(typeof(this), "secret")();
        restart();
    }

    final ThreadRole role() const pure
        => _role;

    final ushort rloc16() const pure
        => _rloc16;

    override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
    {
        assert(callback is null, "TODO: a delivery callback through the radio's own forward()");
        WpanInterface r = _radio.get;
        if (packet.type != PacketType._6lowpan || !r || _role == ThreadRole.detached || packet.length < lowpan_ipv6_header)
            return drop_tx(packet);

        const(ubyte)[] datagram = cast(const(ubyte)[])packet.data;
        ref hint = packet.hdr!LowpanFrame;
        hint.flags |= LowpanFrame.secured;
        // an end device leaves routing to its parent: what is not on the link goes there
        // TODO: multicast wider than the link goes out as a broadcast the parent does not forward
        bool on_link = datagram[24] == 0xFF || (datagram[24] == 0xFE && (datagram[25] & 0xC0) == 0x80);
        if (!on_link)
        {
            hint.dst[0] = cast(ubyte)(_parent_rloc16 >> 8);
            hint.dst[1] = cast(ubyte)_parent_rloc16;
            hint.dst_length = 2;
        }

        uint length = packet.length;
        int result = r.forward(packet, null, policy);
        if (result < 0)
            add_tx_drop();
        else
            add_tx_frame(length);
        return result < 0 ? -1 : 0;
    }

protected:

    override bool validate() const
        => _radio !is null && _secret !is null && super.validate();

    override const(char)[] status_message() const
    {
        if (_radio is null)
            return "radio is not set";
        if (_secret is null)
            return "secret is not set";
        return super.status_message();
    }

    override bool carrier() const
        => _role != ThreadRole.detached;

    override CompletionStatus startup()
    {
        WpanInterface r = _radio.get;
        if (!r || !r.running)
            return CompletionStatus.continue_;

        ubyte[16] network_key = void, mac_key = void;
        if (!read_network_key(network_key))
        {
            log.error("secret is not a Thread network key for this service");
            return CompletionStatus.error;
        }
        thread_derive_keys(network_key, _key_sequence, _mle_key, mac_key);
        r.set_security_key(0, thread_key_index(_key_sequence), mac_key);

        r.lowpan_listen(true);
        r.subscribe(&radio_packet, PacketFilter(type: PacketType._6lowpan), null);
        r.subscribe(&radio_state_change);
        _subscribed = true;

        _caps = cast(InterfaceCaps)(_caps | InterfaceCaps.lowpan);
        set_l2mtu(lowpan_mtu);
        begin_attach();
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        unsubscribe_radio();
        disarm();
        _attach = Attach.idle;
        _role = ThreadRole.detached;
        _rloc16 = wpan_no_short_address;
        return super.shutdown();
    }

private:
    enum Attach : ubyte
    {
        idle,
        parent_request,
        child_id_request,
        attached,
    }

    enum ubyte device_mode = MleMode.rx_on_when_idle | MleMode.secure_data_requests | MleMode.full_network_data;
    enum ubyte thread_version = 2;
    enum uint child_timeout = 240;
    enum ubyte meshcop_mesh_local_prefix = 7;
    enum size_t max_mle_body = 512;

    ObjectRef!WpanInterface _radio;
    ObjectRef!Secret _secret;
    ubyte[16] _mle_key;
    ubyte[8] _challenge;
    ubyte[8] _parent_challenge;
    EUI64 _parent;
    uint _key_sequence;
    uint _mle_counter;
    ushort _rloc16 = wpan_no_short_address;
    ushort _parent_rloc16;
    ubyte _parent_challenge_length;
    ubyte _attempts;
    ThreadRole _role;
    Attach _attach;
    bool _subscribed;
    bool _timer_armed;

    void unsubscribe_radio()
    {
        if (!_subscribed)
            return;
        _radio.unsubscribe(&radio_state_change);
        _radio.unsubscribe(&radio_packet);
        _radio.lowpan_listen(false);
        _subscribed = false;
    }

    void radio_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    bool read_network_key(ref ubyte[16] key) const
    {
        const(Secret) s = _secret.get;
        if (!s || !s.allow_service("thread"))
            return false;
        const(char)[] text = s.plaintext;
        if (text.length != 32)
            return false;
        foreach (i, c; text)
        {
            uint digit = c >= '0' && c <= '9' ? c - '0' : (c | 0x20) >= 'a' && (c | 0x20) <= 'f' ? (c | 0x20) - 'a' + 10 : 16;
            if (digit == 16)
                return false;
            key[i / 2] = cast(ubyte)(i & 1 ? key[i / 2] | digit : digit << 4);
        }
        return true;
    }

    void arm(Duration after)
    {
        disarm();
        // a unittest has no loop to run a timer
        version (unittest)
            if (!g_app)
                return;
        g_app.schedule(getTime() + after, &on_timer);
        _timer_armed = true;
    }

    void disarm()
    {
        if (_timer_armed)
            g_app.cancel(&on_timer);
        _timer_armed = false;
    }

    void on_timer(MonoTime)
    {
        _timer_armed = false;
        final switch (_attach)
        {
            case Attach.idle:
                break;
            case Attach.parent_request:
                send_parent_request();
                break;
            case Attach.child_id_request:
                begin_attach();
                break;
            case Attach.attached:
                // TODO: a parent that stops answering is not noticed; count the responses and attach again
                send_child_update();
                arm((child_timeout / 2).seconds);
                break;
        }
    }

    void begin_attach()
    {
        if (_role != ThreadRole.detached)
        {
            _role = ThreadRole.detached;
            mark_set!(typeof(this), "role")();
            set_link(false);
        }
        _attach = Attach.parent_request;
        _attempts = 0;
        crypto_random_bytes(_challenge[]);
        send_parent_request();
    }

    void send_parent_request()
    {
        ubyte[32] buffer = void;
        auto b = MleBuilder(buffer[], MleCommand.parent_request);
        b.put(MleTlv.mode, device_mode);
        b.put(MleTlv.challenge, _challenge[]);
        // routers first, then the end devices that could become one
        b.put(MleTlv.scan_mask, _attempts & 1 ? 0xC0 : 0x80);
        b.put(MleTlv.version_, 0, thread_version);
        static immutable ubyte[16] all_routers = [0xFF, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02];
        ++_attempts;
        arm(_attempts & 1 ? 1.seconds : 2.seconds);
        send_mle(all_routers, null, b.message);
    }

    void send_child_id_request()
    {
        WpanInterface r = _radio.get;
        if (!r)
            return;
        ubyte[64] buffer = void;
        auto b = MleBuilder(buffer[], MleCommand.child_id_request);
        b.put(MleTlv.response, _parent_challenge[0 .. _parent_challenge_length]);
        b.put32(MleTlv.link_frame_counter, r.frame_counter);
        b.put32(MleTlv.mle_frame_counter, _mle_counter);
        b.put(MleTlv.mode, device_mode);
        b.put32(MleTlv.timeout, child_timeout);
        b.put(MleTlv.version_, 0, thread_version);
        // TODO: register a mesh-local address; without one the node is reached by its routing locator alone
        b.put(MleTlv.address_registration);
        b.put(MleTlv.tlv_request, MleTlv.address16, MleTlv.network_data);
        send_to_parent(b.message);
    }

    void send_child_update()
    {
        ubyte[32] buffer = void;
        auto b = MleBuilder(buffer[], MleCommand.child_update_request);
        b.put(MleTlv.mode, device_mode);
        b.put(MleTlv.source_address, cast(ubyte)(_rloc16 >> 8), cast(ubyte)_rloc16);
        b.put32(MleTlv.timeout, child_timeout);
        send_to_parent(b.message);
    }

    void send_to_parent(const(ubyte)[] body_)
    {
        ubyte[16] destination;
        destination[0] = 0xFE;
        destination[1] = 0x80;
        lowpan_link_iid(_parent.b[], destination[8 .. 16]);
        send_mle(destination, _parent.b[], body_);
    }

    // MLE secures itself, so its frames cross the link with MAC security off
    void send_mle(ref const ubyte[16] destination, const(ubyte)[] link_destination, const(ubyte)[] body_)
    {
        WpanInterface r = _radio.get;
        if (!r)
            return;
        enum size_t headers = lowpan_ipv6_header + lowpan_udp_header;
        ubyte[headers + mle_overhead + 128] storage = void;
        assert(body_.length <= 128);
        ubyte[] datagram = storage[0 .. headers + mle_overhead + body_.length];
        size_t payload = datagram.length - lowpan_ipv6_header;

        ubyte[8] sender = r.extended_address.b;
        ubyte[16] source;
        source[0] = 0xFE;
        source[1] = 0x80;
        lowpan_link_iid(sender[], source[8 .. 16]);

        datagram[0 .. 4] = 0;
        datagram[0] = 0x60;
        datagram[4] = cast(ubyte)(payload >> 8);
        datagram[5] = cast(ubyte)payload;
        datagram[6] = 17;
        datagram[7] = 255;
        datagram[8 .. 24] = source[];
        datagram[24 .. 40] = destination[];
        datagram[40] = datagram[42] = mle_port >> 8;
        datagram[41] = datagram[43] = mle_port & 0xFF;
        datagram[44] = cast(ubyte)(payload >> 8);
        datagram[45] = cast(ubyte)payload;
        datagram[46 .. 48] = 0;
        if (mle_seal(_mle_key, sender, source, destination, _mle_counter, _key_sequence, body_, datagram[headers .. $]) == 0)
            return;
        ++_mle_counter;
        complete_checksum(datagram, EtherType.ip6);

        Packet* p = alloc_packet!LowpanFrame(datagram);
        if (!p)
            return;
        ref hint = p.hdr!LowpanFrame;
        hint = LowpanFrame.init;
        hint.dst[0 .. link_destination.length] = link_destination[];
        hint.dst_length = cast(ubyte)link_destination.length;
        hint.src_length = 8;
        p.pcp = PCP.nc;
        r.forward(p);
    }

    static bool is_mle(const(ubyte)[] datagram) pure
        => datagram.length > lowpan_ipv6_header + lowpan_udp_header + mle_overhead && datagram[6] == 17 &&
           datagram[42] == mle_port >> 8 && datagram[43] == (mle_port & 0xFF);

    void radio_packet(const(Packet)* packet, BaseInterface, PacketDirection, void*)
    {
        const(ubyte)[] datagram = cast(const(ubyte)[])packet.data;
        if (is_mle(datagram))
            return mle_input(datagram);
        // whatever is not MLE and crossed the link in the clear is not from this network
        if (!(packet.hdr!LowpanFrame.flags & LowpanFrame.secured) || _role == ThreadRole.detached)
            return;
        if (Packet* p = packet_retain(packet))
            incoming_packet(p);
    }

    void mle_input(const(ubyte)[] datagram)
    {
        ubyte[16] source = datagram[8 .. 24], destination = datagram[24 .. 40];
        const(ubyte)[] message = datagram[lowpan_ipv6_header + lowpan_udp_header .. $];
        // TODO: the neighbouring key sequences, and a counter per neighbour to refuse a replayed message
        uint sequence, counter;
        if (!mle_peek(message, sequence, counter) || sequence != _key_sequence || source[0] != 0xFE || source[1] != 0x80)
            return;
        ubyte[8] sender = void;
        if (lowpan_iid_link(source[8 .. 16], sender[]) != 8 || message.length > max_mle_body)
            return;

        ubyte[max_mle_body] body_ = void;
        size_t n = mle_open(_mle_key, sender, source, destination, message, body_[]);
        if (n == 0)
            return;
        const(ubyte)[] tlvs = body_[1 .. n];
        switch (body_[0])
        {
            case MleCommand.parent_response:
                return on_parent_response(EUI64(sender), tlvs);
            case MleCommand.child_id_response:
                return on_child_id_response(EUI64(sender), tlvs);
            default:
                // TODO: a parent's child update request and a neighbour's link request go unanswered
                return;
        }
    }

    void on_parent_response(EUI64 sender, const(ubyte)[] tlvs)
    {
        if (_attach != Attach.parent_request)
            return;
        const(ubyte)[] response = mle_find(tlvs, MleTlv.response);
        const(ubyte)[] challenge = mle_find(tlvs, MleTlv.challenge);
        const(ubyte)[] address = mle_find(tlvs, MleTlv.source_address);
        if (response != _challenge[] || challenge.length == 0 || challenge.length > _parent_challenge.length || address.length != 2)
            return;

        // TODO: gather the answers to a scan and take the parent with the best link, not the first to answer
        _parent = sender;
        _parent_rloc16 = (address[0] << 8) | address[1];
        _parent_challenge[0 .. challenge.length] = challenge[];
        _parent_challenge_length = cast(ubyte)challenge.length;
        _attach = Attach.child_id_request;
        arm(2.seconds);
        send_child_id_request();
    }

    void on_child_id_response(EUI64 sender, const(ubyte)[] tlvs)
    {
        WpanInterface r = _radio.get;
        const(ubyte)[] address = mle_find(tlvs, MleTlv.address16);
        if (_attach != Attach.child_id_request || sender != _parent || address.length != 2 || !r)
            return;

        _rloc16 = (address[0] << 8) | address[1];
        r.short_address = _rloc16;
        r.set_security_neighbour(_parent, _parent_rloc16);
        // a request that names no dataset of its own is answered with the network's
        const(ubyte)[] prefix = mle_find(mle_find(tlvs, MleTlv.active_dataset), meshcop_mesh_local_prefix);
        if (prefix.length == 8)
            r.set_lowpan_context(0, prefix, 64);
        // TODO: the stack is not yet given the link-local and routing-locator addresses this interface now holds
        // TODO: the network data's prefixes and 6LoWPAN contexts

        _attach = Attach.attached;
        _role = ThreadRole.child;
        mark_set!(typeof(this), [ "role", "rloc16" ])();
        set_link(true);
        arm((child_timeout / 2).seconds);
    }
}


unittest
{
    static final class Radio : WpanInterface
    {
        enum type_name = "thread-test-radio";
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
            last_length = packet.length;
            last[0 .. last_length] = cast(const(ubyte)[])packet.data;
            if (peer)
                peer.inject(packet);
            else
                packet_free(packet);
            return 0;
        }
        void inject(Packet* packet)
        {
            incoming_packet(packet);
        }
        void address(EUI64 value)
        {
            adopt_extended_address(value);
        }

        Radio peer;
        ubyte[wpan_max_payload] last;
        size_t last_length;
        uint frames;
    }

    // the parent's half of an attach, enough of it to answer a child
    static struct Parent
    {
    nothrow @nogc:
        Radio radio;
        ubyte[16] mle_key;
        ubyte[8] challenge = [9, 8, 7, 6, 5, 4, 3, 2];
        ubyte[8] child;
        uint counter;
        uint requests, child_ids, updates, data;
        bool answer = true;

        void input(const(Packet)* packet, BaseInterface, PacketDirection, void*)
        {
            const(ubyte)[] d = cast(const(ubyte)[])packet.data;
            if (d[6] != 17 || d[42] != 0x4D || d[43] != 0x4C)
            {
                assert(packet.hdr!LowpanFrame.flags & LowpanFrame.secured);
                ++data;
                return;
            }
            assert(!(packet.hdr!LowpanFrame.flags & LowpanFrame.secured) && d[7] == 255);
            ubyte[16] source = d[8 .. 24], destination = d[24 .. 40];
            lowpan_iid_link(source[8 .. 16], child[]);
            ubyte[128] body_;
            size_t n = mle_open(mle_key, child, source, destination, d[48 .. $], body_[]);
            assert(n != 0);
            const(ubyte)[] tlvs = body_[1 .. n];

            ubyte[96] buffer;
            if (body_[0] == MleCommand.parent_request)
            {
                ++requests;
                assert(mle_find(tlvs, MleTlv.mode)[0] == 0x0D && mle_find(tlvs, MleTlv.version_).length == 2);
                if (!answer)
                    return;
                auto b = MleBuilder(buffer[], MleCommand.parent_response);
                b.put(MleTlv.source_address, 0x58, 0x00);
                b.put(MleTlv.response, mle_find(tlvs, MleTlv.challenge));
                b.put(MleTlv.challenge, challenge[]);
                reply(source, b.message);
            }
            else if (body_[0] == MleCommand.child_id_request)
            {
                ++child_ids;
                assert(mle_find(tlvs, MleTlv.response) == challenge[] && mle_has(tlvs, MleTlv.address_registration));
                assert(mle_find(tlvs, MleTlv.timeout).length == 4 && mle_find(tlvs, MleTlv.tlv_request).length == 2);
                auto b = MleBuilder(buffer[], MleCommand.child_id_response);
                b.put(MleTlv.source_address, 0x58, 0x00);
                b.put(MleTlv.address16, 0x58, 0x01);
                b.put(MleTlv.active_dataset, 0, 3, 'o', 'w', 't', 7, 8, 0xFD, 0x00, 0x0D, 0xB8, 0, 0, 0, 0);
                reply(source, b.message);
            }
            else if (body_[0] == MleCommand.child_update_request)
                ++updates;
        }

        void reply(ref const ubyte[16] destination, const(ubyte)[] body_)
        {
            ubyte[8] sender = radio.extended_address.b;
            ubyte[16] source;
            source[0] = 0xFE;
            source[1] = 0x80;
            lowpan_link_iid(sender[], source[8 .. 16]);
            ubyte[48 + mle_overhead + 96] storage;
            ubyte[] d = storage[0 .. 48 + mle_overhead + body_.length];
            d[0] = 0x60;
            d[5] = cast(ubyte)(d.length - 40);
            d[6] = 17;
            d[7] = 255;
            d[8 .. 24] = source[];
            d[24 .. 40] = destination[];
            d[40] = d[42] = 0x4D;
            d[41] = d[43] = 0x4C;
            d[45] = cast(ubyte)(d.length - 40);
            assert(mle_seal(mle_key, sender, source, destination, counter++, 0, body_, d[48 .. $]) != 0);
            complete_checksum(d, EtherType.ip6);
            StackPacket p;
            p.init!LowpanFrame(d) = LowpanFrame.init;
            radio.forward(&p.packet);
        }
    }

    static immutable ubyte[16] network_key = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF];

    Radio child_radio = Collection!Radio().create("thread-test-child-radio");
    Radio parent_radio = Collection!Radio().create("thread-test-parent-radio");
    child_radio.peer = parent_radio;
    parent_radio.peer = child_radio;
    child_radio.pan_id = 0xFACE;
    parent_radio.pan_id = 0xFACE;
    child_radio.address = EUI64(0x02, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x0C);
    parent_radio.address = EUI64(0x02, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x0D);
    parent_radio.short_address = 0x5800;
    parent_radio.lowpan_listen(true);
    static immutable ubyte[8] mesh_local = [0xFD, 0x00, 0x0D, 0xB8, 0, 0, 0, 0];
    parent_radio.set_lowpan_context(0, mesh_local[], 64);

    Parent parent;
    parent.radio = parent_radio;
    ubyte[16] mac_key;
    thread_derive_keys(network_key, 0, parent.mle_key, mac_key);
    parent_radio.set_security_key(0, 1, mac_key);
    parent_radio.set_security_neighbour(child_radio.extended_address, 0x5801);
    parent_radio.subscribe(&parent.input, PacketFilter(type: PacketType._6lowpan), null);

    Secret secret = Collection!Secret().create("thread-test-key", ObjectFlags.none,
                                               NamedArgument("password", "00112233445566778899aabbccddeeff"),
                                               NamedArgument("services", "thread"));
    assert(secret);
    ThreadInterface thread = Collection!ThreadInterface().create("thread-test", ObjectFlags.none,
                                                                 NamedArgument("radio", child_radio),
                                                                 NamedArgument("secret", secret));
    assert(thread);
    scope (exit)
    {
        parent_radio.unsubscribe(&parent.input);
        thread.destroy();
        secret.destroy();
        child_radio.destroy();
        parent_radio.destroy();
        Collection!BaseInterface().update_all();
    }

    // startup sends the parent request, and the parent's answers carry it through to a child
    foreach (_; 0 .. 3)
        Collection!BaseInterface().update_all();
    assert(thread.running && parent.requests == 1 && parent.child_ids == 1);
    assert(thread.role == ThreadRole.child && thread.rloc16 == 0x5801 && thread.link_up);
    assert(child_radio.short_address == 0x5801 && (thread.caps & InterfaceCaps.lowpan) && thread.actual_mtu == lowpan_mtu);

    // a datagram for somewhere off the link goes to the parent, sealed, from the short address it was given
    ubyte[80] datagram;
    datagram[0] = 0x60;
    datagram[5] = 40;
    datagram[6] = 58;
    datagram[7] = 64;
    static immutable ubyte[32] addresses = [0xFD, 0x00, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFE, 0, 0x58, 0x01,
                                            0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01];
    datagram[8 .. 40] = addresses[];
    StackPacket out_;
    out_.init!LowpanFrame(datagram[]) = LowpanFrame.init;
    assert(thread.forward(&out_.packet) == 0 && parent.data == 1);
    // data, secured, acknowledged, PAN compressed, short to short; then the destination and the source
    static immutable ubyte[2] frame_control = [0x69, 0x98];
    static immutable ubyte[4] short_addresses = [0x00, 0x58, 0x01, 0x58];
    assert(child_radio.last[0 .. 2] == frame_control[] && child_radio.last[5 .. 9] == short_addresses[]);
    assert(child_radio.last[9] == wpan_security_control);
}
