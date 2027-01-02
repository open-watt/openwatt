module router.iface.lag;

version (lag):

import urt.array;
import urt.hash : fnv1a;
import urt.util : ctz;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.plugin;

import router.iface;
import router.iface.ethernet;

nothrow @nogc:


enum LAGMode : ubyte
{
    failover,
    balanced,
}

final class LAGInterface : EthernetStation
{
    alias Properties = AliasSeq!(Prop!("interfaces", interfaces),
                                 Prop!("mode", mode),
                                 Prop!("active", active, "status"));
nothrow @nogc:

    ~this() {}

    enum type_name = "lag";
    enum path = "/interface/lag";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!LAGInterface, id, flags);
        adopt_generated_mac();
    }

    // Properties...

    inout(ObjectRef!BaseInterface)[] interfaces() inout pure
        => _members[];
    const(char)[] interfaces(BaseInterface[] value...)
    {
        if (value.length > max_members)
            return "too many interfaces";
        foreach (i, iface; value)
        {
            if (!dyn_cast!EthernetInterface(iface))
                return "members must be Ethernet interfaces";
            if ((iface.flags & ObjectFlags.slave) && iface._master.get !is this)
                return "interface already has a master";
            foreach (other; value[0 .. i])
                if (other is iface)
                    return "interface is listed twice";
        }
        release_members();
        _members.clear();
        foreach (iface; value)
            _members.emplaceBack(iface);
        mark_set!(typeof(this), "interfaces")();
        restart();
        return null;
    }

    LAGMode mode() const pure
        => _mode;
    void mode(LAGMode value)
    {
        _mode = value;
        mark_set!(typeof(this), "mode")();
        select_active();
    }

    Array!(ObjectRef!BaseInterface) active() const
    {
        Array!(ObjectRef!BaseInterface) carrying;
        foreach (i, ref member; _members)
            if (_active & (1u << i))
                carrying ~= member;
        return carrying;
    }

protected:

    override bool validate() const
        => _members.length != 0;

    override CompletionStatus startup()
    {
        if (claim_members())
            return CompletionStatus.complete;
        _fail_reason = "interface already has a master";
        return CompletionStatus.error;
    }

    override CompletionStatus shutdown()
    {
        release_members();
        return super.shutdown();
    }

    override bool carrier() const
        => _active != 0;

    override void on_slave_link_speed_changed()
    {
        select_active();
    }

    override void slave_incoming(Packet* packet, byte slave_id)
    {
        // The switch floods to every member; a standby's copy is a duplicate.
        if (!(_active & (1u << slave_id)))
            return packet_free(packet);
        incoming_packet(packet);
    }

    override void medium_tx(Packet* packet)
    {
        BaseInterface iface = egress_member(packet);
        if (!iface)
        {
            drop_tx(packet);
            return;
        }
        size_t length = packet.data.length;
        if (iface.forward(packet) < 0)
            add_tx_drop();
        else
            add_tx_frame(length);
    }

private:
    enum max_members = 32;

    Array!(ObjectRef!BaseInterface) _members;
    uint _active;   // bit per member carrying traffic
    LAGMode _mode;

    BaseInterface egress_member(const(Packet)* packet)
    {
        uint candidates = _active;
        if (candidates & (candidates - 1))
        {
            // a lost member's flows move to the next one and the rest stay put
            uint ahead = candidates & (~0u << (flow_hash(packet) % _members.length));
            if (ahead)
                candidates = ahead;
        }
        return candidates ? _members[ctz(candidates)].get : null;
    }

    bool claim_members()
    {
        bool claimed = true;
        foreach (i, ref member; _members)
        {
            BaseInterface iface = member.get;
            if (!iface || iface._master.get is this)
                continue;
            if ((iface.flags & ObjectFlags.slave) || !dyn_cast!EthernetInterface(iface))
            {
                log.warning("member '", iface.name, "' is unsuitable or already has a master");
                claimed = false;
                continue;
            }
            iface.set_master(ObjectRef!BaseInterface(this), cast(byte)i);
            iface.subscribe(&member_changed);
        }
        select_active();
        return claimed;
    }

    void release_members()
    {
        foreach (ref member; _members)
        {
            BaseInterface iface = member.get;
            if (!iface || iface._master.get !is this)
                continue;
            iface.unsubscribe(&member_changed);
            iface.set_master(ObjectRef!BaseInterface.init, 0);
        }
        select_active();
    }

    void member_changed(ActiveObject object, StateSignal signal)
    {
        if (signal == StateSignal.destroyed)
            (cast(BaseInterface)cast(void*)object).set_master(ObjectRef!BaseInterface.init, 0);
        select_active();
    }

    void select_active()
    {
        uint next = 0;
        ushort limit = ushort.max;
        foreach (i, ref member; _members)
        {
            BaseInterface iface = member.get;
            if (!iface || iface._master.get !is this)
                continue;
            if (iface.l2mtu < limit)
                limit = iface.l2mtu;
            if (iface.running && iface.link_up)
                next |= 1u << i;
        }
        if (limit != l2mtu)
            set_l2mtu(limit);
        if (_mode == LAGMode.failover)
        {
            if (next & _active)
                next &= _active;
            next &= ~(next - 1);
        }

        uint added = next & ~_active;
        bool changed = next != _active;
        _active = next;
        ulong tx = 0, rx = 0;
        for (uint m = next; m; m &= m - 1)
        {
            BaseInterface iface = _members[ctz(m)].get;
            tx += iface.tx_link_speed;
            rx += iface.rx_link_speed;
            if (added & m & -m)
                log.notice("member '", iface.name, "' is active");
        }
        set_link_speed(tx, rx);
        if (!changed)
            return;
        mark_set!(typeof(this), "active")();
        if (!running)
            return;
        if (added && link_up)
            station_link_up();  // a broadcast from our address moves it to the new port in the switch's table
        else
            set_link(next != 0);
    }
}

