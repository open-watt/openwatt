module router.iface.lag;

version (lag):

import urt.array;
import urt.endian : littleEndianToNative;
import urt.util : ctz;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.features : has;
import manager.plugin;

import router.iface;
static if (has!"bridge" && has!"eth_switch")
    import router.iface.bridge;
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
            if (!dyn_cast!EthernetStation(iface))
                return "members must be Ethernet interfaces";
            if (leads_to(iface.name[], name[]))
                return "membership would form a loop";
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

    bool several_active()
    {
        if (spreads)
            return true;
        auto inner = _active ? dyn_cast!LAGInterface(_members[ctz(_active)].get) : null;
        return inner && inner.several_active;
    }

    // The port a switch chip can forward to for us.
    BaseInterface sole_active()
    {
        if (!_active || spreads)
            return null;
        BaseInterface member = _members[ctz(_active)].get;
        auto inner = dyn_cast!LAGInterface(member);
        return inner ? inner.sole_active : member;
    }

protected:

    override bool validate() const
        => _members.length != 0;

    override CompletionStatus startup()
    {
        if (claim_members())
            return CompletionStatus.complete;
        _fail_reason = "a member has another master or leads back to this lag";
        return CompletionStatus.error;
    }

    override CompletionStatus shutdown()
    {
        release_members();
        return super.shutdown();
    }

    override bool carrier() const
        => _active != 0;

    override void on_slave_capacity_changed()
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

    bool spreads() const pure
        => (_active & (_active - 1)) != 0;

    BaseInterface egress_member(const(Packet)* packet)
    {
        uint candidates = _active;
        if (spreads)
        {
            // a lost member's flows move to the next one and the rest stay put
            uint ahead = candidates & (~0u << ((flow_hash(packet) >> 16) * cast(uint)_members.length >> 16));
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
            if (!iface || (iface._state & _destroyed) || iface._master.get is this)
                continue;
            if ((iface.flags & ObjectFlags.slave) || !dyn_cast!EthernetStation(iface) || leads_to(iface.name[], name[]))
            {
                log.warning("member '", iface.name, "' is unsuitable, already has a master or leads back to this lag");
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
        static if (has!"bridge" && has!"eth_switch")
        {
            BaseInterface master = _master.get;
            while (auto outer = dyn_cast!LAGInterface(master))
                master = outer._master.get;
            auto bridge = dyn_cast!BridgeInterface(master);
            if (bridge && g_bridge_ports_changed)
                g_bridge_ports_changed(bridge);
        }
        if (!running)
            return;
        if (!added || !link_up)
            return set_link(next != 0);
        // a broadcast from each address we carry moves it to the new port in the switch's table
        for (LAGInterface lag = this; lag && lag.link_up; lag = dyn_cast!LAGInterface(lag._master.get))
            lag.station_link_up();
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
        if (event == ObjectLifecycleEvent.created && dyn_cast!EthernetStation(object))
            foreach (lag; Collection!LAGInterface().values)
                if (lag.running)
                    lag.claim_members();
    }
}

private:

// Frames of one flow must hash alike or they arrive out of order. The high bits are the well mixed ones.
uint flow_hash(const(Packet)* packet)
{
    const data = cast(const(ubyte)[])packet.data;
    const(ubyte)[] key = packet.eth.dst.b.ptr[0 .. 12];     // both MAC addresses
    size_t ports = 0;
    ubyte protocol = 0;
    if (packet.eth.ether_type == EtherType.ip4 && data.length >= 20)
    {
        key = data[12 .. 20];
        // only the first fragment has ports, so no fragment uses them
        if (!(data[6] & 0x3F) && !data[7])
        {
            ports = (data[0] & 0xF) * 4;
            protocol = data[9];
        }
    }
    else if (packet.eth.ether_type == EtherType.ip6 && data.length >= 40)
    {
        key = data[8 .. 40];
        ports = 40;
        protocol = data[6];
    }
    uint hash = 0;
    if ((protocol == 6 || protocol == 17) && data.length >= ports + 4)
        hash = mix(hash, data.ptr + ports);
    for (size_t i = 0; i < key.length; i += 4)
        hash = mix(hash, key.ptr + i);
    return hash;
}

uint mix(uint hash, const(ubyte)* word) pure
    => (hash ^ littleEndianToNative!uint(word[0 .. 4])) * 0x9E3779B1;


unittest
{
    import urt.mem : alloc, free;
    import urt.time : getTime;
    import manager.features : has;
    import router.iface.vlan : VLANInterface;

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
            sent_length = frame.length < sent.length ? frame.length : sent.length;
            sent[0 .. sent_length] = frame[0 .. sent_length];
            return 0;
        }

        void echo()
        {
            incoming_ethernet_frame(sent[0 .. sent_length], getTime());
        }

        void limit(ushort value)
        {
            set_l2mtu(value);
        }

        void rate(ulong value)
        {
            set_link_speed(value);
        }

        override CompletionStatus shutdown()
            => hold_shutdown ? CompletionStatus.continue_ : super.shutdown();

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
        ubyte[64] sent;
        size_t sent_length;
        uint sends;
        bool has_carrier = true;
        bool hold_shutdown;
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

    // a member still shutting down is not claimed again
    b.limit(1300);
    b.hold_shutdown = true;
    b.destroy();
    TestPort c = Collection!TestPort().create("lag-test-c");
    assert(!(b.flags & ObjectFlags.slave) && lag.l2mtu == a.l2mtu);
    b.hold_shutdown = false;
    Collection!BaseInterface().update_all();
    b = Collection!TestPort().create("lag-test-b");
    Collection!BaseInterface().update_all();
    assert((b.flags & ObjectFlags.slave) && lag.l2mtu == a.l2mtu);

    // only the active member's speed counts
    a.rate(1000);
    b.rate(100);
    assert(carries("lag-test-a") && lag.tx_link_speed == 1000 && lag.rx_link_speed == 1000);
    a.rate(10);
    assert(lag.tx_link_speed == 10 && lag.link_up);

    b.limit(1300);
    b.disabled = true;
    assert(lag.l2mtu == 1300 && carries("lag-test-a"));

    static if (has!"bridge")
    {
        import router.iface.bridge : BridgeInterface, BridgePort;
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

    TestPort[3] ports = [a, b, c];
    TestPort send_flow(ubyte host, ubyte port, bool fragment = false, size_t options = 0, size_t payload = 4)
    {
        ubyte[28] datagram = [0x45, 0, 0, 0, 0, 0, 0, 0, 64, 17, 0, 0, 10, 0, 0, 1, 10, 0, 0, host, 0, 0, 0, 0, 0, 0, 0, 0];
        datagram[0] += options / 4;
        datagram[6] = fragment ? 0x20 : 0;
        datagram[21 + options] = port;
        uint[3] before = [a.sends, b.sends, c.sends];
        lag.send(peer, datagram[0 .. 20 + options + payload], EtherType.ip4);
        TestPort sender;
        foreach (i, p; ports)
        {
            if (p.sends == before[i])
                continue;
            assert(!sender && p.sends == before[i] + 1);
            sender = p;
        }
        assert(sender);
        return sender;
    }
    uint on_a = 0;
    foreach (ubyte i; 0 .. 16)
    {
        TestPort sender = send_flow(2, cast(ubyte)(i * 2));
        on_a += sender is a;
        assert(send_flow(2, cast(ubyte)(i * 2)) is sender);
        assert(send_flow(2, cast(ubyte)(i * 2), false, 4) is sender);

        // without ports the addresses decide
        sender = send_flow(i, 0, true);
        assert(send_flow(i, 9, true) is sender);
        assert(send_flow(i, 0, false, 0, 0) is sender);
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
        assert(send_flow(2, i) is b);
    a.plug(true);
    assert(lag.active.length == 2);

    // losing one of three members moves only its own flows
    assert(lag.interfaces(a, b, c) is null);
    Collection!BaseInterface().update_all();
    Collection!BaseInterface().update_all();
    a.rate(1);
    b.rate(10);
    c.rate(100);
    assert(lag.active.length == 3 && lag.tx_link_speed == 111 && lag.rx_link_speed == 111);
    TestPort[32] senders;
    uint[3] flows;
    foreach (ubyte i; 0 .. 32)
    {
        senders[i] = send_flow(2, i);
        foreach (j, p; ports)
            flows[j] += senders[i] is p;
    }
    assert(flows[0] && flows[1] && flows[2]);
    b.plug(false);
    assert(lag.active.length == 2 && lag.link_up && lag.tx_link_speed == 101);
    foreach (ubyte i; 0 .. 32)
        assert(send_flow(2, i) is (senders[i] is b ? c : senders[i]));
    b.plug(true);
    assert(lag.tx_link_speed == 111);
    foreach (ubyte i; 0 .. 32)
        assert(send_flow(2, i) is senders[i]);

    lag.mode = LAGMode.failover;
    assert(carries("lag-test-a") && lag.link_up);

    static if (has!"bridge" && has!"eth_switch")
    {
        // a switch under the bridge regroups its ports whenever the sole active member changes
        static struct Watcher
        {
        nothrow @nogc:
            LAGInterface lag;
            BaseInterface[4] seen;
            uint count;

            void regroup(BridgeInterface)
            {
                seen[count++ % 4] = lag.sole_active;
            }
        }
        Watcher watcher = Watcher(lag);
        auto bridge = Collection!BridgeInterface().create("lag-test-bridge");
        lag.set_master(ObjectRef!BaseInterface(bridge), 0);
        auto previous = g_bridge_ports_changed;
        g_bridge_ports_changed = &watcher.regroup;
        a.plug(false);
        lag.mode = LAGMode.balanced;
        b.plug(false);
        g_bridge_ports_changed = previous;
        assert(watcher.count == 3 && watcher.seen[0] is b && !watcher.seen[1] && watcher.seen[2] is c);
        lag.set_master(ObjectRef!BaseInterface.init, 0);
        bridge.destroy();
    }

    lag.destroy();
    assert(!(a.flags & ObjectFlags.slave));

    // VLANs and other LAGs are members like any other
    a.plug(true);
    b.plug(true);
    c.plug(false);
    VLANInterface a20 = Collection!VLANInterface().create("lag-test-a20");
    VLANInterface b30 = Collection!VLANInterface().create("lag-test-b30");
    VLANInterface top = Collection!VLANInterface().create("lag-test-top");
    LAGInterface inner = Collection!LAGInterface().create("lag-test-inner");
    LAGInterface outer = Collection!LAGInterface().create("lag-test-outer");
    assert(a20.iface(a) is null && a20.vlan(20) is null);
    assert(b30.iface(b) is null && b30.vlan(30) is null);
    assert(inner.interfaces(a20, b30) is null);
    assert(outer.interfaces(inner, c) is null);
    assert(top.iface(outer) is null && top.vlan(40) is null);
    foreach (i; 0 .. 5)
        Collection!BaseInterface().update_all();
    c.plug(true);
    assert(top.running && top.link_up && outer.sole_active is a20);
    assert(inner.l2mtu == 1396 && top.l2mtu == 1392);
    b.limit(1300);
    assert(top.l2mtu == 1292);

    a_sends = a.sends;
    top.send(peer, "hello", EtherType.ip4);
    immutable ubyte[10] tags = [0x81, 0, 0, 20, 0x81, 0, 0, 40, 0x08, 0];
    assert(a.sends == a_sends + 1 && a.sent_from == outer.mac && a.sent[12 .. 22] == tags[]);
    received = top.rx_packets;
    a.echo();
    assert(top.rx_packets == received + 1);

    // failover inside announces the outer address too
    a.plug(false);
    assert(outer.sole_active is b30 && outer.link_up && b.sent_from == outer.mac);
    a.plug(true);

    assert(inner.interfaces(outer) !is null);
    assert(inner.interfaces(top) !is null);
    assert(b30.iface(top) !is null && b30.iface is b);

    // a member that a rename turns into a loop stays out
    TestPort gone = Collection!TestPort().create("lag-test-gone");
    LAGInterface ring = Collection!LAGInterface().create("lag-test-ring");
    assert(ring.interfaces(gone) is null);
    gone.destroy();
    Collection!BaseInterface().update_all();
    VLANInterface late = Collection!VLANInterface().create("lag-test-late");
    assert(late.iface(ring) is null && late.vlan(50) is null);
    assert(late.name("lag-test-gone") is null && ring._members[0].get is late);
    foreach (i; 0 .. 4)
        Collection!BaseInterface().update_all();
    assert(!late.running && !(late.flags & ObjectFlags.slave));
    late.destroy();
    ring.destroy();

    static if (has!"bridge")
    {
        // the bridge need not exist yet
        BridgePort top_port = Collection!BridgePort().alloc("lag-test-top-port");
        assert(top_port.bridge("lag-test-loop") is null && top_port.interface_name("lag-test-top") is null);
        Collection!BridgePort().add(top_port);
        auto loop = Collection!BridgeInterface().create("lag-test-loop");
        assert(b30.iface(loop) !is null);
        assert(inner.interfaces(loop) !is null);
        LAGInterface over = Collection!LAGInterface().create("lag-test-over");
        assert(over.interfaces(loop) is null);
        BridgePort over_port = Collection!BridgePort().alloc("lag-test-over-port");
        assert(over_port.bridge("lag-test-loop") is null && over_port.interface_name("lag-test-over") !is null);
        free(over_port);
        over.destroy();
        Collection!BridgePort().remove(top_port);
        free(top_port);
        loop.destroy();
    }

    static if (has!"bridge" && has!"eth_switch")
    {
        // a change inside a nested LAG reaches the bridge
        bridge = Collection!BridgeInterface().create("lag-test-nested");
        outer.set_master(ObjectRef!BaseInterface(bridge), 0);
        watcher = Watcher(outer);
        g_bridge_ports_changed = &watcher.regroup;
        inner.mode = LAGMode.balanced;
        assert(outer.several_active);
        b.plug(false);
        a.plug(false);
        g_bridge_ports_changed = previous;
        assert(!outer.several_active && !watcher.seen[0] && watcher.seen[1] is a20 && !watcher.seen[2]);
        assert(watcher.count == 4 && watcher.seen[3] is c);
        outer.set_master(ObjectRef!BaseInterface.init, 0);
        bridge.destroy();
    }

    top.destroy();
    outer.destroy();
    inner.destroy();
    a20.destroy();
    b30.destroy();
    a.destroy();
    b.destroy();
    c.destroy();
    Collection!BaseInterface().update_all();
}
