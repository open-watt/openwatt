module router.iface.lag;

version (lag):

import urt.array;
import urt.hash : fnv1a;
import urt.string : String;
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
            if (iface._master.name.length && iface._master.get !is this)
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
        if (running)
            select_active();
    }

    Array!String active() const
    {
        Array!String names;
        foreach (i, ref member; _members)
            if (_active & (1u << i))
                names ~= member.name;
        return names;
    }

protected:

    override bool validate() const
        => _members.length != 0;

    override CompletionStatus startup()
    {
        foreach (i, ref member; _members)
        {
            BaseInterface iface = member.get;
            if (iface && !claim(iface, cast(byte)i))
            {
                _fail_reason = "A member is unsuitable or already has a master";
                return CompletionStatus.error;
            }
        }
        select_active();
        return CompletionStatus.complete;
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
        ulong tx = 0, rx = 0;
        foreach (i, ref member; _members)
        {
            BaseInterface iface = _active & (1u << i) ? member.get : null;
            if (!iface)
                continue;
            tx += iface.tx_link_speed;
            rx += iface.rx_link_speed;
        }
        set_link_speed(tx, rx);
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
        if (!candidates)
            return null;
        if (candidates & (candidates - 1))
        {
            uint count = 0;
            for (uint m = candidates; m; m &= m - 1)
                ++count;
            for (uint skip = flow_hash(packet) % count; skip; --skip)
                candidates &= candidates - 1;
        }
        return _members[ctz(candidates)].get;
    }

    bool claim(BaseInterface iface, byte index)
    {
        if (!dyn_cast!EthernetInterface(iface) || iface._master.name.length)
            return false;
        iface.set_master(ObjectRef!BaseInterface(this), index);
        iface.subscribe(&member_changed);
        return true;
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
        set_active(0);
    }

    void member_created(BaseInterface iface)
    {
        if (!running)
            return;
        foreach (i, ref member; _members)
        {
            if (member.get !is iface)
                continue;
            if (claim(iface, cast(byte)i))
                select_active();
            else
                log.warning("member '", iface.name, "' is unsuitable or already has a master");
            return;
        }
    }

    void member_changed(ActiveObject object, StateSignal signal)
    {
        if (signal == StateSignal.destroyed)
            dyn_cast!BaseInterface(object).set_master(ObjectRef!BaseInterface.init, 0);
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
        if (!set_active(next) || !running)
            return;
        if (added && link_up)
            station_link_up();  // a broadcast from our address moves it to the new port in the switch's table
        else
            set_link(next != 0);
    }

    bool set_active(uint members)
    {
        uint changed = _active ^ members;
        if (!changed)
            return false;
        _active = members;
        mark_set!(typeof(this), "active")();
        on_slave_link_speed_changed();
        foreach (i, ref member; _members)
            if (changed & (1u << i))
                log.notice("member '", member.name, members & (1u << i) ? "' is active" : "' is inactive");
        return true;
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
        if (event != ObjectLifecycleEvent.created)
            return;
        if (auto iface = dyn_cast!EthernetInterface(object))
            foreach (lag; Collection!LAGInterface().values)
                lag.member_created(iface);
    }
}

private:

// Frames of one flow must hash alike or they arrive out of order.
uint flow_hash(const(Packet)* packet)
{
    uint hash = fnv1a(packet.eth.src.b[], fnv1a(packet.eth.dst.b[]));
    const data = cast(const(ubyte)[])packet.data;
    size_t ports = 0;
    ubyte protocol = 0;
    if (packet.eth.ether_type == EtherType.ip4 && data.length >= 20)
    {
        hash = fnv1a(data[12 .. 20], hash);
        // only the first fragment has ports, so no fragment uses them
        if (!(data[6] & 0x3F) && !data[7])
        {
            ports = (data[0] & 0xF) * 4;
            protocol = data[9];
        }
    }
    else if (packet.eth.ether_type == EtherType.ip6 && data.length >= 40)
    {
        hash = fnv1a(data[8 .. 40], hash);
        ports = 40;
        protocol = data[6];
    }
    if ((protocol == 6 || protocol == 17) && data.length >= ports + 4)
        hash = fnv1a(data[ports .. ports + 4], hash);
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
        => lag.active.length == 1 && lag.active[0][] == name;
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