struct LAGInterfaceModule
{
    mixin DeclareStaticModule!"interface.lag";
    static __gshared LAGInterfaceModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.register_enum!LAGMode();
        g_app.console.register_collection!LAGInterface();
        register_object_lifecycle_handler(&object_changed);
    }

    void deinit()
    {
        unregister_object_lifecycle_handler(&object_changed);
    }

private:
    void object_changed(BaseObject object, ObjectLifecycleEvent event)
    {
        if (event == ObjectLifecycleEvent.created && dyn_cast!EthernetInterface(object))
            foreach (lag; Collection!LAGInterface().values)
                if (lag.running)
                    lag.claim_members();
    }
}

private:

// Frames of one flow must hash alike or they arrive out of order.
uint flow_hash(const(Packet)* packet)
{
    const data = cast(const(ubyte)[])packet.data;
    const(ubyte)[] key = packet.eth.dst.b.ptr[0 .. 12];     // both MAC addresses
    size_t addresses, ports, protocol;
    if (packet.eth.ether_type == EtherType.ip4)
    {
        addresses = 12;
        ports = 20;
        protocol = 9;
    }
    else if (packet.eth.ether_type == EtherType.ip6)
    {
        addresses = 8;
        ports = 40;
        protocol = 6;
    }
    if (ports && data.length >= ports + 4)
    {
        // only the first fragment has ports, so no fragment uses them
        bool has_ports = (data[protocol] == 6 || data[protocol] == 17) &&
                         (ports == 40 || (data[0] == 0x45 && !(data[6] & 0x3F) && !data[7]));
        key = data[addresses .. has_ports ? ports + 4 : ports];
    }
    uint hash = fnv1a(key);
    return hash ^ (hash >> 16);     // the low bit of FNV-1a is only the parity of its input
}


