module protocol.thread.iface;

version (thread):

import urt.array;
import urt.crypto.random;
import urt.encoding : hex_decode;
import urt.endian;
import urt.hash : fnv1a64;
import urt.inet;
import urt.time;
import urt.util : max, min;

import manager;
import manager.base;
import manager.collection;
import manager.expression : NamedArgument;
import manager.features;
import manager.secret;
import manager.system : node_id;

import protocol.ip.address;
static if (has!"ipv6_ra")
    import protocol.ip.ra;
import protocol.ip.route;
static if (has!"srp")
    import protocol.dns.srp;
import protocol.thread.mle;
import protocol.thread.tmf;

import router.iface;
import router.iface.checksum;
import router.iface.ethernet;
import router.iface.mac;
import router.iface.packet;
import router.iface.priority_queue;
import router.iface.sixlowpan;
import router.iface.wpan;

nothrow @nogc:


// A Thread device that stays awake. It joins the network on a radio's channel and PAN as a child of the router it hears
// best. Where it has the whole dataset and no router answers, it leads the network itself and takes children. Either way
// it can route between the network and an uplink.
final class ThreadInterface : BaseInterface
{
    alias Properties = AliasSeq!(Prop!("radio",  radio),
                                 Prop!("secret", secret),
                                 Prop!("uplink", uplink),
                                 Prop!("rloc16", rloc16, "status", "d"));
nothrow @nogc:

    enum type_name = "thread";
    enum path = "/interface/thread";

    ~this() {}

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ThreadInterface, id, flags);
        _caps |= InterfaceCaps.lowpan;
        set_l2mtu(lowpan_mtu);
        _queue.init(1 + _held.length, 0, PCP.be, this);
    }

    inout(WpanInterface) radio() inout pure
        => _radio;
    void radio(WpanInterface value)
    {
        if (_radio is value)
            return;
        // before the change, so that it takes leave of the radio it was on
        restart();
        if (_phase == Phase.leaving)
            detach();
        _radio = value;
        mark_set!(typeof(this), "radio")();
    }

    inout(Secret) secret() inout pure
        => _secret;
    void secret(Secret value)
    {
        if (_secret is value)
            return;
        _secret = value;
        mark_set!(typeof(this), "secret")();
        restart();
    }

    inout(BaseInterface) uplink() inout pure
        => _uplink;
    const(char)[] uplink(BaseInterface value)
    {
        // what tells its hosts of the way here
        if (value && !dyn_cast!EthernetStation(value))
            return "uplink must be an ethernet interface";
        if (_uplink is value)
            return null;
        restart();
        _uplink = value;
        mark_set!(typeof(this), "uplink")();
        return null;
    }

    ushort rloc16() const pure
        => _rloc16;

    override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
    {
        if (packet.type != PacketType._6lowpan || !link_up)
            return drop_tx(packet);
        // TODO: multicast wider than the link needs a tunnel to the parent to reach the rest of the mesh
        int tag = _queue.enqueue(packet, callback, policy);
        if (tag < 0)
        {
            add_tx_drop();
            return -1;
        }
        send_next();
        return tag;
    }

    override void abort(int msg_handle, MessageState reason = MessageState.aborted)
    {
        foreach (ref held; _held)
        {
            if (held.tag == msg_handle)
                held.tag = 0;
        }
        _queue.abort(cast(ubyte)msg_handle, reason);
    }

    override MessageState msg_state(int msg_handle) const
    {
        if (_queue.find_in_flight(cast(ubyte)msg_handle))
            return MessageState.in_flight;
        return _queue.is_queued(cast(ubyte)msg_handle) ? MessageState.queued : MessageState.complete;
    }

    override ubyte tx_floor() const
        => _queue.floor();

protected:

    override bool validate() const
        => _radio && _secret && super.validate();

    override const(char)[] status_message() const
    {
        if (!_radio)
            return "radio is not set";
        if (!_secret)
            return "secret is not set";
        return super.status_message();
    }

    override bool carrier() const
        => _phase >= Phase.attached && _radio.running;

    override CompletionStatus startup()
    {
        if (!_radio)
            return CompletionStatus.continue_;
        if (!_secret.allow_service("thread") || !read_secret())
        {
            log.error("secret must be the network key or the active dataset, in hex digits, and allow the thread service");
            return CompletionStatus.error;
        }
        if (!_radio.running)
            return CompletionStatus.continue_;
        if (ulong device = node_id())
        {
            ubyte[8] iid = thread_mesh_iid(_network_key, device ^ fnv1a64(cast(const(ubyte)[])_radio.name[]));
            if (_mesh_iid != iid)
                _address = EUI64.init;      // another network
            _mesh_iid = iid;
        }
        if (!_address.ul)
        {
            if (recall())
                save();
            else if (!renew())
                return CompletionStatus.continue_;
        }
        else if (spent() && !renew())
            return CompletionStatus.continue_;
        if (!may_use(max(_mac_counter, _mle_counter)))
            return CompletionStatus.continue_;
        if (_radio.extended_address != _address)
        {
            _radio.extended_address = _address;
            return CompletionStatus.continue_;
        }
        _keys = thread_keys(_network_key, _sequence);
        _routable = thread_routable_prefix(_network_key);

        _radio.subscribe(&radio_packet, PacketFilter(type: PacketType.wpan), null);
        _radio.subscribe(&radio_state_change);
        _exit = _uplink && _uplink.link_up;
        if (_uplink)
            _uplink.subscribe(&uplink_state_change);
        _subscribed = true;

        ubyte[8] iid = void;
        lowpan_link_iid(iid, _address.b[]);
        set_address(0, link_local[], iid);

        _attempts = 0;
        seek();
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        // each frame the radio still holds will call back
        if (_in_radio || _phase == Phase.leaving)
            return CompletionStatus.continue_;
        foreach (ref a; _addresses)
        {
            if (IPv6Address address = a.get)
                address.destroy();
            a = null;
        }
        if (IPv6Route route = _gateway.get)
            route.destroy();
        _gateway = null;
        return CompletionStatus.complete;
    }

    // Shutdown comes later, and nothing of others may go out before it does.
    override void offline()
    {
        if (_subscribed)
        {
            _subscribed = false;
            if (_uplink)
                _uplink.unsubscribe(&uplink_state_change);
            _exit = false;
            if (_phase == Phase.attached && _uplink && _radio.running)
            {
                // the leader would list this border router until something else tells it, so shutdown waits for its answer
                _phase = Phase.leaving;
                _misses = 0;
                halt();
                if (_phase == Phase.leaving)
                {
                    publish();
                    arm(500.msecs);
                }
            }
            else
                detach();
        }
        super.offline();
    }

private:
    version (UseInternalIPStack)
    {
        enum advertises_route = has!"ipv6_ra";
        enum takes_services = has!"srp";
    }
    else
    {
        enum advertises_route = false;
        enum takes_services = false;
    }

    enum can_lead = has!"thread_leader";

    enum Phase : ubyte
    {
        idle,           // no request is out, so no answer is due
        leaving,        // the leader is asked to forget this border router
        seeking,
        joining,
        attached,
        leader,
    }

    // data frames of the 2006 version, compressed to one PAN
    enum FrameControl : ushort
    {
        data = 0x9869,          // secured and acknowledged, between short addresses
        data_broadcast = 0x9849,
        mle = 0xDC61,           // acknowledged, between extended addresses
        mle_secured = 0xDC69,
        mle_broadcast = 0xD841, // from the extended address

        // what the bits of those mean
        security = 0x0008,
        more = 0x0010,          // to come for the same device
        acknowledged = 0x0020,
        extended_destination = 0x0400,
        extended_source = 0x4000,
    }

    static immutable ubyte[6] short_iid = [0, 0, 0, 0xFF, 0xFE, 0];
    static immutable ubyte[8] link_local = [0xFE, 0x80, 0, 0, 0, 0, 0, 0];
    enum ubyte mac_control = 0x0D;      // ENC-MIC-32, with a key index
    enum size_t mac_security = 6;
    enum size_t max_frame = 125;
    enum ubyte device_mode = 0x0D;      // awake, secures its data requests, wants all the network data
    enum uint child_timeout = 240;
    enum Duration lookup_timeout = 3.seconds;
    enum Duration sleep_timeout = 20.seconds;
    enum size_t max_held_asleep = 4;    // for one child, or an absent one would keep all the room
    enum ubyte data_request = 4;        // the MAC command of a device that woke, and listens for a frame
    enum int not_offered = int.min;
    enum ushort leader_anycast = 0xFC00;
    enum size_t mle_unsecured = 140;    // the longest MLE datagram sure to fit one frame, which is all that goes unsecured
    enum size_t max_children = 32;
    enum uint routable_context = 1;     // what stands for this network's own routable prefix in compressed headers
    enum ubyte leader_weight = 64;
    enum ubyte no_router = 63;
    enum uint counters_kept = 0x10000;      // at a time, to spare the flash
    enum uint counters_end = uint.max - 2 * counters_kept;

    struct Peer
    {
        EUI64 address;
        ulong mac_next;             // key sequence and frame counter: the least it may use next
        ulong mle_next;
        uint sequence;
        ushort rloc16;
        byte rssi;
        ubyte challenge_length;     // none until a router answers, nor once a child has
        ubyte[8] challenge;
    }

    struct Child
    {
        Peer peer;
        MonoTime heard;
        uint timeout;               // seconds
        bool joined;
        bool sleeps;                // so what it is sent waits until it asks
        bool asked;
        bool pending;               // the radio tells it that something waits
        bool outdated;              // it has not been told how the network data changed, and hears no advertisements
        bool registers;             // its addresses, the mesh-local one first, and leaves the rest to its parent
        ubyte address_count;
        ubyte[16][6] addresses;     // link-local, by its short address, then those it registers or answers for
    }

    // What is kept of a network over a reboot. Others go on where they were when they hear the same address again, but take
    // nothing from it with a frame counter that they have seen, which would also expose what it protects.
    struct Identity
    {
        EUI64 address;
        uint counters;              // it uses none from here on
        uint sequence;
        uint partition;             // that it led last,
        uint router;                // and as which router
    }

    // a datagram on its way out
    struct Outgoing
    {
        ubyte tag;
        ushort hop;                 // the short address it goes to next, kept so that it is looked up once
        ushort number;              // which its fragments carry
        size_t sent;
    }

    struct Message
    {
    nothrow @nogc:
        ubyte[400] bytes = void;
        size_t length;
        bool overflow;

        this(MleCommand command)
        {
            length = MleField.tlvs;
            bytes[MleField.command] = command;
        }

        void put(MleTlv type, scope const(ubyte)[] value...)
        {
            // a length of 255 would announce a longer one
            if (value.length > 254 || length + 2 + value.length > bytes.length - thread_mic_length)
                overflow = true;
            if (overflow)
                return;
            bytes[length++] = type;
            bytes[length++] = cast(ubyte)value.length;
            bytes[length .. length + value.length] = value[];
            length += value.length;
        }
    }

    ObjectRef!WpanInterface _radio;
    ObjectRef!Secret _secret;
    ObjectRef!BaseInterface _uplink;
    ObjectRef!IPv6Address[3] _addresses;    // link-local, mesh-local, then one to be reached at from beyond the mesh
    ObjectRef!IPv6Route _gateway;
    static if (advertises_route)
        ObjectRef!RAService _advertiser;    // tells the uplink's hosts of the way here
    static if (takes_services)
        SRPServer _registrar;               // of services on this network, which the uplink's hosts can then find
    PriorityPacketQueue _queue;
    LowpanReceiver _receiver;
    LowpanContexts _contexts;
    Peer _parent;
    Array!Child _children;                  // each at its child ID, less one
    Outgoing[8] _held;                      // those that wait while the network is asked who has their destinations, or for a
                                            // child to wake
    Outgoing _current;
    Outgoing* _out;                         // the one of those that the radio has a frame of
    Array!ubyte _dataset;                   // but for its timestamp, or empty where only the key is known
    Array!ubyte _network_data;              // that a leader gives out
    ubyte[8] _timestamp;
    EUI64 _address;
    ubyte[8] _mesh_iid;
    ubyte[16] _network_key;
    ubyte[8] _routable;                     // the prefix this device gives out addresses in when it is the border router
    ubyte[32] _keys;
    ubyte[8] _challenge;
    uint _sequence;
    uint _mac_counter;
    uint _mle_counter;
    uint _counter_limit;                    // both stay below this,
    uint _counter_asked;                    // and may go up to this once that is stored
    uint _partition;
    size_t _resume;                         // where the frame that the radio has started
    ushort _rloc16 = wpan_no_short_address;
    ushort _former_rloc16;                  // whose entries in the network data this border router left before a restart
    ushort _number;                         // of the last fragmented datagram
    ushort _request;                        // the number of the last one made of another device
    ubyte _frame_number;
    ushort _telling;                        // the child that is being told of new network data, or 0
    ubyte _in_radio;
    ubyte _attempts;
    ubyte _misses;
    ubyte _route_sequence;
    ubyte _data_version;
    ubyte _leader_id;                       // the number of the router that leads
    Phase _phase;
    bool _subscribed;
    bool _exit;                             // the uplink takes what leaves the network
    bool _serving;                          // as its border router
    bool _yields;                           // that to another, which gives out addresses already
    ushort _srp_port;                       // where it takes services too, or 0
    ushort _listed_srp_port;                // what the network data says of this border router: where it takes services,
    ubyte _listed;                          // and what it is the way to, or 0
    ubyte _router = no_router;              // which it was when it led last
    bool _pumping;
    bool _asked;                            // some child has
    bool _holding;                          // until the radio knows that nothing is held
    bool _expiring;                         // a timer is set for unfinished datagrams

    // always false in a build that can't lead, so the compiler leaves out what only a leader does
    bool leads() const pure
        => can_lead && _phase == Phase.leader;

    void radio_state_change(ActiveObject, StateSignal signal)
    {
        // a network outlives a restart of its leader's radio
        if (leads && signal != StateSignal.destroyed)
        {
            set_link(carrier);
            foreach (ref c; _children[])
                c.pending = false;
            show_waiting();
        }
        else if (signal == StateSignal.offline || signal == StateSignal.destroyed)
        {
            if (_phase == Phase.leaving)
                detach();
            else
                restart();
        }
    }

    // The network goes on without its uplink, and its devices ask for what changed when they see a new version.
    void uplink_state_change(ActiveObject, StateSignal signal)
    {
        bool up = signal != StateSignal.destroyed && _uplink.link_up;
        if (up == _exit)
            return;
        _exit = up;
        if (_phase == Phase.attached && !publish())
            arm(5.seconds);
        if (!leads)
            return;
        _network_data[0 .. 22] = thread_network_data(_contexts.prefix[routable_context], routable_context, _rloc16, up);
        ++_data_version;
        advertise();
        foreach (ref c; _children[])
            c.outdated = true;
        show_waiting();
    }

    // The secret is the network key alone, or the active dataset, which also places the network.
    bool read_secret()
    {
        ubyte[254] bytes = void;
        ptrdiff_t length = hex_decode(_secret.plaintext, bytes[]);
        _dataset.clear();
        if (length == _network_key.length)
        {
            _network_key = bytes[0 .. 16];
            return true;
        }
        if (length < 0)
            return false;
        const(ubyte)[] dataset = bytes[0 .. length];
        const(ubyte)[] key = mle_find(dataset, DatasetTlv.network_key), channel = mle_find(dataset, DatasetTlv.channel);
        const(ubyte)[] pan_id = mle_find(dataset, DatasetTlv.pan_id), timestamp = mle_find(dataset, DatasetTlv.active_timestamp);
        if (key.length != 16 || channel.length != 3 || pan_id.length != 2 || timestamp.length != 8 || mle_find(dataset, DatasetTlv.mesh_local_prefix).length != 8)
            return false;
        _network_key = key[0 .. 16];
        _timestamp = timestamp[0 .. 8];
        size_t at = timestamp.ptr - dataset.ptr;
        _dataset = dataset[0 .. at - 2];
        _dataset ~= dataset[at + 8 .. $];
        _radio.channel = channel[2];
        _radio.pan_id = pan_id[0 .. 2].bigEndianToNative!ushort;
        return true;
    }

    static IPv6NetworkAddress network_address(const(ubyte)[] prefix, ref const ubyte[8] iid)
    {
        IPv6NetworkAddress value;
        value.prefix_len = 64;
        foreach (w; 0 .. 4)
        {
            value.addr.s[w] = prefix[w * 2 .. w * 2 + 2][0 .. 2].bigEndianToNative!ushort;
            value.addr.s[4 + w] = iid[w * 2 .. w * 2 + 2][0 .. 2].bigEndianToNative!ushort;
        }
        return value;
    }

    void set_address(size_t i, const(ubyte)[] prefix, ref const ubyte[8] iid)
    {
        IPv6NetworkAddress value = network_address(prefix, iid);
        if (IPv6Address address = _addresses[i].get)
        {
            address.address = value;
            return;
        }
        _addresses[i] = Collection!IPv6Address().create(Collection!IPv6Address().generate_name(name[]), ObjectFlags.dynamic,
                                                        NamedArgument("address", value), NamedArgument("interface", cast(BaseInterface)this));
    }

    void set_rloc16(ushort value)
    {
        if (_rloc16 == value)
            return;
        _rloc16 = value;
        mark_set!(typeof(this), "rloc16")();
        if (_radio)
            _radio.short_address = value;
    }

    void set_sequence(uint sequence)
    {
        if (sequence == _sequence)
            return;
        _sequence = sequence;
        _keys = thread_keys(_network_key, sequence);
        save();
    }

    bool recall()
    {
        Array!ubyte kept = lookup_secret_material(_mesh_iid[]);
        if (kept.length != Identity.sizeof)
            return false;
        Identity id = void;
        (cast(ubyte*)&id)[0 .. Identity.sizeof] = kept[];
        if (id.counters > counters_end)
            return false;
        _address = id.address;
        _mac_counter = _mle_counter = _counter_limit = id.counters;
        _sequence = id.sequence;
        _partition = id.partition;
        _router = cast(ubyte)id.router;
        return true;
    }

    void save()
    {
        if (!node_id() || !secret_store_loaded())
        {
            _counter_limit = _counter_asked = uint.max;
            return;
        }
        _counter_asked = min(max(_mac_counter, _mle_counter), uint.max - counters_kept) + counters_kept;
        Identity id = Identity(_address, _counter_asked, _sequence, _partition, _router);
        store_secret_material(_mesh_iid[], (cast(const(ubyte)*)&id)[0 .. Identity.sizeof]);
    }

    // Starts afresh, as a device that the network has not met.
    bool renew()
    {
        ubyte[16] random = void;
        if (crypto_random_bytes(random[]).failed)
            return false;
        _address.b = random[0 .. 8];
        _address.b[0] = _address.b[0] & 0xFC | 0x02;
        if (!node_id())
            _mesh_iid = random[8 .. 16];
        _mac_counter = _mle_counter = _sequence = _partition = 0;
        _router = no_router;
        save();
        _counter_limit = _counter_asked;        // nothing less was ever stored for this address
        return true;
    }

    bool may_use(uint counter)
    {
        if (counter >= _counter_limit && secret_store_status() == CompletionStatus.complete)
            _counter_limit = _counter_asked;
        return counter < _counter_limit;
    }

    // It has to go on as another device, before a counter comes round again or is used that it might use after a reboot.
    bool spent()
    {
        uint next = max(_mac_counter, _mle_counter);
        return next > counters_end || !may_use(next) && secret_store_status() == CompletionStatus.error;
    }

    ref const(ubyte[32]) keys_for(uint sequence, return ref ubyte[32] other) const
    {
        if (sequence == _sequence)
            return _keys;
        other = thread_keys(_network_key, sequence);
        return other;
    }

    void arm(Duration after)
    {
        cancel(&on_timer);
        schedule(getTime() + after, &on_timer);
    }

    // a unittest has no loop: it calls the timers by hand
    void schedule(MonoTime when, TimerHandler handler)
    {
        version (unittest)
            if (!g_app)
                return;
        g_app.schedule(when, handler);
    }

    void cancel(TimerHandler handler)
    {
        version (unittest)
            if (!g_app)
                return;
        g_app.cancel(handler);
    }

    void on_timer(MonoTime)
    {
        if (_phase != Phase.leaving)
        {
            if (spent())
                return restart();
            if (!may_use(max(_mac_counter, _mle_counter) + counters_kept / 2))
                save();
        }
        if (leads)
            advertise();
        else if (_phase == Phase.attached)
            check_parent();
        else if (_phase == Phase.leaving)
        {
            if (++_misses > 3)
            {
                log.warning("the leader did not confirm, and may still list this border router");
                return detach();
            }
            --_request;     // the same one again
            publish();
            arm(500.msecs);
        }
        else if (_phase == Phase.seeking && _parent.challenge_length)
            join();
        else
            seek();
    }

    // Asks for a router, less often each time nobody answers.
    void seek()
    {
        leave();
        // a sender told of its lost datagram may have stopped this interface
        if (!_subscribed || can_lead && _attempts >= 3 && _dataset.length && form())
            return;
        arm((1 << _attempts).seconds);
        if (crypto_random_bytes(_challenge[]).succeeded)
        {
            auto m = Message(MleCommand.parent_request);
            m.put(MleTlv.mode, device_mode);
            m.put(MleTlv.challenge, _challenge[]);
            // routers first, then the end devices that could become one
            m.put(MleTlv.scan_mask, _attempts ? 0xC0 : 0x80);
            m.put(MleTlv.version_, 0, 2);
            if (send_mle(m, FrameControl.mle_broadcast, broadcast))
                _phase = Phase.seeking;
        }
        if (_attempts < 6)
            ++_attempts;
    }

    void leave()
    {
        _phase = Phase.idle;
        _parent = Peer.init;
        halt();
        set_rloc16(wpan_no_short_address);
    }

    void detach()
    {
        cancel(&on_timer);
        _radio.unsubscribe(&radio_state_change);
        _radio.unsubscribe(&radio_packet);
        leave();
    }

    // Carries nothing more for others.
    void halt()
    {
        static if (can_lead)
        {
            foreach (ref c; _children[])
                release(c);
            _children.clear();
            cancel(&drop_held);
            _held = Outgoing.init;
        }
        stop_serving();
        _receiver.reset();
        cancel(&expire_fragments);
        _expiring = false;
        // down first: a sender told that its datagram is lost may offer another
        set_link(false);
        _queue.abort_all();
    }

    void join()
    {
        _phase = Phase.joining;
        set_sequence(_parent.sequence);
        auto m = Message(MleCommand.child_id_request);
        put_child(m, _parent.challenge[0 .. _parent.challenge_length]);
        m.put(MleTlv.version_, 0, 2);
        m.put(MleTlv.tlv_request, MleTlv.address16, MleTlv.network_data);
        arm(2.seconds);
        send_mle(m, FrameControl.mle, _parent.address);
    }

    // Tells the parent this child is still here, and gives up on one that does not answer.
    void check_parent()
    {
        if (++_misses > 3)
        {
            log.info("parent stopped answering");
            _attempts = 0;
            return seek();
        }
        auto m = Message(MleCommand.child_update_request);
        put_child(m, null);
        m.put(MleTlv.source_address, _rloc16.nativeToBigEndian);
        arm(2.seconds);
        send_mle(m, FrameControl.mle, _parent.address);
    }

    // what a parent keeps of a child, and the answer to its challenge
    void put_child(ref Message m, const(ubyte)[] challenge)
    {
        put_response(m, challenge);
        m.put(MleTlv.mode, device_mode);
        m.put(MleTlv.timeout, child_timeout.nativeToBigEndian);
        ubyte[26] registered = void;
        registered[0] = 0x80;       // compressed with context 0, the mesh-local prefix
        registered[1 .. 9] = _mesh_iid[];
        size_t length = 9;
        if (IPv6Address address = _addresses[2].get)
        {
            registered[9] = 0;      // in full
            foreach (w; 0 .. 8)
                registered[10 + w * 2 .. 12 + w * 2] = address.address.addr.s[w].nativeToBigEndian;
            length = 26;
        }
        m.put(MleTlv.address_registration, registered[0 .. length]);
    }

    void put_response(ref Message m, const(ubyte)[] challenge)
    {
        if (!challenge)
            return;
        m.put(MleTlv.response, challenge);
        m.put(MleTlv.link_frame_counter, _mac_counter.nativeToBigEndian);
        m.put(MleTlv.mle_frame_counter, _mle_counter.nativeToBigEndian);
    }

    enum EUI64 broadcast = EUI64(0xFF, 0xFF, 0, 0, 0, 0, 0, 0);

    // Starts a network from the dataset, with this device as its leader and only router.
    bool form()
    {
        ubyte[5] random = void;
        if (crypto_random_bytes(random[]).failed)
            return false;
        // A device that lost its leader moves to a greater partition as soon as it hears one, and to a lesser one only after
        // minutes. So go above any heard of, and leave room to do so again. Nothing is above the greatest: start over.
        // One that was a child here only sees that it no longer is by the leader being another router than before.
        uint chosen = random[0 .. 4].bigEndianToNative!uint, above = min(uint.max - _partition, 0x10000);
        _partition = _partition && above ? _partition + 1 + chosen % above : chosen >> 1;
        _phase = Phase.leader;
        uint router = random[4] % 62;
        _router = cast(ubyte)(router + (router >= _router));
        save();
        ushort rloc16 = cast(ushort)(_router << 10);
        const(ubyte)[] mesh_local = mle_find(_dataset[], DatasetTlv.mesh_local_prefix);
        _contexts.prefix[0] = mesh_local[0 .. 8];
        _network_data.clear();
        if (_uplink)
        {
            serve_uplink();
            _network_data = thread_network_data(_routable, routable_context, rloc16, _exit)[];
            if (_srp_port)
                _network_data ~= srp_service(rloc16)[];
        }
        enter(rloc16, mesh_local, _network_data[]);
        log.info("leading a new network");
        advertise();
        return true;
    }

    // Tells the uplink's hosts of the way here, and takes services to advertise to them.
    void serve_uplink()
    {
        static immutable ubyte[8] none = 0;
        _serving = true;
        advertise_route(network_address(_routable, none));
        static if (takes_services)
            _srp_port = _registrar.open(this, _uplink, _routable);
    }

    void stop_serving()
    {
        if (!_serving)
            return;
        _serving = false;
        _srp_port = 0;
        advertise_route(IPv6NetworkAddress());
        static if (takes_services)
            _registrar.close();
    }

    ubyte[27] srp_service(ushort rloc16) const
    {
        static if (takes_services)
        {
            ubyte[16] address = void;
            address[0 .. 8] = _contexts.prefix[0];
            address[8 .. 16] = _mesh_iid;
            return thread_srp_service(rloc16, address, _srp_port);
        }
        else
            assert(false);
    }

    // Where another device leads, it is the one to tell the network of this border router, or that it no longer is one. Returns
    // whether it has.
    bool publish()
    {
        bool serves = _uplink && _exit && !_yields;
        if (!serves)
            stop_serving();
        else if (!_serving)
            serve_uplink();
        // the leader picks what stands for the prefix, so the service goes in place of that
        ubyte[51] data = void;
        data[0] = TmfTlv.rloc16;
        data[1] = 2;
        data[2 .. 4] = _former_rloc16.nativeToBigEndian;
        data[4] = TmfTlv.network_data;
        data[5] = 0;
        data[22] = 0;
        if (serves)
        {
            data[6 .. 28] = thread_network_data(_routable, 0, _rloc16, true);
            data[7] -= 4;
            data[5] = 18;
        }
        if (_srp_port)
        {
            data[24 .. 51] = srp_service(_rloc16);
            data[5] += 27;
        }
        bool moved = _former_rloc16 != wpan_no_short_address;
        if (_listed == data[22] && _listed_srp_port == _srp_port && !moved && _phase != Phase.leaving)
            return true;
        ubyte[16] leader = void;
        leader[0 .. 8] = _contexts.prefix[0];
        leader[8 .. 14] = short_iid;
        leader[14 .. 16] = leader_anycast.nativeToBigEndian;
        ubyte[2] token = (++_request).nativeToBigEndian;
        send_tmf(TmfMessage(CoapType.confirmable, CoapCode.post, _request, token[], "sd", data[moved ? 0 : 4 .. 6 + data[5]]), leader, tmf_port);
        return false;
    }

    // Tells the network that its leader is still here, and gives up on children that have gone quiet.
    void advertise()
    {
        MonoTime now = getTime();
        foreach (ref c; _children[])
        {
            if (c.peer.address.ul && now - c.heard > c.timeout.seconds)
                release(c);
        }
        resolve();
        ++_route_sequence;
        auto m = Message(MleCommand.advertisement);
        put_leader(m);
        put_route(m);
        arm(10.seconds);
        send_mle(m, FrameControl.mle_broadcast, broadcast);
    }

    void put_leader(ref Message m)
    {
        m.put(MleTlv.source_address, _rloc16.nativeToBigEndian);
        ubyte[8] data = 0;
        data[0 .. 4] = _partition.nativeToBigEndian;
        data[4] = leader_weight;
        data[5 .. 7] = _data_version;
        data[7] = _rloc16 >> 10;
        m.put(MleTlv.leader_data, data[]);
    }

    void put_route(ref Message m)
    {
        ubyte[10] route = 0;
        route[0] = _route_sequence;
        route[1 + (_rloc16 >> 13)] = 0x80 >> (_rloc16 >> 10 & 7);
        route[9] = 1;               // the cost of reaching itself
        m.put(MleTlv.route, route[]);
    }

    void put_requested(ref Message m, ref const Child child, const(ubyte)[] types)
    {
        static immutable ubyte[3] known = [MleTlv.address16, MleTlv.network_data, MleTlv.route];
        foreach (type; known)
        {
            if (!types.contains(type))
                continue;
            if (type == MleTlv.address16)
                m.put(MleTlv.address16, child.peer.rloc16.nativeToBigEndian);
            else if (type == MleTlv.network_data)
                m.put(MleTlv.network_data, _network_data[]);
            else
                put_route(m);
        }
    }

    // null when there is no room for another
    Child* child_at(ref const EUI64 address)
    {
        size_t free = _children.length;
        foreach (i, ref c; _children[])
        {
            if (c.peer.address == address)
                return &c;
            if (!c.peer.address.ul)
                free = i;
        }
        if (free == max_children)
            return null;
        if (free == _children.length)
            _children.push_back();
        Child* c = &_children[free];
        c.peer.address = address;
        c.peer.rloc16 = cast(ushort)(_rloc16 + 1 + free);
        c.timeout = 10;
        return c;
    }

    void register(ref Child child, const(ubyte)[] tlvs)
    {
        const(ubyte)[] timeout = mle_find(tlvs, MleTlv.timeout), entries = mle_find(tlvs, MleTlv.address_registration);
        if (timeout.length == 4)
            child.timeout = timeout[0 .. 4].bigEndianToNative!uint;
        if (entries)
        {
            child.address_count = 2;
            child.registers = true;
        }
        while (entries.length && child.address_count < child.addresses.length)
        {
            size_t length = entries[0] & 0x80 ? 9 : 17, context = entries[0] & 0x0F;
            if (entries.length < length)
                break;
            ubyte[16] address = void;
            if (length == 17)
                address = entries[1 .. 17];
            else
            {
                address[0 .. 8] = _contexts.prefix[context];
                address[8 .. 16] = entries[1 .. 9];
            }
            if (length == 17 || _contexts.valid >> context & 1)
            {
                forget(address);
                child.addresses[child.address_count++] = address;
            }
            entries = entries[length .. $];
        }
        resolve();
    }

    // Answers what children, and devices that may become children, send to the leader.
    void serve(ref const EUI64 sender, Child* child, MleCommand command, const(ubyte)[] tlvs, ulong stamp, byte rssi)
    {
        const(ubyte)[] challenge = mle_find(tlvs, MleTlv.challenge), mode = mle_find(tlvs, MleTlv.mode);
        const(ubyte)[] requested = mle_find(tlvs, MleTlv.tlv_request);
        if (challenge.length > 8)
            return;
        bool joined = child && child.joined;
        auto m = Message(MleCommand.child_update_response);
        put_leader(m);
        if (command == MleCommand.advertisement)
        {
            // two networks that formed apart become one: every device picks the same leader to give way
            const(ubyte)[] leader = mle_find(tlvs, MleTlv.leader_data), route = mle_find(tlvs, MleTlv.route);
            if (leader.length != 8)
                return;
            uint partition = leader[0 .. 4].bigEndianToNative!uint;
            if (partition != _partition && (leader[4] > leader_weight || leader[4] == leader_weight && (route.length > 10 || partition > _partition)))
            {
                _attempts = 0;
                seek();
            }
            return;
        }
        else if (command == MleCommand.parent_request)
        {
            const(ubyte)[] mask = mle_find(tlvs, MleTlv.scan_mask);
            if (!challenge || mask.length != 1 || !(mask[0] & 0x80))
                return;
            child = child_at(sender);
            if (!child || crypto_random_bytes(child.peer.challenge[]).failed)
                return;
            child.peer.challenge_length = 8;
            child.sleeps = false;       // not until it has joined
            child.peer.mle_next = stamp + 1;
            child.heard = getTime();
            m.bytes[MleField.command] = MleCommand.parent_response;
            put_response(m, challenge);
            m.put(MleTlv.challenge, child.peer.challenge[]);
            m.put(MleTlv.link_margin, cast(ubyte)(rssi > -95 ? rssi + 95 : 0));
            m.put(MleTlv.connectivity, 0, 0, 0, 0, 0, _route_sequence, 1);
            m.put(MleTlv.version_, 0, 2);
        }
        else if (command == MleCommand.child_id_request)
        {
            const(ubyte)[] counter = mle_find(tlvs, MleTlv.link_frame_counter);
            if (!child || !child.peer.challenge_length || mle_find(tlvs, MleTlv.response) != child.peer.challenge[] || counter.length != 4)
                return;
            child.peer.challenge_length = 0;
            child.peer.mac_next = stamp >> 32 << 32 | counter[0 .. 4].bigEndianToNative!uint;
            child.joined = true;
            child.outdated = false;
            child.sleeps = mode.length == 1 && !(mode[0] & 0x08);
            child.address_count = 2;
            child.addresses[0][0 .. 8] = link_local;
            lowpan_link_iid(child.addresses[0][8 .. 16], sender.b[]);
            child.addresses[1][0 .. 8] = _contexts.prefix[0];
            child.addresses[1][8 .. 14] = short_iid;
            child.addresses[1][14 .. 16] = child.peer.rloc16.nativeToBigEndian;
            register(*child, tlvs);
            m.bytes[MleField.command] = MleCommand.child_id_response;
            put_requested(m, *child, requested);
            m.put(MleTlv.active_timestamp, _timestamp[]);
            if (mle_find(tlvs, MleTlv.active_timestamp) != _timestamp[])
                m.put(MleTlv.active_dataset, _dataset[]);
        }
        else if (command == MleCommand.child_update_request)
        {
            put_response(m, challenge);
            if (joined)
            {
                register(*child, tlvs);
                put_requested(m, *child, requested);
                if (mode.length == 1)
                {
                    child.sleeps = !(mode[0] & 0x08);
                    m.put(MleTlv.mode, mode);
                }
                m.put(MleTlv.timeout, child.timeout.nativeToBigEndian);
                if (const(ubyte)[] registered = mle_find(tlvs, MleTlv.address_registration))
                    m.put(MleTlv.address_registration, registered);
            }
            else
                m.put(MleTlv.status, 1);    // not a child of this parent
        }
        else if (command == MleCommand.data_request && joined)
        {
            m.bytes[MleField.command] = MleCommand.data_response;
            put_requested(m, *child, requested);
        }
        else
            return;
        if (child)
            show_waiting(*child);
        send_mle(m, FrameControl.mle, sender);
    }

    // Gives a route to the hosts of the uplink, or takes it back.
    void advertise_route(IPv6NetworkAddress route)
    {
        static if (advertises_route)
        {
            if (route.prefix_len)
            {
                foreach (service; Collection!RAService().values)
                {
                    if (service.iface is _uplink)
                        _advertiser = service;
                }
                if (!_advertiser)
                    _advertiser = Collection!RAService().create(Collection!RAService().generate_name(name[]), ObjectFlags.dynamic,
                                                                NamedArgument("interface", _uplink.get), NamedArgument("router-lifetime", Duration.zero));
            }
            if (RAService service = _advertiser.get)
            {
                service.set_route(route);
                if (route.prefix_len)
                    return;
                _advertiser = null;
                if (service.flags & ObjectFlags.dynamic)
                    service.destroy();
            }
        }
    }

    Child* find_child(ref const EUI64 address)
    {
        foreach (ref c; _children[])
        {
            if (c.peer.address.ul && c.peer.address == address)
                return &c;
        }
        return null;
    }

    inout(Child)* find_child(ushort rloc16) inout
    {
        size_t i = rloc16 - _rloc16 - 1;
        return i < _children.length && _children[i].peer.address.ul ? &_children[i] : null;
    }

    void release(ref Child child)
    {
        child.sleeps = false;
        show_waiting(child);
        child = Child.init;
    }

    // Keeps a datagram until its destination wakes, or asks the network who has one that no child has registered. Returns
    // false if it can't wait for that.
    bool hold(ref const Outgoing o)
    {
        const(ubyte)[] target = destination(_queue.find_in_flight(o.tag).packet);
        bool asleep = sleeps(o.hop);
        if (!asleep && (!is_ours(target) || target[8 .. 14] == short_iid[]))
            return false;
        Outgoing* free;
        bool asked;
        size_t waiting;
        foreach (ref held; _held)
        {
            if (!held.tag)
            {
                if (!free && &held !is _out)
                    free = &held;
            }
            else if (held.hop != o.hop)
                continue;
            else if (asleep)
                ++waiting;
            else if (destination(_queue.find_in_flight(held.tag).packet) == target)
                asked = true;
        }
        if (!free || waiting >= max_held_asleep)
            return false;
        *free = o;
        schedule_drop();
        if (!asleep && !asked)
        {
            ubyte[18] query = void;
            query[0] = TmfTlv.target;
            query[1] = 16;
            query[2 .. 18] = target[];
            static immutable ubyte[16] realm_routers = [0xFF, 0x03, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2];
            send_tmf(TmfMessage(CoapType.non_confirmable, CoapCode.post, ++_request, null, "aq", query[]), realm_routers, tmf_port);
        }
        return true;
    }

    static const(ubyte)[] destination(const(Packet)* datagram)
        => (cast(const(ubyte)[])datagram.data)[24 .. 40];

    bool is_leader(const(ubyte)[] address) const
    {
        if (address[0 .. 8] != _contexts.prefix[0] || address[8 .. 14] != short_iid)
            return false;
        ushort place = address[14 .. 16][0 .. 2].bigEndianToNative!ushort;
        return place == leader_anycast || place == _leader_id << 10;
    }

    // whether an address is in a prefix whose devices are all on this mesh
    bool is_ours(const(ubyte)[] address) const
    {
        foreach (i, ref prefix; _contexts.prefix)
        {
            if (_contexts.valid >> i & 1 && address[0 .. 8] == prefix)
                return true;
        }
        return false;
    }

    bool sleeps(ushort rloc16) const
    {
        const(Child)* child = can_lead ? find_child(rloc16) : null;
        return child && child.sleeps;
    }

    // what a child that has woken gets next, or gets after another: the rest of what it has a part of, or the oldest
    Outgoing* waiting_for(ref const Child child, const(Outgoing)* after = null)
    {
        Outgoing* first;
        MonoTime since;
        foreach (ref held; _held)
        {
            if (!held.tag || &held is after || held.hop != child.peer.rloc16)
                continue;
            if (held.sent)
                return &held;
            MonoTime time = _queue.find_in_flight(held.tag).dispatch_time;
            if (!first || time < since)
            {
                first = &held;
                since = time;
            }
        }
        return first;
    }

    void show_waiting()
    {
        foreach (ref c; _children[])
            show_waiting(c);
    }

    void show_waiting(ref Child child)
    {
        bool waits = child.sleeps && (child.outdated || waiting_for(child));
        if (waits == child.pending)
            return;
        // it asks by its extended address until it has learnt the other
        EUI64 rloc16;
        rloc16.ul = child.peer.rloc16;
        bool shown = _radio.set_frame_pending(child.peer.address, WpanAddressMode.extended, waits);
        if (_radio.set_frame_pending(rloc16, WpanAddressMode.short_, waits) && shown)
            child.pending = waits;
    }

    // when a datagram has waited long enough for its destination, or for its sender
    MonoTime held_until(ref const Outgoing held, out MessageState state) const
    {
        const(QueuedFrame)* datagram = _queue.find_in_flight(held.tag);
        MonoTime due = datagram.dispatch_time + (sleeps(held.hop) ? sleep_timeout : lookup_timeout);
        state = MessageState.timeout;
        if (datagram.deadline_after)
        {
            MonoTime deadline = datagram.packet.creation_time + datagram.deadline_after.msecs;
            if (deadline < due)
            {
                due = deadline;
                state = MessageState.expired;
            }
        }
        return due;
    }

    void drop_held(MonoTime now)
    {
        foreach (ref held; _held)
        {
            ubyte tag = held.tag;
            MessageState state;
            if (!tag || held_until(held, state) > now)
                continue;
            held.tag = 0;
            add_tx_drop();
            _queue.complete(tag, state);
        }
        schedule_drop();
    }

    void schedule_drop()
    {
        MonoTime next;
        foreach (ref held; _held)
        {
            if (!held.tag)
                continue;
            MessageState state;
            MonoTime due = held_until(held, state);
            if (!next || due < next)
                next = due;
        }
        show_waiting();
        _holding = !!next;
        cancel(&drop_held);
        if (next)
            schedule(next, &drop_held);
    }

    // A child answered for an address: it is that child's alone now, and what waited for it goes.
    void learn(ref Child child, const(ubyte)[] target)
    {
        forget(target);
        if (child.address_count == child.addresses.length)
            --child.address_count;
        child.addresses[child.address_count++] = target[0 .. 16];
        resolve();
        send_next();
    }

    // An address goes to the last child that claims it: one that restarted comes back as another child.
    void forget(const(ubyte)[] address)
    {
        foreach (ref c; _children[])
        {
            foreach (i; 2 .. c.address_count)
            {
                if (c.addresses[i] == address)
                {
                    c.addresses[i] = c.addresses[--c.address_count];
                    break;
                }
            }
        }
    }

    void send_tmf(ref const TmfMessage message, ref const ubyte[16] to, ushort port)
    {
        enum size_t text = 48;
        ubyte[text + max_tmf_header + 48] d = void;
        d[0 .. 8] = 0;
        d[0] = 0x60;
        d[6] = 17;
        d[7] = 64;
        d[8 .. 16] = _contexts.prefix[0];
        d[16 .. 22] = short_iid;
        d[22 .. 24] = _rloc16.nativeToBigEndian;
        d[24 .. 40] = to[];
        d[40 .. 42] = tmf_port.nativeToBigEndian;
        d[42 .. 44] = port.nativeToBigEndian;
        size_t length = text + tmf_header(message, d[text .. text + max_tmf_header]);
        d[length .. length + message.payload.length] = message.payload[];
        length += message.payload.length;
        d[4 .. 6] = nativeToBigEndian(cast(ushort)(length - 40));
        d[44 .. 46] = d[4 .. 6];
        complete_checksum(d[0 .. length], EtherType.ip6);
        if (_subscribed)
        {
            send_datagram(d[0 .. length]);
            return;
        }
        // the last word, for which the queue has no time
        EUI64 parent;
        parent.ul = _parent.rloc16;
        Outgoing o;
        send_frame(d[0 .. length], o, FrameControl.data, parent, PCP.nc, &mle_sent);
    }

    bool send_datagram(const(ubyte)[] bytes, PCP pcp = PCP.be)
    {
        Packet* p = alloc_packet!LowpanFrame(bytes);
        if (!p)
            return false;
        p.hdr!LowpanFrame = LowpanFrame.init;
        p.pcp = pcp;
        return transmit(p, null, null) >= 0;
    }

    // Takes a request of the network's own, and returns whether it was one.
    bool take_tmf(ubyte[] d)
    {
        // it goes on without the options, which steered it here
        if (d[6] == 0 && d.length >= 56 && d[40] == 17 && d[41] == 0)
        {
            if (d[50 .. 52] != tmf_port.nativeToBigEndian)
                return false;
            ubyte[40] header = d[0 .. 40];
            d = d[8 .. $];
            d[0 .. 40] = header[];
            d[4 .. 6] = nativeToBigEndian(cast(ushort)(d.length - 40));
            d[6] = 17;
        }
        if (d[6] != 17 || d.length < 48 || d[42 .. 44] != tmf_port.nativeToBigEndian)
            return false;
        TmfMessage request;
        if (!is_whole(d) || !tmf_parse(d[48 .. $], request))
            return true;
        // it may come after a bare acknowledgement, and as a message with a number of its own
        if (_phase == Phase.leaving && request.code == CoapCode.changed && request.token == _request.nativeToBigEndian && is_leader(d[8 .. 24]))
        {
            detach();
            return true;
        }
        if (request.code != CoapCode.post)
            return true;
        if (!leads)
            return false;
        ubyte[16] from = d[8 .. 24];
        const(ubyte)[] target = mle_find(request.payload, TmfTlv.target);
        const(ubyte)[] answer;
        if (request.resource == "aq" && target.length == 16)
        {
            const(ubyte)[] iid = mesh_iid_of(target);
            if (!iid)
                return true;
            ubyte[32] found = void;
            found[0] = TmfTlv.target;
            found[1] = 16;
            found[2 .. 18] = target[];
            found[18] = TmfTlv.rloc16;
            found[19] = 2;
            found[20 .. 22] = _rloc16.nativeToBigEndian;
            found[22] = TmfTlv.mesh_iid;
            found[23] = 8;
            found[24 .. 32] = iid[];
            send_tmf(TmfMessage(CoapType.confirmable, CoapCode.post, ++_request, null, "an", found[]), from, tmf_port);
            return true;
        }
        if (request.resource == "an" && target.length == 16)
        {
            const(ubyte)[] at = mle_find(request.payload, TmfTlv.rloc16);
            Child* child = at.length == 2 ? find_child(at[0 .. 2].bigEndianToNative!ushort) : null;
            if (child && child.joined)
                learn(*child, target);
        }
        else if (request.resource == "as")
        {
            // TODO: take routers into the network
            static immutable ubyte[3] refused = [TmfTlv.status, 1, 1];
            answer = refused[];
        }
        else
            return true;
        if (request.type == CoapType.confirmable)
            send_tmf(TmfMessage(CoapType.acknowledgement, CoapCode.changed, request.id, request.token, request.resource, answer), from, d[40 .. 42].bigEndianToNative!ushort);
        return true;
    }

    // the mesh-local IID of the device that an address belongs to, where this one speaks for it: itself, or a child that
    // registered it
    const(ubyte)[] mesh_iid_of(const(ubyte)[] target) const
    {
        if (is_ours(target) && target[8 .. 16] == _mesh_iid)
            return _mesh_iid[];
        const(Child)* child = find_child(next_hop(target));
        return child && child.registers ? child.addresses[2][8 .. 16] : null;
    }

    // of a UDP datagram without extension headers
    static bool is_whole(ubyte[] d)
    {
        ubyte[2] checksum = d[46 .. 48];
        complete_checksum(d, EtherType.ip6);
        return d[44 .. 46] == d[4 .. 6] && d[46 .. 48] == checksum[];
    }

    // Looks up again where datagrams that were looked up go, as the addresses of children have changed.
    void resolve()
    {
        resolve(_current);
        foreach (ref held; _held)
            resolve(held);
    }

    void resolve(ref Outgoing o)
    {
        if (const(QueuedFrame)* datagram = _queue.find_in_flight(o.tag))
            o.hop = next_hop(destination(datagram.packet));
    }

    // the short address of the neighbour that a datagram goes to next, or wpan_no_short_address
    ushort next_hop(const(ubyte)[] destination) const
    {
        if (!leads)
            return _parent.rloc16;
        if (destination[0] == 0xFF)
            return wpan_broadcast_short;
        foreach (ref c; _children[])
        {
            foreach (ref a; c.addresses[0 .. c.address_count])
            {
                if (a == destination)
                    return c.peer.rloc16;
            }
        }
        return wpan_no_short_address;
    }

    // Holds what is for a child that sleeps, unless there is someone to tell, done, how it went.
    bool send_mle(ref Message m, FrameControl control, ref const EUI64 to, MessageCallback done = null)
    {
        if (m.overflow || !may_use(_mle_counter))
            return false;
        ubyte[] d = m.bytes[0 .. m.length + thread_mic_length];
        d[0 .. MleField.control] = 0;
        d[0] = 0x60;
        d[4 .. 6] = nativeToBigEndian(cast(ushort)(d.length - MleField.udp));
        d[6] = 17;
        d[7] = 255;
        d[8 .. 10] = nativeToBigEndian(ushort(0xFE80));
        lowpan_link_iid(d[16 .. 24][0 .. 8], _address.b[]);
        if (control & FrameControl.extended_destination)
        {
            d[24 .. 26] = d[8 .. 10];
            lowpan_link_iid(d[32 .. 40][0 .. 8], to.b[]);
            if (d.length > mle_unsecured)
                control |= FrameControl.security;
        }
        else
        {
            d[24 .. 26] = nativeToBigEndian(ushort(0xFF02));     // all routers on the link, or all devices
            d[39] = d[MleField.command] == MleCommand.parent_request ? 2 : 1;
        }
        d[40 .. 42] = mle_port.nativeToBigEndian;
        d[42 .. 44] = mle_port.nativeToBigEndian;
        d[44 .. 46] = d[4 .. 6];
        d[MleField.control] = mle_control;
        d[MleField.counter .. MleField.sequence] = (_mle_counter++).nativeToLittleEndian;
        d[MleField.sequence .. MleField.key_index] = _sequence.nativeToBigEndian;
        d[MleField.key_index] = thread_key_index(_sequence);
        if (!mle_crypt(_keys[0 .. 16], _address.b, d, false))
            return false;
        complete_checksum(d, EtherType.ip6);
        const(Child)* child = find_child(to);
        if (!done && child && child.sleeps)
            return send_datagram(d, PCP.nc);
        Outgoing o;
        int result;
        do
            result = send_frame(d, o, control, to, PCP.nc, done ? done : &mle_sent);
        while (result >= 0 && o.sent < d.length);
        return result >= 0;
    }

    void mle_sent(int, MessageState)
    {
        --_in_radio;
    }

    // Sends one fragment at a time: each holds a page, and a small heap has none to spare for a whole datagram.
    // A send may finish or fail before it returns, so what follows it waits for this loop, not on the stack.
    void send_next()
    {
        if (_pumping)
            return;
        _pumping = true;
        while (!_out)
        {
            if (answer())
                continue;
            const(QueuedFrame)* datagram = _queue.find_in_flight(_current.tag);
            if (!datagram)
            {
                _current = next_datagram();
                if (!_current.tag)
                    break;
                datagram = _queue.find_in_flight(_current.tag);
            }
            EUI64 to;
            to.ul = _current.hop;
            FrameControl control = to.ul == wpan_broadcast_short ? FrameControl.data_broadcast : FrameControl.data;
            _out = &_current;
            if (must_wait(_current.hop) ||
                send_frame(cast(const(ubyte)[])datagram.packet.data, _current, control, to, datagram.pcp, &fragment_sent) == not_offered)
            {
                _out = null;
                datagram_sent(_current, MessageState.failed);
            }
        }
        _pumping = false;
    }

    // Sends one frame to a child that has woken and asked, before anything else: it does not listen for long. Returns false
    // when none has.
    bool answer()
    {
        if (!can_lead || !_asked)
            return false;
        drop_held(getTime());
        _asked = false;
        foreach (ref c; _children[])
        {
            if (!c.asked)
                continue;
            if (c.outdated && _telling)
            {
                _asked = true;      // after the one before it
                continue;
            }
            c.asked = false;
            _asked = true;
            Outgoing* waiting = waiting_for(c);
            if (c.outdated)
            {
                // it is not kept with the rest, which may run out of time or have no room for it
                c.outdated = false;
                _telling = c.peer.rloc16;
                auto m = Message(MleCommand.data_response);
                put_leader(m);
                m.put(MleTlv.network_data, _network_data[]);
                FrameControl control = FrameControl.mle;
                if (waiting)
                    control |= FrameControl.more;
                if (!send_mle(m, control, c.peer.address, &told))
                {
                    c.outdated = true;
                    _telling = 0;
                }
                return true;
            }
            if (!waiting)
                return true;
            const(ubyte)[] d = cast(const(ubyte)[])_queue.find_in_flight(waiting.tag).packet.data;
            EUI64 to;
            to.ul = c.peer.rloc16;
            FrameControl control = FrameControl.data;
            if (d[24] == 0xFE && d[6] == 17 && d[42 .. 44] == mle_port.nativeToBigEndian)
            {
                to = c.peer.address;
                control = d.length > mle_unsecured ? FrameControl.mle_secured : FrameControl.mle;
            }
            if (waiting_for(c, waiting))
                control |= FrameControl.more;
            _out = waiting;
            _resume = waiting.sent;
            if (send_frame(d, *waiting, control, to, PCP.nc, &fragment_sent) == not_offered)
                _out = null;
            return true;
        }
        return false;
    }

    void told(int, MessageState state)
    {
        --_in_radio;
        Child* child = find_child(_telling);
        _telling = 0;
        if (child && state != MessageState.complete)
            child.outdated = true;
        show_waiting();
        if (_asked)
            send_next();
    }

    // What goes next, or one without a tag. One whose address was found goes before those that have not been looked at.
    Outgoing next_datagram()
    {
        if (can_lead && _holding)
            drop_held(getTime());
        foreach (ref held; _held)
        {
            if (held.tag && !must_wait(held.hop))
            {
                auto o = Outgoing(held.tag, held.hop);
                held.tag = 0;
                return o;
            }
        }
        _queue.timeout_stale(getTime());
        while (const(QueuedFrame)* datagram = _queue.dequeue())
        {
            auto o = Outgoing(datagram.tag, next_hop(destination(datagram.packet)));
            if (!can_lead || !must_wait(o.hop) || !hold(o))
                return o;
        }
        return Outgoing.init;
    }

    bool must_wait(ushort hop) const
        => hop == wpan_no_short_address || sleeps(hop);

    void fragment_sent(int, MessageState state)
    {
        --_in_radio;
        Outgoing* o = _out;
        _out = null;
        // null when the datagram was aborted
        const(QueuedFrame)* datagram = _queue.find_in_flight(o.tag);
        if (o !is &_current && state != MessageState.complete)
            o.sent = _resume;       // for when it asks again
        else if (!datagram || state != MessageState.complete || o.sent == datagram.packet.length)
            datagram_sent(*o, state);
        send_next();
    }

    void datagram_sent(ref Outgoing o, MessageState state)
    {
        ubyte tag = o.tag;
        o = Outgoing.init;
        if (const(QueuedFrame)* datagram = _queue.find_in_flight(tag))
        {
            if (state == MessageState.complete)
                add_tx_frame(datagram.packet.length);
            else
                add_tx_drop();
            _queue.complete(tag, state);
        }
        // the parent did not acknowledge: see at once whether it is still there
        if (state == MessageState.delivery_failed && _phase == Phase.attached && _misses == 0)
            check_parent();
    }

    // Sends what the next frame holds of a datagram. Returns the radio's answer, or not_offered, for which alone
    // done is not told.
    int send_frame(const(ubyte)[] datagram, ref Outgoing o, FrameControl control, ref const EUI64 to, PCP pcp, MessageCallback done)
    {
        ubyte[max_frame] frame = void;
        ubyte[2] short_source = _rloc16.nativeToBigEndian, short_destination = (cast(ushort)to.ul).nativeToBigEndian;
        const(ubyte)[] source = control & FrameControl.extended_source ? _address.b[] : short_source;
        const(ubyte)[] destination = control & FrameControl.extended_destination ? to.b[] : short_destination;

        frame[2] = _frame_number++;
        frame[3 .. 5] = _radio.pan_id.nativeToLittleEndian;
        size_t start = 5;
        foreach_reverse (b; destination)
            frame[start++] = b;
        foreach_reverse (b; source)
            frame[start++] = b;
        size_t mic;
        if (control & FrameControl.security)
        {
            if (!may_use(_mac_counter))
                return not_offered;
            frame[start] = mac_control;
            frame[start + 1 .. start + 5] = _mac_counter.nativeToLittleEndian;
            frame[start + 5] = thread_key_index(_sequence);
            start += mac_security;
            mic = thread_mic_length;
        }

        if (o.sent == 0)
            o.number = ++_number;
        size_t next = o.sent;
        size_t length = lowpan_frame(datagram, next, frame[start .. $ - mic], source, destination, _contexts, o.number);
        if (!length)
            return not_offered;
        if (control & FrameControl.acknowledged && next < datagram.length)
            control |= FrameControl.more;
        frame[0 .. 2] = (cast(ushort)control).nativeToLittleEndian;
        const(ubyte)[] sealed = frame[0 .. start + length + mic];
        if (mic && !thread_crypt(_keys[16 .. 32], _address.b, _mac_counter++, frame[0 .. sealed.length], start, false))
            return not_offered;
        Packet* p = alloc_packet!WpanFrame(sealed);
        if (!p)
            return not_offered;
        p.hdr!WpanFrame = WpanFrame.init;
        p.hdr!WpanFrame.parse(sealed);
        p.pcp = pcp;
        o.sent = next;
        ++_in_radio;
        return _radio.forward(p, done);
    }

    void radio_packet(const(Packet)* packet, BaseInterface, PacketDirection, void*)
    {
        const(ubyte)[] frame = cast(const(ubyte)[])packet.data;
        WpanFrame h;
        size_t start = h.parse(frame);
        enum ushort information_elements = 0x0200;
        bool command = h.frame_type == WpanFrameType.command;
        if (!start || !command && h.frame_type != WpanFrameType.data || h.frame_control & information_elements || h.dst_pan != _radio.pan_id)
            return;
        bool short_source = h.src_mode == WpanAddressMode.short_, short_destination = h.dst_mode == WpanAddressMode.short_;
        if (short_destination ? h.dst.ul != wpan_broadcast_short && h.dst.ul != _rloc16 : h.dst != _address)
            return;
        ubyte[2] source_bytes = (cast(ushort)h.src.ul).nativeToBigEndian, destination_bytes = (cast(ushort)h.dst.ul).nativeToBigEndian;
        const(ubyte)[] source = short_source ? source_bytes[] : h.src.b[];
        const(ubyte)[] destination = short_destination ? destination_bytes[] : h.dst.b[];

        ubyte[max_frame] clear = void;
        const(ubyte)[] payload = frame[start .. $];
        bool secured = (h.frame_control & FrameControl.security) != 0, leading = leads;
        if (secured)
        {
            Child* child = !leading ? null : short_source ? find_child(cast(ushort)h.src.ul) : find_child(h.src);
            Peer* peer = child ? &child.peer : &_parent;
            if (leading ? !child : !_parent.challenge_length || (short_source ? h.src.ul != _parent.rloc16 : h.src != _parent.address))
                return;
            size_t text = start + mac_security + command;   // which command it is goes in the clear
            if (frame.length > clear.length || frame.length < text + thread_mic_length || frame[start] != mac_control)
                return;
            // the index holds the low bits of the sequence, which is taken to be the one nearest ours
            uint sequence = _sequence + (cast(byte)((frame[start + 5] - thread_key_index(_sequence)) << 1) >> 1);
            uint counter = frame[start + 1 .. start + 5][0 .. 4].littleEndianToNative!uint;
            ulong stamp = ulong(sequence) << 32 | counter;
            if (stamp < peer.mac_next)
                return;
            clear[0 .. frame.length] = frame[];
            ubyte[32] other = void;
            if (!thread_crypt(keys_for(sequence, other)[16 .. 32], peer.address.b, counter, clear[0 .. frame.length], text, true))
                return add_rx_drop();
            peer.mac_next = stamp + 1;
            if (child)
                child.heard = getTime();
            if (sequence > _sequence)
                set_sequence(sequence);
            if (command)
            {
                if (child && frame[text - 1] == data_request)
                {
                    child.asked = _asked = true;
                    send_next();
                }
                return;
            }
            payload = clear[text .. frame.length - thread_mic_length];

            // a frame from further off, in a mesh header (RFC 4944 5.2) between short addresses
            if (payload.length && (payload[0] & 0xF0) == 0xB0)
            {
                size_t at = (payload[0] & 0x0F) == 0x0F ? 2 : 1;
                if (payload.length < at + 4)
                    return;
                source = payload[at .. at + 2];
                destination = payload[at + 2 .. at + 4];
                if (destination[0 .. 2].bigEndianToNative!ushort != _rloc16)
                    return;
                payload = payload[at + 4 .. $];
            }
        }
        else if (command || payload.length && payload[0] & 0x80)
            return;     // only one frame's worth is taken unsecured

        Packet* datagram = _receiver.receive(payload, source, destination, _contexts);
        if (!datagram)
        {
            if (!_expiring)
                expire_fragments(MonoTime());
            return;
        }
        ubyte[] d = cast(ubyte[])datagram.payload;
        if (d.length >= MleField.suite && d[6] == 17 && d[42 .. 44] == mle_port.nativeToBigEndian)
        {
            if (!short_source)
                mle_input(d, h.src, packet.hdr!WpanFrame.rssi);
        }
        else if (secured && (link_up || _phase == Phase.leaving))
        {
            if (leading)
            {
                if (d[7] > 1 && d[24] == 0xFF && (d[25] & 0x0F) > 2)
                {
                    // multicast for more than this link goes to every child
                    // TODO: but not to those that sleep: each needs a copy that waits for it
                    --d[7];
                    send_datagram(d);
                }
                else if (d[24] < 0xFE && next_hop(d[24 .. 40]) != wpan_no_short_address)
                {
                    // from one child to another
                    if (d[7] > 1)
                    {
                        --d[7];
                        transmit(datagram, null, null);
                    }
                    else
                        packet_free(datagram);
                    return;
                }
            }
            if (take_tmf(d) || !link_up)
                return packet_free(datagram);
            datagram.hdr!LowpanFrame.secured = true;
            return incoming_packet(datagram);
        }
        packet_free(datagram);
    }

    void expire_fragments(MonoTime)
    {
        MonoTime next = _receiver.expire(getTime());
        _expiring = cast(bool)next;
        if (_expiring)
            schedule(next, &expire_fragments);
    }

    void mle_input(ubyte[] d, ref const EUI64 sender, byte rssi)
    {
        if (d.length < MleField.tlvs + thread_mic_length || d[7] != 255 || d[MleField.suite] != 0 || d[MleField.control] != mle_control || !is_whole(d))
            return;
        uint counter = d[MleField.counter .. MleField.sequence][0 .. 4].littleEndianToNative!uint;
        uint sequence = d[MleField.sequence .. MleField.key_index][0 .. 4].bigEndianToNative!uint;
        ulong stamp = ulong(sequence) << 32 | counter;
        bool seeking = _phase == Phase.seeking, leading = leads;
        Child* child = leading ? find_child(sender) : null;
        if (_phase < Phase.seeking || leading && child && stamp < child.peer.mle_next || !seeking && !leading && (sender != _parent.address || stamp < _parent.mle_next))
            return;
        ubyte[32] other = void;
        if (!mle_crypt(keys_for(sequence, other)[0 .. 16], sender.b, d, true))
            return;

        const(ubyte)[] tlvs = d[MleField.tlvs .. $ - thread_mic_length];
        MleCommand command = cast(MleCommand)d[MleField.command];
        if (leading)
        {
            if (child)
            {
                child.peer.mle_next = stamp + 1;
                child.heard = getTime();
                if (sequence > _sequence)
                    set_sequence(sequence);
            }
            return serve(sender, child, command, tlvs, stamp, rssi);
        }
        const(ubyte)[] source = mle_find(tlvs, MleTlv.source_address);
        const(ubyte)[] challenge = mle_find(tlvs, MleTlv.challenge);
        if (seeking)
        {
            const(ubyte)[] link_counter = mle_find(tlvs, MleTlv.link_frame_counter);
            if (command != MleCommand.parent_response || mle_find(tlvs, MleTlv.response) != _challenge[] || source.length != 2 ||
                link_counter.length != 4 || !challenge.length || challenge.length > _parent.challenge.length)
                return;
            const(ubyte)[] leader = mle_find(tlvs, MleTlv.leader_data);
            if (leader.length == 8)
                _partition = max(_partition, leader[0 .. 4].bigEndianToNative!uint);
            if (!_parent.challenge_length)
                arm(750.msecs);     // for the rest to answer
            else if (rssi <= _parent.rssi)
                return;
            _parent.address = sender;
            _parent.rloc16 = source[0 .. 2].bigEndianToNative!ushort;
            _parent.sequence = sequence;
            _parent.mac_next = ulong(sequence) << 32 | link_counter[0 .. 4].bigEndianToNative!uint;
            _parent.mle_next = stamp + 1;
            _parent.rssi = rssi;
            _parent.challenge[0 .. challenge.length] = challenge[];
            _parent.challenge_length = cast(ubyte)challenge.length;
            return;
        }

        _parent.mle_next = stamp + 1;
        if (sequence > _sequence)
            set_sequence(sequence);
        if (_phase == Phase.joining)
        {
            if (command == MleCommand.child_id_response)
                attach(tlvs);
            return;
        }
        const(ubyte)[] leader = mle_find(tlvs, MleTlv.leader_data);
        // a new leader starts without network data, and counts its versions afresh
        if (leader.length == 8 && (leader[5] != _data_version || leader[0 .. 4].bigEndianToNative!uint != _partition))
        {
            if (const(ubyte)[] data = mle_find(tlvs, MleTlv.network_data))
            {
                take_leader(leader);
                use_network_data(data);
                if (_addresses[2] || _uplink)
                    return check_parent();
            }
            else
            {
                auto m = Message(MleCommand.data_request);
                m.put(MleTlv.tlv_request, MleTlv.network_data);
                send_mle(m, FrameControl.mle, _parent.address);
            }
        }
        if (command != MleCommand.child_update_request && command != MleCommand.child_update_response)
            return;
        // a parent that restarted, or gave this child up, has another address or refuses it
        if (mle_find(tlvs, MleTlv.status) || (source.length == 2 && source[0 .. 2].bigEndianToNative!ushort != _parent.rloc16))
        {
            _attempts = 0;
            return seek();
        }
        if (command == MleCommand.child_update_request)
        {
            auto m = Message(MleCommand.child_update_response);
            put_child(m, challenge.length <= 8 ? challenge : null);
            m.put(MleTlv.source_address, _rloc16.nativeToBigEndian);
            send_mle(m, FrameControl.mle, _parent.address);
        }
        else
        {
            _misses = 0;
            arm(publish() ? (child_timeout / 2).seconds : 5.seconds);
        }
    }

    void take_leader(const(ubyte)[] data)
    {
        _partition = data[0 .. 4].bigEndianToNative!uint;
        _data_version = data[5];
        _leader_id = data[7];
    }

    void attach(const(ubyte)[] tlvs)
    {
        const(ubyte)[] address = mle_find(tlvs, MleTlv.address16);
        // a request that names no dataset is answered with the network's
        const(ubyte)[] prefix = mle_find(mle_find(tlvs, MleTlv.active_dataset), DatasetTlv.mesh_local_prefix);
        if (address.length != 2 || prefix.length != 8)
            return;
        _phase = Phase.attached;
        arm((child_timeout / 2).seconds);
        const(ubyte)[] leader = mle_find(tlvs, MleTlv.leader_data);
        if (leader.length == 8)
            take_leader(leader);
        enter(address[0 .. 2].bigEndianToNative!ushort, prefix, mle_find(tlvs, MleTlv.network_data));
        if (_addresses[2] || _uplink)
            check_parent();
    }

    void enter(ushort rloc16, const(ubyte)[] prefix, const(ubyte)[] network_data)
    {
        set_rloc16(rloc16);
        _contexts.prefix[0] = prefix[0 .. 8];
        set_address(1, prefix, _mesh_iid);
        use_network_data(network_data);
        _attempts = 0;
        _misses = 0;
        set_link(true);
    }

    void use_network_data(const(ubyte)[] data)
    {
        _contexts.valid = 1;
        NetworkWays ways = thread_read_network_data(data, _rloc16, _mesh_iid, _contexts);
        _listed = ways.flags;
        _listed_srp_port = ways.srp_port;
        _former_rloc16 = ways.former;
        // One border router that gives out addresses is enough. Of two that began at once, that of the lesser prefix goes on.
        _yields = ways.prefix && ways.prefix != _routable && (!_serving || ways.prefix[0 .. 8].bigEndianToNative!ulong < _routable.bigEndianToNative!ulong);
        if (ways.prefix)
            set_address(2, ways.prefix, _mesh_iid);
        else if (IPv6Address address = _addresses[2].get)
        {
            _addresses[2] = null;
            address.destroy();
        }
        IPv6Route route = _gateway.get;
        if (ways.gateway && !_uplink)
        {
            if (!route)
                _gateway = Collection!IPv6Route().create(Collection!IPv6Route().generate_name(name[]), ObjectFlags.dynamic,
                                                         NamedArgument("destination", IPv6NetworkAddress(IPv6Addr.any, 0)), NamedArgument("out-interface", cast(BaseInterface)this));
        }
        else if (route)
        {
            _gateway = null;
            route.destroy();
        }
    }
}