unittest
{
    import urt.mem : alloc, free;
    import manager.features : has;

    static final class TestPort : EthernetInterface
    {
        enum type_name = "lag-test-port";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TestPort, id, flags);
        }

        override bool carrier() const
            => has_carrier;
        override int wire_send(const(ubyte)[] frame)
        {
            ++sends;
            sent_from = MACAddress(frame[6 .. 12]);
            return 0;
        }

        void limit(ushort value)
        {
            set_l2mtu(value);
        }

        void plug(bool up)
        {
            has_carrier = up;
            set_link(up);
        }

        void receive(MACAddress dst)
        {
            StackPacket packet;
            ref eth = packet.init!Ethernet(null);
            eth.dst = dst;
            eth.src = MACAddress(2, 0, 0, 0, 0, 9);
            eth.ether_type = EtherType.ip4;
            incoming_packet(&packet.packet);
        }

        MACAddress sent_from;
        uint sends;
        bool has_carrier = true;
    }

    auto module_ = alloc!LAGInterfaceModule();
    register_object_lifecycle_handler(&module_.object_changed);
    scope(exit)
    {
        unregister_object_lifecycle_handler(&module_.object_changed);
        free(module_);
    }

    TestPort a = Collection!TestPort().create("lag-test-a");
    TestPort b = Collection!TestPort().create("lag-test-b");
    b.limit(1400);
    LAGInterface lag = Collection!LAGInterface().create("lag-test");
    assert(!lag.running);
    assert(lag.interfaces(a, a) !is null);
    assert(lag.interfaces(lag) !is null);
    assert(lag.interfaces(a, b) is null);
    bool carries(const(char)[] name)
        => lag.active.length == 1 && lag.active[0].name[] == name;
    Collection!BaseInterface().update_all();
    Collection!BaseInterface().update_all();
    assert(a.running && b.running && lag.running && lag.link_up);
    assert(carries("lag-test-a") && lag.l2mtu == 1400);
    assert((a.flags & ObjectFlags.slave) && (b.flags & ObjectFlags.slave));

    LAGInterface rival = Collection!LAGInterface().create("lag-test-rival");
    assert(rival.interfaces(b) !is null);
    rival.destroy();

    // only the active member carries traffic, and nothing crosses between members
    MACAddress peer = MACAddress(2, 0, 0, 0, 0, 9);
    uint a_sends = a.sends, b_sends = b.sends;
    lag.send(peer, "hello", EtherType.ip4);
    assert(a.sends == a_sends + 1 && b.sends == b_sends && a.sent_from == lag.mac);
    ulong received = lag.rx_packets;
    a.receive(lag.mac);
    b.receive(MACAddress.broadcast);
    assert(lag.rx_packets == received + 1);
    assert(a.sends == a_sends + 1 && b.sends == b_sends);

    // failover keeps the link up and announces our address on the new member
    ulong link_downs = lag.link_downs;
    a.plug(false);
    assert(carries("lag-test-b") && lag.link_up && lag.link_downs == link_downs);
    assert(b.sends == b_sends + 1 && b.sent_from == lag.mac);
    received = lag.rx_packets;
    b.receive(lag.mac);
    assert(lag.rx_packets == received + 1);

    // a returning member waits on standby
    a.plug(true);
    assert(carries("lag-test-b"));
    b.disabled = true;
    assert(carries("lag-test-a") && lag.link_up);
    a.plug(false);
    assert(lag.active.empty && lag.running && !lag.link_up);
    ulong dropped = lag.tx_dropped;
    lag.send(peer, "hello", EtherType.ip4);
    assert(lag.tx_dropped == dropped + 1);
    a.plug(true);
    assert(carries("lag-test-a") && lag.link_up);

    // a member recreated under its name rejoins
    a.destroy();
    assert(!lag.link_up);
    a = Collection!TestPort().create("lag-test-a");
    Collection!BaseInterface().update_all();
    assert((a.flags & ObjectFlags.slave) && carries("lag-test-a") && lag.link_up);

    // the frame size follows the smallest member present
    assert(lag.l2mtu == 1400);
    b.destroy();
    assert(lag.l2mtu == a.l2mtu);
    b = Collection!TestPort().create("lag-test-b");
    Collection!BaseInterface().update_all();
    assert((b.flags & ObjectFlags.slave) && lag.l2mtu == a.l2mtu);
    b.limit(1300);
    b.disabled = true;
    assert(lag.l2mtu == 1300 && carries("lag-test-a"));

    static if (has!"bridge")
    {
        import router.iface.bridge : BridgePort;
        BridgePort port = Collection!BridgePort().alloc("lag-test-bridge-port");
        assert(port.interface_name("lag-test-a") !is null);
        assert(port.interface_name("lag-test") is null);
        free(port);
    }

    lag.disabled = true;
    Collection!BaseInterface().update_all();
    assert(!(a.flags & ObjectFlags.slave) && !(b.flags & ObjectFlags.slave));
    b.limit(1400);
    lag.disabled = false;
    Collection!BaseInterface().update_all();
    Collection!BaseInterface().update_all();
    assert(lag.running && (a.flags & ObjectFlags.slave) && lag.l2mtu == 1400);

    // balanced: both members carry traffic, each flow on one of them
    b.disabled = false;
    lag.mode = LAGMode.balanced;
    Collection!BaseInterface().update_all();
    Collection!BaseInterface().update_all();
    assert(lag.active.length == 2);

    bool send_flow(ubyte port, bool fragment = false)
    {
        ubyte[24] datagram = [0x45, 0, 0, 24, 0, 0, 0, 0, 64, 17, 0, 0, 10, 0, 0, 1, 10, 0, 0, 2, 0, port, 0, 53];
        if (fragment)
            datagram[6] = 0x20;
        uint before = a.sends, total = a.sends + b.sends;
        lag.send(peer, datagram[], EtherType.ip4);
        assert(a.sends + b.sends == total + 1);
        return a.sends != before;
    }
    uint on_a = 0;
    foreach (ubyte i; 0 .. 16)
    {
        bool first = send_flow(cast(ubyte)(i * 2));
        assert(send_flow(cast(ubyte)(i * 2)) == first);
        on_a += first;
        assert(send_flow(cast(ubyte)(i * 2), true) == send_flow(0, true));
    }
    assert(on_a > 0 && on_a < 16);
    received = lag.rx_packets;
    a.receive(lag.mac);
    b.receive(lag.mac);
    assert(lag.rx_packets == received + 2);

    link_downs = lag.link_downs;
    a.plug(false);
    assert(carries("lag-test-b") && lag.link_downs == link_downs);
    foreach (ubyte i; 0 .. 16)
        assert(!send_flow(i));
    a.plug(true);
    assert(lag.active.length == 2);
    lag.mode = LAGMode.failover;
    assert(carries("lag-test-a") && lag.link_up);

    lag.destroy();
    assert(!(a.flags & ObjectFlags.slave));
    a.destroy();
    b.destroy();
    Collection!BaseInterface().update_all();
}