unittest
{
    static if (has!"fs")
    {
        import urt.file : create_directory, remove_directory;
        import urt.mem : free;
        import driver.fs.host : host_backend;
        import manager.config_revision;
        import manager.fs;

        // what is stored goes to a directory of its own
        enum store = "thread_test.tmp";
        ConfigRevisions job;
        void wait()
        {
            process_file_completions(() => !job.pending && secret_store_status() != CompletionStatus.continue_);
        }
        wait();
        assert(create_directory(store) && mount_filesystem("conf", host_backend(store)));
        static struct Loaded
        {
            bool done;
            nothrow @nogc void settled(Result)
            {
                done = true;
            }
        }
        Loaded loaded;
        load_secret_store(&loaded.settled);
        process_file_completions(() => loaded.done);
        scope (exit)
        {
            wait();
            erase_config_revisions(job, secret_store_file);
            wait();
            assert(unmount_filesystem("conf") && remove_directory(store));
        }
    }

    static final class Radio : WpanInterface
    {
        enum type_name = "thread-test-radio";
    nothrow @nogc:

        ubyte[ThreadInterface.max_frame][16] frames;
        ubyte[16] lengths;
        uint count;
        bool deaf;
        bool failing;
        bool holding;
        MessageCallback held;
        uint failures;
        size_t depth;
        uint pending;               // addresses with something waiting

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Radio, id, flags);
            channel = 15;
            pan_id = 0xFACE;
        }
        override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)*)
        {
            if (failing)
            {
                packet_free(packet);
                ubyte marker;
                size_t here = cast(size_t)&marker;
                if (failures++ == 0)
                    depth = here;
                assert(depth == here, "a send that fails at once is followed by the next from the same place");
                return -1;
            }
            lengths[count] = cast(ubyte)packet.length;
            frames[count++][0 .. packet.length] = cast(const(ubyte)[])packet.data;
            packet_free(packet);
            if (holding)
            {
                held = callback;
                return 1;
            }
            if (!deaf)
                return 0;
            callback(1, MessageState.delivery_failed);
            return 1;
        }
        override bool set_frame_pending(ref const EUI64, WpanAddressMode, bool value)
        {
            pending += value ? 1 : -1;
            return true;
        }
        void hear(scope const(ubyte)[] frame, byte rssi = -50)
        {
            StackPacket p;
            p.init!WpanFrame(frame).parse(frame);
            p.packet.hdr!WpanFrame.rssi = rssi;
            incoming_packet(&p.packet);
        }
    }

    static final class Uplink : EthernetStation
    {
        enum type_name = "thread-test-uplink";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Uplink, id, flags);
        }
        override void medium_tx(Packet* packet)
        {
            packet_free(packet);
        }
        override bool carrier() const
            => plugged;
        void plug(bool value)
        {
            plugged = value;
            set_link(value);
        }
        bool plugged;
    }

    static struct Datagrams
    {
    nothrow @nogc:
        uint count;
        ubyte[lowpan_mtu] last;
        size_t length;
        void take(const(Packet)* packet, BaseInterface, PacketDirection, void*)
        {
            assert(packet.hdr!LowpanFrame.secured);
            ++count;
            length = packet.length;
            last[0 .. length] = cast(const(ubyte)[])packet.data;
        }
    }

    static struct Outcome
    {
    nothrow @nogc:
        uint count;
        MessageState state;
        ThreadInterface stops;
        Radio moves_to;
        void take(int, MessageState state)
        {
            ++count;
            this.state = state;
            if (moves_to)
                stops.radio = moves_to;
            else if (stops)
                stops.disabled = true;
        }
    }

    // hands one radio everything the other has sent
    static void carry(Radio from, Radio to, byte rssi = -50)
    {
        foreach (i; 0 .. from.count)
            to.hear(from.frames[i][0 .. from.lengths[i]], rssi);
        from.count = 0;
    }

    Radio near = Collection!Radio().create("thread-test-near"), far = Collection!Radio().create("thread-test-far");
    Secret key = Collection!Secret().create("thread-test-key", ObjectFlags.none, NamedArgument("password", "00112233445566778899aabbccddeeff"),
                                            NamedArgument("services", "thread"));
    ThreadInterface child = Collection!ThreadInterface().create("thread-test-child", ObjectFlags.none, NamedArgument("radio", near), NamedArgument("secret", key));
    void settle()
    {
        foreach (_; 0 .. 8)
        {
            Collection!BaseInterface().update_all();
            static if (has!"fs")
                wait();
        }
    }

    // a second interface plays the router: the test tells it what to say
    ThreadInterface router = Collection!ThreadInterface().create("thread-test-router", ObjectFlags.none, NamedArgument("radio", far), NamedArgument("secret", key));
    assert(near && far && key && child && router);
    Datagrams at_child, at_router;
    child.subscribe(&at_child.take, PacketFilter(type: PacketType._6lowpan), null);
    router.subscribe(&at_router.take, PacketFilter(type: PacketType._6lowpan), null);
    scope (exit)
    {
        child.destroy();
        router.destroy();
        near.destroy();
        far.destroy();
        key.destroy();
        settle();
    }
    settle();
    assert(child.running && router.running && !child.link_up && near.count == 1 && near.extended_address == child._address);

    // the request goes to every router, under the extended address, unsecured at the MAC
    static immutable ubyte[7] broadcast = [0x41, 0xD8, 0x00, 0xCE, 0xFA, 0xFF, 0xFF];
    assert(near.frames[0][0 .. 2] == broadcast[0 .. 2] && near.frames[0][3 .. 7] == broadcast[3 .. 7] && near.frames[0][7] == child._address.b[7]);
    near.count = far.count = 0;

    void compose(MleCommand command, ushort rloc16, const(ubyte)[] response)
    {
        router._parent.address = child._address;
        auto m = ThreadInterface.Message(command);
        m.put(MleTlv.source_address, rloc16.nativeToBigEndian);
        if (response)
            m.put(MleTlv.response, response);
        if (command == MleCommand.parent_response)
            m.put(MleTlv.leader_data, 0, 0, 0, rloc16 >> 12, 64, 0, 0, 22);
        m.put(MleTlv.link_frame_counter, router._mac_counter.nativeToBigEndian);
        m.put(MleTlv.challenge, 1, 2, 3, 4, 5, 6, 7, 8);
        m.put(MleTlv.address16, 0x58, 0x01);
        m.put(MleTlv.active_dataset, 0, 3, 'o', 'w', 't', 7, 8, 0xFD, 0x00, 0x0D, 0xB8, 0, 0, 0, 0);
        router.send_mle(m, ThreadInterface.FrameControl.mle, child._address);
    }

    void say(MleCommand command, ushort rloc16, const(ubyte)[] response, byte rssi = -50)
    {
        compose(command, rloc16, response);
        carry(far, near, rssi);
    }

    // UDP that is not whole is refused, and the same message intact is taken
    {
        compose(MleCommand.parent_response, 0x4000, child._challenge[]);
        LowpanReceiver receiver;
        Packet* p = receiver.receive(far.frames[0][21 .. far.lengths[0]], router._address.b, child._address.b, child._contexts);
        assert(p);
        far.count = 0;
        const(ubyte)[] message = cast(const(ubyte)[])p.data;
        foreach (fault; 0 .. 5)
        {
            ubyte[200] bytes = void;
            ubyte[] d = bytes[0 .. message.length];
            d[] = message[];
            if (fault == 0)
                d[46 .. 48] = 0;
            else if (fault == 1)
                d[47] ^= 1;
            else if (fault < 4)
            {
                d[45] += fault == 2 ? 1 : -1;
                complete_checksum(d, EtherType.ip6);
            }
            child.mle_input(d, router._address, -100);
            assert((child._parent.challenge_length != 0) == (fault == 4));
        }
        packet_free(p);
        child._parent = ThreadInterface.Peer.init;
    }

    // the strongest router that answered this request is the one joined
    static immutable ubyte[8] stale = 0;
    say(MleCommand.parent_response, 0x4400, stale[]);
    assert(!child._parent.challenge_length);
    say(MleCommand.parent_response, 0x5000, child._challenge[], -70);
    say(MleCommand.parent_response, 0x5800, child._challenge[], -40);
    say(MleCommand.parent_response, 0x6000, child._challenge[], -60);
    assert(child._parent.rloc16 == 0x5800 && child._parent.address == router._address && child._partition == 6);
    child.on_timer(MonoTime.init);
    assert(near.count == 1 && child._phase == ThreadInterface.Phase.joining);
    near.count = 0;
    say(MleCommand.child_id_response, 0x5800, null);
    assert(child.link_up && child.rloc16 == 0x5801 && near.short_address == 0x5801);
    assert(child._addresses[0].get.address.addr.is_link_local);
    IPv6NetworkAddress mesh_local = child._addresses[1].get.address;
    assert(mesh_local.addr.s[0 .. 4] == cast(const(ushort)[4])[0xFD00, 0x0DB8, 0, 0] && mesh_local.prefix_len == 64);

    // datagrams of one frame and of many, both ways
    router._parent = child._parent;
    router._parent.address = child._address;
    router._parent.rloc16 = 0x5801;
    router._parent.mac_next = 0;
    static immutable ubyte[16] joined = [MleTlv.address16, 2, 0x58, 0x00, MleTlv.active_dataset, 10, 7, 8, 0xFD, 0x00, 0x0D, 0xB8, 0, 0, 0, 0];
    router.attach(joined[]);
    ubyte[lowpan_mtu] datagram;
    foreach (i, ref b; datagram)
        b = cast(ubyte)(i * 5);
    void send(ThreadInterface from, size_t length, MessageCallback done = null, const(QueuePolicy)* policy = null)
    {
        datagram[0 .. 4] = nativeToBigEndian(0x6000_0000);
        datagram[4 .. 6] = nativeToBigEndian(cast(ushort)(length - 40));
        datagram[6] = 58;
        StackPacket p;
        p.init!LowpanFrame(datagram[0 .. length]) = LowpanFrame.init;
        assert(from.forward(&p.packet, done, policy) >= 0);
    }
    send(child, 60);
    static immutable ubyte[10] secured = [0x69, 0x98, 0x00, 0xCE, 0xFA, 0x00, 0x58, 0x01, 0x58, 0x0D];
    assert(near.count == 1 && near.frames[0][0 .. 2] == secured[0 .. 2] && near.frames[0][3 .. 10] == secured[3 .. 10]);
    carry(near, far);
    assert(at_router.count == 1 && at_router.last[0 .. at_router.length] == datagram[0 .. 60]);
    send(child, lowpan_mtu);
    assert(near.count > 10);
    carry(near, far);
    assert(at_router.count == 2 && at_router.last[] == datagram[]);

    // a frame that was altered or heard before is refused, and the original still counts
    send(router, 60);
    ubyte[ThreadInterface.max_frame] sent = far.frames[0];
    const(ubyte)[] frame = sent[0 .. far.lengths[0]];
    sent[frame.length - 1] ^= 1;
    near.hear(frame);
    assert(at_child.count == 0);
    sent[frame.length - 1] ^= 1;
    near.hear(frame);
    near.hear(frame);
    assert(at_child.count == 1);
    far.count = 0;

    // the network moves to a new key, and the child follows its parent
    router.set_sequence(1);
    send(router, 200);
    carry(far, near);
    assert(at_child.count == 2 && child._sequence == 1);

    // a datagram left unfinished sets the timer that frees it, and leaving the parent clears it
    child.expire_fragments(MonoTime());
    assert(!child._expiring);
    send(router, 200);
    near.hear(far.frames[0][0 .. far.lengths[0]]);
    far.count = 0;
    assert(child._expiring && at_child.count == 2);

    // a frame nobody acknowledges asks after the parent at once, and an answer settles it
    near.deaf = true;
    send(child, 60);
    assert(near.count == 2 && child._misses == 1);
    say(MleCommand.child_update_response, 0x5800, null);
    assert(child._misses == 0 && child.link_up);

    void join()
    {
        near.count = 0;
        say(MleCommand.parent_response, 0x5800, child._challenge[]);
        child.on_timer(MonoTime.init);
        say(MleCommand.child_id_response, 0x5800, null);
        assert(child.link_up);
        near.count = 0;
    }

    // A child with an uplink asks the leader to list it as a border router, until the network data says that it is and again
    // when that no longer holds.
    near.deaf = false;
    near.count = 0;
    Uplink way_out = Collection!Uplink().create("thread-test-way-out");
    scope (exit)
        way_out.destroy();
    settle();
    way_out.plug(true);
    child.uplink = way_out;
    settle();
    join();
    ubyte[8] routable = thread_routable_prefix(child._network_key);
    void answer_with(const(ubyte)[] network_data, ubyte partition, ubyte version_)
    {
        auto m = ThreadInterface.Message(MleCommand.child_update_response);
        m.put(MleTlv.source_address, 0x58, 0x00);
        m.put(MleTlv.leader_data, 0, 0, 0, partition, 64, version_, version_, 22);
        if (network_data)
            m.put(MleTlv.network_data, network_data);
        router.send_mle(m, ThreadInterface.FrameControl.mle, child._address);
        carry(far, near);
    }
    enum Asked { nothing, all, none }
    // what the child asks the leader to list
    Asked asks(ushort former = wpan_no_short_address)
    {
        uint heard = at_router.count;
        carry(near, far);
        if (at_router.count == heard)
            return Asked.nothing;
        TmfMessage request;
        assert(tmf_parse(at_router.last[48 .. at_router.length], request) && request.resource == "sd" && at_router.last[38 .. 40] == cast(const(ubyte)[2])[0xFC, 0]);
        const(ubyte)[] data = mle_find(request.payload, TmfTlv.network_data), left = mle_find(request.payload, TmfTlv.rloc16);
        assert(former == wpan_no_short_address ? !left : left == former.nativeToBigEndian);
        if (!data.length)
            return Asked.none;
        assert(data[1] == 16 && data[4 .. 12] == routable && data[14 .. 16] == cast(const(ubyte)[2])[0x58, 0x01] && data[16] == 0x33);
        assert(data.length == (child._srp_port ? 45 : 18));
        return Asked.all;
    }
    ubyte[49] listed = void;
    ubyte[16] server = 0, own = 0;
    own[8 .. 16] = child._mesh_iid;
    // the leader's list with this border router in it
    const(ubyte)[] list()
    {
        listed[0 .. 22] = thread_network_data(routable, 1, 0x5801, true);
        listed[22 .. 49] = thread_srp_service(0x5801, server, child._srp_port);
        return listed[0 .. child._srp_port ? 49 : 22];
    }
    static immutable ubyte[2] bare = [0x0E, 0];
    ubyte version_;
    // the child is told, looks after its parent, and hears that it is still there
    void tell(const(ubyte)[] network_data, ubyte partition = 0)
    {
        answer_with(network_data, partition, ++version_);
        near.count = 0;
        answer_with(null, partition, version_);
    }
    answer_with(null, 0, 0);
    assert(asks() == Asked.all);
    answer_with(null, 0, 0);
    assert(asks() == Asked.all);
    tell(list());
    assert(asks() == Asked.nothing && child._addresses[2] && !child._gateway);
    // it takes all of that back while its uplink is down, and asks for it anew when that returns
    foreach (_; 0 .. 2)
    {
        way_out.plug(false);
        assert(asks() == Asked.none && !child._srp_port);
        answer_with(null, 0, version_);
        assert(asks() == Asked.none);
        tell(bare[]);
        assert(asks() == Asked.nothing && !child._addresses[2]);
        way_out.plug(true);
        assert(asks() == Asked.all);
        tell(list());
        assert(asks() == Asked.nothing);
    }
    // a new leader knows nothing of it, though its data has the same version
    answer_with(null, 9, version_);
    assert(near.count == 1);
    answer_with(bare[], 9, version_);
    near.count = 0;
    answer_with(null, 9, version_);
    assert(asks() == Asked.all && !child._addresses[2]);

    // what it listed before a restart goes, however well the new entries stand
    listed[0 .. 27] = thread_srp_service(0x0400, own, 53535);
    listed[27 .. 49] = thread_network_data(routable, 1, 0x5801, true);
    tell(listed[], 9);
    assert(asks(0x0400) == Asked.all);

    // of two border routers that give out addresses, that of the greater prefix leaves it to the other
    ubyte[71] both = void;
    ubyte[8] greater = 0xFF, lesser = 0;
    greater[0] = lesser[0] = 0xFD;
    foreach (order; 0 .. 2)
    {
        const(ubyte)[] ours = list();
        both[0 .. 22] = order ? listed[0 .. 22] : thread_network_data(greater, 2, 0x0400, true);
        both[22 .. 44] = order ? thread_network_data(greater, 2, 0x0400, true) : listed[0 .. 22];
        both[44 .. 22 + ours.length] = ours[22 .. $];
        tell(both[0 .. 22 + ours.length], 9);
        assert(asks() == Asked.nothing && child._addresses[2].get.address.addr.s[1] != 0xFFFF);
    }
    both[22 .. 44] = thread_network_data(lesser, 2, 0x0400, true);
    tell(both[0 .. 22 + list().length], 9);
    assert(asks() == Asked.none && !child._srp_port && child._addresses[2].get.address.addr.s[1] == 0);
    // it does not come back for a greater one either, but does when there is none
    tell(thread_network_data(greater, 2, 0x0400, true), 9);
    assert(asks() == Asked.nothing && child._addresses[2].get.address.addr.s[1] == 0xFFFF);
    tell(bare[], 9);
    assert(asks() == Asked.all);
    tell(list(), 9);
    assert(asks() == Asked.nothing);

    // One that is stopped has the leader forget it. It asks again when that is lost or the radio refuses it, and is gone once
    // the leader confirms, or has not after a few times.
    foreach (answered; [true, false])
    {
        child.disabled = true;
        settle();
        assert(child.rloc16 != wpan_no_short_address && !child.link_up && !child._srp_port);
        ushort number = child._request;
        near.count = 0;
        near.failing = true;
        near.failures = 0;
        child.on_timer(MonoTime.init);
        near.failing = false;
        assert(near.failures == 1);
        foreach (_; 0 .. answered ? 1 : 2)
        {
            child.on_timer(MonoTime.init);
            assert(asks() == Asked.none && child._request == number);
        }
        // Nothing else is taken, nor is it settled by a bare acknowledgement, an error, the answer to an earlier request, or one
        // that another router gives. The leader's own may come later.
        uint heard = at_child.count;
        send(router, 60);
        say(MleCommand.child_update_request, 0x5800, null);
        ubyte[16] place = void;
        place[0 .. 8] = child._contexts.prefix[0];
        place[8 .. 16] = child._mesh_iid;
        ubyte[2] token = number.nativeToBigEndian, earlier = nativeToBigEndian(cast(ushort)(number - 1));
        TmfMessage[5] answers = [
            TmfMessage(CoapType.acknowledgement, cast(CoapCode)0, number),
            TmfMessage(CoapType.acknowledgement, cast(CoapCode)0x84, number, token[]),
            TmfMessage(CoapType.acknowledgement, CoapCode.changed, number, earlier[]),
            TmfMessage(CoapType.acknowledgement, CoapCode.changed, number, token[]),
            TmfMessage(CoapType.non_confirmable, CoapCode.changed, 77, token[]),
        ];
        foreach (i, ref answer; answers[0 .. answered ? 5 : 4])
        {
            settle();
            assert(child.rloc16 != wpan_no_short_address);
            child._leader_id += i == 3;
            router.send_tmf(answer, place, tmf_port);
            carry(far, near);
            child._leader_id -= i == 3;
        }
        if (!answered)
            child.on_timer(MonoTime.init);
        settle();
        assert(child.rloc16 == wpan_no_short_address && near.count == 0 && at_child.count == heard);
        child.disabled = false;
        settle();
        join();
        answer_with(null, 9, version_);
        assert(asks() == Asked.all);
    }
    // One whose frame counters are nearly used up goes on as another device, but not before that. If it may send nothing more,
    // it can't ask either.
    foreach (asks_first; [true, false])
    {
        EUI64 former = child._address;
        child._mac_counter = ThreadInterface.counters_end + 1;
        child._counter_limit = child._counter_asked = child._mac_counter + (asks_first ? 100 : 0);
        near.count = 0;
        child.on_timer(MonoTime.init);
        settle();
        assert(child._address == former && !child.link_up && child.rloc16 != wpan_no_short_address && (near.count != 0) == asks_first);
        if (asks_first)
        {
            ubyte[16] place = void;
            place[0 .. 8] = child._contexts.prefix[0];
            place[8 .. 16] = child._mesh_iid;
            ubyte[2] token = child._request.nativeToBigEndian;
            router.send_tmf(TmfMessage(CoapType.non_confirmable, CoapCode.changed, 77, token[]), place, tmf_port);
            carry(far, near);
        }
        else foreach (_; 0 .. 4)
            child.on_timer(MonoTime.init);
        settle();
        assert(child.running && child._address != former && child._mac_counter < 100);
        router._parent.mac_next = router._parent.mle_next = 0;
        join();
        answer_with(null, 9, version_);
        assert(asks() == Asked.all);
    }
    // it does not wait for one it can't reach
    child.radio = far;
    assert(child.rloc16 == wpan_no_short_address);
    child.radio = near;
    settle();
    child.uplink = null;
    settle();
    join();
    near.deaf = true;

    // silence, and the child looks for another router
    near.count = 0;
    foreach (_; 0 .. 4)
        child.on_timer(MonoTime.init);
    assert(near.count == 4 && !child.link_up && !child._expiring && child.rloc16 == wpan_no_short_address && near.frames[3][0 .. 2] == broadcast[0 .. 2]);

    void offer(size_t length, ref Outcome outcome)
    {
        datagram[4 .. 6] = nativeToBigEndian(cast(ushort)(length - 40));
        StackPacket p;
        p.init!LowpanFrame(datagram[0 .. length]) = LowpanFrame.init;
        assert(child.forward(&p.packet, &outcome.take) > 0);
    }

    // the radio fails a backlog at once: each datagram is told of it once
    near.deaf = false;
    join();
    Outcome[9] outcomes;
    near.holding = true;
    foreach (ref o; outcomes)
        offer(200, o);
    near.holding = false;
    near.failing = true;
    near.failures = 0;
    near.held(1, MessageState.failed);
    foreach (ref o; outcomes)
        assert(o.count == 1 && o.state == MessageState.failed);
    assert(near.count == 1 && near.failures == outcomes.length - 1 && !child._in_radio && child.link_up);
    near.failing = false;

    // an answer to a request that has been given up is not taken
    child.leave();
    say(MleCommand.parent_response, 0x5800, child._challenge[]);
    assert(!child._parent.challenge_length);
    // nor one to a request that the radio refused
    near.failing = true;
    near.failures = 0;
    child.seek();
    near.failing = false;
    say(MleCommand.parent_response, 0x5800, child._challenge[]);
    assert(near.failures == 1 && !child._in_radio && !child._parent.challenge_length);
    child.on_timer(MonoTime.init);
    join();

    // With a fragment at the radio, disabling the interface or moving it to another radio sends no more, whether that comes
    // from outside or from the sender of a datagram lost with its parent.
    Radio other = Collection!Radio().create("thread-test-other");
    scope (exit)
        other.destroy();
    foreach (way; 0 .. 4)
    {
        bool move = (way & 1) != 0, by_sender = (way & 2) != 0;
        near.count = other.count = 0;
        near.holding = true;
        Outcome outcome;
        if (by_sender)
        {
            outcome.stops = child;
            outcome.moves_to = move ? other : null;
        }
        offer(200, outcome);
        if (by_sender)
        {
            child._misses = 3;
            child.on_timer(MonoTime.init);
        }
        else if (move)
            child.radio = other;
        else
            child.disabled = true;
        assert(outcome.count == 1 && outcome.state == MessageState.aborted && near.short_address == wpan_no_short_address);
        say(MleCommand.child_update_request, 0x5800, null);
        foreach (_; 0 .. 4)
            Collection!BaseInterface().update_all();
        assert(near.count == 1 && other.count == 0 && child._in_radio == 1);
        near.holding = false;
        near.held(1, MessageState.complete);
        assert(near.count == 1 && other.count == 0 && outcome.count == 1);
        child.disabled = false;
        settle();
        assert(child.running && near.count + other.count == 2 && other.count == move);
        child.radio = near;
        settle();
        join();
    }

    // With the whole dataset, a device that no router answers leads the network.
    Secret dataset = Collection!Secret().create("thread-test-dataset", ObjectFlags.none, NamedArgument("services", "thread"), NamedArgument("password",
        "000300000F0102FACE051000112233445566778899AABBCCDDEEFF0E0800000000000100000708FD000DB800000000" ~
        "030474657374041000000000000000000000000000000000"));
    scope (exit)
        dataset.destroy();
    router.secret = dataset;
    Uplink uplink = Collection!Uplink().create("thread-test-uplink");
    scope (exit)
        uplink.destroy();
    router.uplink = uplink;
    settle();
    foreach (_; 0 .. 2)
        router.on_timer(MonoTime.init);
    assert(router._phase == ThreadInterface.Phase.seeking);
    far.count = 0;
    router.on_timer(MonoTime.init);
    ushort leader = router.rloc16;
    assert(router.link_up && (leader & 0x3FF) == 0 && far.count == 1 && far.frames[0][0 .. 2] == broadcast[0 .. 2]);

    void meet()
    {
        near.count = far.count = 0;
        child.seek();
        carry(near, far);
        carry(far, near);
        child.on_timer(MonoTime.init);
        carry(near, far);
        // the dataset takes more than a frame, and so goes secured
        assert(far.count > 1 && far.frames[0][0] == 0x79);
        carry(far, near);
        assert(child.link_up && child.rloc16 == leader + 1 && child._addresses[1].get.address == mesh_local);
        // it takes an address to be reached at from beyond the mesh, and tells the leader
        IPv6Addr routable = child._addresses[2].get.address.addr;
        assert(routable.s[0 .. 4] == router._addresses[2].get.address.addr.s[0 .. 4] && routable.s[4 .. 8] == mesh_local.addr.s[4 .. 8]);
        assert(!!child._gateway == uplink.link_up && !router._gateway);
        carry(near, far);
        carry(far, near);
        assert(child._misses == 0 && router._children[0].address_count == 4);
    }
    meet();

    // the way out comes and goes with the uplink, for children that are there already
    assert(!child._gateway);
    static immutable bool[3] plugged = [true, false, true];
    foreach (up; plugged)
    {
        uplink.plug(up);
        assert(far.count == 1 && router.link_up);
        carry(far, near);
        assert(near.count == 1);
        carry(near, far);
        carry(far, near);
        assert(!!child._gateway == up && child._addresses[2]);
        carry(near, far);
        carry(far, near);
    }

    // a datagram goes to the child that has its address, whether the leader or a child sends it
    uint received = at_child.count, served = at_router.count;
    void address(const(ubyte)[] prefix, const(ubyte)[] iid)
    {
        datagram[24 .. 32] = prefix[];
        datagram[32 .. 40] = iid[];
    }
    address(child._contexts.prefix[0], child._mesh_iid);
    datagram[7] = 2;
    send(router, 200);
    carry(far, near);
    assert(at_child.count == received + 1 && at_child.last[0 .. at_child.length] == datagram[0 .. 200]);
    send(child, 60);
    carry(near, far);
    carry(far, near);
    assert(at_router.count == served && at_child.count == received + 2 && at_child.last[7] == 1);
    datagram[7] = 1;
    send(child, 60);
    carry(near, far);
    assert(far.count == 0 && at_router.count == served);
    address(child._contexts.prefix[0], router._mesh_iid);
    send(child, 60);
    carry(near, far);
    assert(at_router.count == served + 1);

    bool holds()
    {
        foreach (ref held; router._held)
        {
            if (held.tag)
                return true;
        }
        return false;
    }

    // one for an address that no child has registered waits while the network is asked, and goes to the child that answers
    static immutable ubyte[8] elsewhere = [1, 2, 3, 4, 5, 6, 7, 8];
    address(child._contexts.prefix[0], elsewhere[]);
    Outcome[9] waits;
    send(router, 200, &waits[0].take);
    send(router, 60, &waits[1].take);
    assert(far.count == 1 && far.frames[0][0 .. 2] == cast(const(ubyte)[2])[0x49, 0x98] && waits[0].count + waits[1].count == 0);
    far.count = 0;
    ubyte[22] answer = void;
    answer[0] = TmfTlv.target;
    answer[1] = 16;
    answer[2 .. 18] = datagram[24 .. 40];
    answer[18] = TmfTlv.rloc16;
    answer[19] = 2;
    answer[20 .. 22] = child.rloc16.nativeToBigEndian;
    ubyte[16] leader_address = router._children[0].addresses[1];
    leader_address[14 .. 16] = leader.nativeToBigEndian;
    child.send_tmf(TmfMessage(CoapType.confirmable, CoapCode.post, 9, null, "an", answer[]), leader_address, tmf_port);
    carry(near, far);
    received = at_child.count;
    carry(far, near);
    assert(at_child.count == received + 2 && at_router.count == served + 1);
    foreach (ref w; waits[0 .. 2])
        assert(w.count == 1 && w.state == MessageState.complete);

    // several can wait for one question, until the time is up or their sender takes them back
    datagram[39] = 9;
    ulong dropped = router.tx_dropped;
    waits[] = Outcome.init;
    foreach (ref w; waits)
        send(router, 60, &w.take);
    assert(far.count == 1 && waits[8].count == 1 && waits[8].state == MessageState.failed && router.tx_dropped == dropped + 1);
    router.abort(router._held[1].tag);
    assert(waits[1].count == 1 && waits[1].state == MessageState.aborted && !router._held[1].tag);
    router.drop_held(getTime());
    foreach (i, ref w; waits[0 .. 8])
        assert(w.count == (i == 1));
    router.drop_held(getTime() + ThreadInterface.lookup_timeout);
    foreach (i, ref w; waits[0 .. 8])
        assert(w.count == 1 && (w.state == MessageState.timeout) == (i != 1));
    assert(!holds() && router.tx_dropped == dropped + 8);
    far.count = 0;

    // one that waits past its sender's deadline is not sent, though the answer comes
    QueuePolicy hurry;
    hurry.set_deadline(1.seconds, PCP.be);
    waits[] = Outcome.init;
    send(router, 60, &waits[0].take, &hurry);
    router.drop_held(getTime());
    assert(far.count == 1 && waits[0].count == 0);
    far.count = 0;
    router._queue.find_in_flight(router._held[0].tag).packet.creation_time -= 1.seconds;
    answer[2 .. 18] = datagram[24 .. 40];
    child.send_tmf(TmfMessage(CoapType.confirmable, CoapCode.post, 10, null, "an", answer[]), leader_address, tmf_port);
    carry(near, far);
    assert(waits[0].count == 1 && waits[0].state == MessageState.expired && !holds());
    received = at_child.count;
    carry(far, near);
    assert(at_child.count == received);

    // the leader answers for itself and for a child that registers its addresses, to a device that asks
    ubyte[18] question = [TmfTlv.target, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    foreach (i; 0 .. 3)
    {
        question[2 .. 10] = child._contexts.prefix[0];
        question[10 .. 18] = i == 0 ? router._mesh_iid : i == 1 ? child._mesh_iid : stale;
        child.send_tmf(TmfMessage(CoapType.non_confirmable, CoapCode.post, 10, null, "aq", question[]), leader_address, tmf_port);
        carry(near, far);
        assert((far.count != 0) == (i < 2));
        carry(far, near);
        TmfMessage reply;
        if (i < 2)
            assert(tmf_parse(at_child.last[48 .. at_child.length], reply) && reply.resource == "an" && mle_find(reply.payload, TmfTlv.target) == question[2 .. 18] &&
                   mle_find(reply.payload, TmfTlv.rloc16) == leader_address[14 .. 16] && mle_find(reply.payload, TmfTlv.mesh_iid) == question[10 .. 18]);
    }

    // multicast is for every child, and what a child sends to more than its link comes back out to them
    received = at_child.count;
    datagram[24] = 0xFF;
    datagram[25] = 0x02;
    send(router, 60);
    assert(far.count == 1 && far.frames[0][0 .. 2] == cast(const(ubyte)[2])[0x49, 0x98]);
    carry(far, near);
    assert(at_child.count == received + 1);
    datagram[25] = 0x03;
    datagram[7] = 2;
    send(child, 60);
    carry(near, far);
    assert(far.count == 1 && at_router.count == served + 2);
    carry(far, near);
    assert(at_child.count == received + 2 && at_child.last[7] == 1);

    // the network outlives a restart of the radio
    far.restart();
    assert(!router.link_up);
    settle();
    assert(router.link_up && router.rloc16 == leader);

    // a child keeps its place by asking after its parent, and one that has lost it is told so
    child.check_parent();
    carry(near, far);
    carry(far, near);
    assert(child._misses == 0 && child.link_up);
    router._children[0].heard = getTime() - (ThreadInterface.child_timeout + 1).seconds;
    router.advertise();
    assert(!router._children[0].joined);
    far.count = 0;
    child.check_parent();
    carry(near, far);
    carry(far, near);
    assert(!child.link_up);
    meet();

    // what a child that sleeps is sent waits until it asks, and then goes a frame at a time
    void ask()
    {
        static immutable ubyte[9] header = [0x6B, 0x98, 0, 0xCE, 0xFA, 0, 0, 0, 0];
        ubyte[20] frame = void;
        frame[0 .. 9] = header[];
        frame[5 .. 7] = leader.nativeToLittleEndian;
        frame[7 .. 9] = child.rloc16.nativeToLittleEndian;
        frame[9] = ThreadInterface.mac_control;
        frame[10 .. 14] = child._mac_counter.nativeToLittleEndian;
        frame[14] = thread_key_index(child._sequence);
        frame[15] = ThreadInterface.data_request;
        assert(thread_crypt(child._keys[16 .. 32], child._address.b, child._mac_counter++, frame[], 16, false));
        far.count = 0;
        far.hear(frame[]);
    }
    static immutable ubyte[3] sleepy = [MleTlv.mode, 1, 0x05], awake = [MleTlv.mode, 1, 0x0D];
    router.serve(child._address, &router._children[0], MleCommand.child_update_request, sleepy[], 0, -50);
    assert(far.count == 0 && far.pending == 2);
    waits[] = Outcome.init;
    address(child._contexts.prefix[0], child._mesh_iid);
    send(router, 200, &waits[0].take);
    send(router, 60, &waits[1].take);
    ask();
    assert(far.count == 1 && far.frames[0][0 .. 2] == cast(const(ubyte)[2])[0x71, 0xDC] && far.pending == 2);
    ask();
    assert(far.count == 1 && far.frames[0][0 .. 2] == cast(const(ubyte)[2])[0x79, 0x98] && !waits[0].count);
    received = at_child.count;
    carry(far, near);
    // a frame that it missed goes again
    far.deaf = true;
    ask();
    far.deaf = false;
    assert(far.count == 1 && !waits[0].count);
    // others are sent meanwhile, and the rest of its datagram is still one
    router.advertise();
    while (!waits[0].count)
    {
        ask();
        assert(far.count == 1 && far.frames[0][0] == 0x79);
        carry(far, near);
    }
    assert(at_child.count == received + 1 && at_child.length == 200 && at_child.last[40 .. 200] == datagram[40 .. 200] && far.pending == 2);
    ask();
    assert(far.count == 1 && far.frames[0][0] == 0x69 && waits[1].count == 1 && far.pending == 0);
    ask();
    assert(far.count == 0);
    // an absent one does not take all the room, nor for ever
    waits[] = Outcome.init;
    foreach (ref w; waits[0 .. 5])
        send(router, 60, &w.take);
    assert(waits[4].count == 1 && waits[4].state == MessageState.failed);
    router.drop_held(getTime() + ThreadInterface.lookup_timeout);
    assert(!waits[0].count);
    router.drop_held(getTime() + ThreadInterface.sleep_timeout);
    assert(waits[0].count == 1 && waits[0].state == MessageState.timeout && !holds() && far.pending == 0);
    // nor is it sent what is too old when it asks
    waits[0] = Outcome.init;
    send(router, 60, &waits[0].take, &hurry);
    foreach (ref held; router._held)
    {
        if (held.tag)
            router._queue.find_in_flight(held.tag).packet.creation_time -= 1.seconds;
    }
    ask();
    assert(far.count == 0 && waits[0].count == 1 && waits[0].state == MessageState.expired && !holds() && far.pending == 0);
    // it hears of new network data once, however much else waits, and again if it missed that
    waits[] = Outcome.init;
    foreach (ref w; waits[0 .. 4])
        send(router, 60, &w.take);
    foreach (up; [false, true])
    {
        uplink.plug(up);
        assert(far.pending == 2);
        far.deaf = true;
        ask();
        far.deaf = false;
        assert(far.count == 1 && far.pending == 2);
        ask();
        assert(far.count == 1 && (far.frames[0][0] & 0x10) && child._data_version != router._data_version);
        carry(far, near);
        assert(child._data_version == router._data_version && waits[0].count == up);
        ask();
        assert(far.count == 1 && waits[0].count == 1);
    }
    foreach (_; 0 .. 2)
        ask();
    foreach (ref w; waits[0 .. 4])
        assert(w.count == 1 && w.state == MessageState.complete);
    assert(far.pending == 0);
    // nor does what waits go before that, when another is just being told
    waits[] = Outcome.init;
    send(router, 60, &waits[0].take);
    ThreadInterface.Child* second = router.child_at(EUI64(2, 0, 0, 0, 0, 0, 0, 2));
    second.joined = second.sleeps = true;
    second.heard = getTime();
    uplink.plug(false);
    assert(far.pending == 4);
    far.count = 0;
    far.holding = true;
    second.asked = router._asked = true;
    router.send_next();
    assert(far.count == 1 && !(far.frames[0][0] & 0x10));
    far.holding = false;
    ask();
    assert(far.count == 0 && !waits[0].count);
    far.held(1, MessageState.complete);
    assert(far.count == 1 && (far.frames[0][0] & 0x10) && !waits[0].count);
    carry(far, near);
    assert(child._data_version == router._data_version && far.pending == 2);
    ask();
    assert(far.count == 1 && waits[0].count == 1 && far.pending == 0);
    router._children.pop_back();
    uplink.plug(true);
    ask();
    carry(far, near);
    assert(child._data_version == router._data_version && far.pending == 0);
    near.count = 0;
    // one that stays awake again is sent what waited
    send(router, 60, &waits[6].take);
    router.serve(child._address, &router._children[0], MleCommand.child_update_request, awake[], 0, -50);
    router.send_next();
    assert(waits[6].count == 1 && waits[6].state == MessageState.complete && far.pending == 0);
    far.count = 0;

    // a request for this child's place without the challenge it was given is not answered
    EUI64 stranger = EUI64(2, 0, 0, 0, 0, 0, 0, 1);
    static immutable ubyte[6] unproven = [MleTlv.link_frame_counter, 4, 0, 0, 0, 0];
    ulong next = router._children[0].peer.mac_next;
    router.serve(child._address, &router._children[0], MleCommand.child_id_request, unproven[], 0, -50);
    assert(far.count == 0 && router._children.length == 1 && router._children[0].peer.mac_next == next);

    // what is asked for twice is answered once, and a message is sent whole or not at all
    ubyte[42] greedy = MleTlv.route;
    greedy[0] = MleTlv.tlv_request;
    greedy[1] = 40;
    auto once = ThreadInterface.Message(MleCommand.data_response);
    router.put_requested(once, router._children[0], greedy[2 .. $]);
    assert(once.length == MleField.tlvs + 12);
    router.serve(child._address, &router._children[0], MleCommand.data_request, greedy[], 0, -50);
    assert(far.count == 1);
    foreach (over; 0 .. 2)
    {
        ubyte[254] filler = 0;
        auto m = ThreadInterface.Message(MleCommand.advertisement);
        m.put(MleTlv.active_dataset, filler[]);
        m.put(MleTlv.active_dataset, filler[0 .. m.bytes.length - thread_mic_length - m.length - 2 + over]);
        far.count = 0;
        assert(router.send_mle(m, ThreadInterface.FrameControl.mle, child._address) == !over && (far.count != 0) == !over);
    }
    far.count = 0;

    // of two networks that formed apart, the lesser gives way
    ubyte[10] other_leader = [MleTlv.leader_data, 8, 0, 0, 0, 0, ThreadInterface.leader_weight - 1, 0, 0, 0];
    router.serve(stranger, null, MleCommand.advertisement, other_leader[], 0, -50);
    assert(router.link_up);
    address(router._contexts.prefix[0], stale[]);
    send(router, 60, &waits[5].take);
    router.serve(child._address, &router._children[0], MleCommand.child_update_request, sleepy[], 0, -50);
    assert(!waits[5].count && holds() && far.pending == 2);
    other_leader[6] += 2;
    router.serve(stranger, null, MleCommand.advertisement, other_leader[], 0, -50);
    assert(!router.link_up && router._phase == ThreadInterface.Phase.seeking);
    assert(waits[5].count == 1 && waits[5].state == MessageState.aborted && !holds() && far.pending == 0);

    // and what it leads next stands above what it left, unless nothing does
    foreach (heard; [0x8000_0000, uint.max - 2, uint.max - 1, uint.max])
    {
        router._partition = heard;
        router._attempts = 3;
        router.seek();
        assert(router.link_up && (heard == uint.max ? router._partition <= int.max : router._partition > heard && router._partition - heard <= 0x10000));
    }

    // One that starts again is known by its address, uses no frame counter twice, and leads as another router, in a greater
    // partition. In another network it is another device.
    foreach (_; 0 .. 70)
    {
        EUI64 former = router._address;
        uint counters = max(router._mac_counter, router._mle_counter), partition = router._partition;
        ubyte place = router._router;
        router._address = EUI64.init;
        router._mac_counter = router._mle_counter = router._partition = 0;
        router._router = ThreadInterface.no_router;
        assert(router.recall() && router._address == former && router._mac_counter >= counters && router._mle_counter >= counters);
        assert(router._mac_counter - counters <= 2 * ThreadInterface.counters_kept);
        router.save();
        settle();
        router._attempts = 3;
        router.seek();
        assert(router.link_up && router._partition > partition && router._router != place && router._router < 63 && router.rloc16 == router._router << 10);
        far.count = 0;
    }
    // but not once its counters are nearly used up
    uint used = router._mac_counter;
    router._mac_counter = ThreadInterface.counters_end;
    router.save();
    assert(!router.recall());
    router._mac_counter = used;
    router.save();
    assert(router.recall());
    router._mesh_iid[0] ^= 1;
    assert(!router.recall());
    router._mesh_iid[0] ^= 1;

    static if (has!"fs")
    {
        // what the storage holds is above all counters used, or is not for this address
        void check()
        {
            wait();
            load_config_revision(job, secret_store_file);
            wait();
            assert(job.result && job.data);
            bool found;
            foreach (i; 0 .. job.data.length)
            {
                ubyte[8] iid = void;
                ThreadInterface.Identity id = void;
                if (i + 17 + 2 * id.sizeof > job.data.length || job.data[i + 16] != ':' || hex_decode(job.data[i .. i + 16], iid[]) != 8 || iid != router._mesh_iid)
                    continue;
                assert(hex_decode(job.data[i + 17 .. i + 17 + 2 * id.sizeof], (cast(ubyte*)&id)[0 .. id.sizeof]) == id.sizeof);
                assert(id.address != router._address || id.counters >= max(router._mac_counter, router._mle_counter));
                found = true;
            }
            assert(found);
            free(job.data);
            job.data = null;
        }
        // after the last possible revision nothing can be written
        void write_protect(bool on)
        {
            FileTransfer file;
            FileRequest request;
            if (on)
                save_file(file, secret_store_file ~ ".2147483647", "");
            else
                delete_file(request, secret_store_file ~ ".2147483647");
            process_file_completions(() => !file.pending && !request.pending);
        }
        // as after a loss of power, up to where the storage is asked to write
        void reboot()
        {
            router.disabled = true;
            settle();
            router._address = EUI64.init;
            router._mac_counter = router._mle_counter = router._counter_limit = router._counter_asked = 0;
            far.count = 0;
            router.disabled = false;
            foreach (_; 0 .. 4)
                Collection!BaseInterface().update_all();
            assert(!router.running && !far.count);
        }

        router.save();
        settle();
        EUI64 former = router._address;
        used = max(router._mac_counter, router._mle_counter);
        reboot();
        settle();
        assert(router.running && router._address == former && far.count && min(router._mac_counter, router._mle_counter) >= used);
        check();
        // while it runs, it does not go beyond what is stored either
        foreach (fails; [false, true])
        {
            router._attempts = 3;
            router.seek();
            settle();
            check();
            write_protect(fails);
            uint limit = router._counter_asked;
            router._mac_counter = router._mle_counter = limit - 1;
            far.count = 0;
            router.on_timer(MonoTime.init);
            assert(router.link_up && far.count == 1);
            router.advertise();
            assert(far.count == 1 && router._mle_counter == limit);
            settle();
            router.advertise();
            assert(far.count == (fails ? 1 : 2) && router._address == former);
            if (!fails)
                check();
        }
        router.on_timer(MonoTime.init);
        settle();
        assert(router.running && router._address != former && router._mac_counter < 100 && far.count == 2);
        write_protect(false);
        router.save();
        settle();
        check();
        // nothing lower is stored near the end, whatever it is stored for, and it is not taken up again
        former = router._address;
        router._mac_counter = router._mle_counter = uint.max - 10;
        router.set_sequence(router._sequence + 1);
        check();
        router._attempts = 3;
        router.seek();
        check();
        router.disabled = true;
        settle();
        router._address = EUI64.init;
        router.disabled = false;
        settle();
        assert(router.running && router._address != former && router._mac_counter < 100);
        check();
        // nor does it start as what it was if that can't be stored
        former = router._address;
        write_protect(true);
        reboot();
        settle();
        assert(router.running && router._address != former && far.count);
        write_protect(false);
    }
}
