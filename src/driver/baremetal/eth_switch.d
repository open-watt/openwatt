module driver.baremetal.eth_switch;

version (eth_switch):

import urt.driver.ethernet;

static if (num_ethernet > 0)
{

import urt.array;
import urt.mem.temp;
import urt.meta : AliasSeq;
import urt.result;
import urt.string;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.features : has;
import manager.plugin;

import router.iface;
static if (has!"bridge")
    import router.iface.bridge;

import driver.baremetal.ethernet;

nothrow @nogc:


final class EthSwitch : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("device", device),
                                 Prop!("port-names", port_names),
                                 Prop!("flush-failures", flush_failures, "status", "d"));
nothrow @nogc:

    ~this() {}

    enum type_name = "switch";
    enum path = "/interface/switch";
    enum collection_id = CollectionType.eth_switch;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!EthSwitch, id, flags);
        subscribe(&own_state_change);
    }

    String device() const pure
        => _device;
    void device(String value)
    {
        if (_device != value)
        {
            _device = value;
            restart();
        }
        mark_set!(typeof(this), "device")();
    }

    const(char)[][] port_names() const
    {
        auto names = talloc_array!(const(char)[])(_port_names.length);
        foreach (i, ref n; _port_names[])
            names[i] = n[];
        return names;
    }
    void port_names(String[] value)
    {
        if (_port_names[] != value)
        {
            _port_names.clear();
            foreach (ref n; value)
                _port_names ~= n;
            restart();
        }
        mark_set!(typeof(this), "port-names")();
    }

    uint flush_failures() const
        => _subscribed ? eth_flush_failures(_mac) : 0;

protected:

    override CompletionStatus startup()
    {
        if (id.slot > ubyte.max)
            return fail("too many objects to own ports");
        immutable slot = cast(ubyte)id.slot;
        immutable mac = mac_resolve(_device[], true);
        if (mac >= num_ethernet)
            return fail("no such device");
        immutable count = eth_ports(mac);
        if (count < 2)
            return fail("device is not a switch");
        if (count > max_ports)
            return fail("device has too many ports");

        foreach (i; 0 .. count)
        {
            const(char)[] n = port_name(i);
            foreach (k; 0 .. i)
            {
                if (port_name(k) == n)
                    return fail("port name repeated");
            }
            BaseInterface existing = Collection!BaseInterface().get(n);
            if (existing && !owned(existing))
                return fail("port name in use");
        }
        foreach (port; Collection!BuiltinEthernet().values)
        {
            if (port.switch_slot && port.switch_slot != slot && port.device.length && mac_resolve(port.device[], true) == mac)
                return fail("device in use by another switch");
        }

        String device_name = _device ? _device : eth_name(mac).make_string();
        foreach (i; 0 .. count)
        {
            const(char)[] n = port_name(i);
            BuiltinEthernet port = Collection!BuiltinEthernet().get(n);
            if (port)
            {
                port.bind_switch_port(slot, device_name, cast(ubyte)i);
                continue;
            }
            port = Collection!BuiltinEthernet().alloc(n);
            if (!port)
                return fail("port name in use");
            port.bind_switch_port(slot, device_name, cast(ubyte)i);
            Collection!BuiltinEthernet().add(port);
        }
        foreach (port; Collection!BuiltinEthernet().values)
        {
            if (port.switch_slot != slot)
                continue;
            if (port.device.length)
                port.subscribe(&port_state_change);
            else
            {
                port.release_switch_port();
                port.destroy();
            }
        }
        _subscribed = true;
        _mac = mac;
        if (!program_groups(true))
            return fail("switch refused its port groups");
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
            program_groups(false);
        foreach (port; Collection!BuiltinEthernet().values)
        {
            if (port.switch_slot != id.slot)
                continue;
            if (_subscribed)
                port.unsubscribe(&port_state_change);
            if (port.device.length)
                port.unbind_switch_port();
        }
        _subscribed = false;
        return CompletionStatus.complete;
    }

private:
    enum max_ports = 32;

    Array!String _port_names;
    String _device;
    ubyte _mac;
    bool _subscribed;

    const(char)[] port_name(size_t i) const
        => i < _port_names.length ? _port_names[i][] : tconcat(name[], '-', i + 1);

    bool owned(BaseInterface iface) const
    {
        auto port = dyn_cast!BuiltinEthernet(iface);
        return port && port.switch_slot == id.slot;
    }

    // A switch that is stopped or backing off is destroyed without a shutdown.
    void own_state_change(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.destroyed)
            return;
        foreach (port; Collection!BuiltinEthernet().values)
        {
            if (port.switch_slot != id.slot)
                continue;
            if (_subscribed)
                port.unsubscribe(&port_state_change);
            port.release_switch_port();
            port.destroy();
        }
    }

    void port_state_change(ActiveObject object, StateSignal signal)
    {
        if (signal != StateSignal.destroyed)
            return;
        dyn_cast!BuiltinEthernet(object).release_switch_port();
        restart_deferred();
    }

    CompletionStatus fail(const(char)[] reason)
    {
        _fail_reason = reason;
        return CompletionStatus.error;
    }

    bool program_groups(bool offload)
    {
        immutable count = eth_ports(_mac);
        BuiltinEthernet[max_ports] ports;
        ubyte[max_ports] bridge_of, groups;
        foreach (port; Collection!BuiltinEthernet().values)
        {
            if (port.switch_slot == id.slot && port.device.length)
                ports[port.port_index] = port;
        }

        static if (has!"bridge")
        {
            ubyte bridges;
            foreach (bridge; Collection!BridgeInterface().values)
            {
                if (!offload || !bridge.running || bridge.vlan_filtering)
                    continue;
                bool owns;
                foreach (m; 0 .. bridge.member_count)
                {
                    BaseInterface member = bridge.member_iface(m);
                    foreach (i; 0 .. count)
                    {
                        if (member && member is ports[i])
                        {
                            bridge_of[i] = cast(ubyte)(bridges + 1);
                            owns = true;
                        }
                    }
                }
                bridges += owns;
            }
        }

        assign_port_groups(bridge_of[0 .. count], groups[0 .. count]);
        Result applied = eth_set_port_groups(_mac, groups[0 .. count]);
        bool known = true;
        if (!applied)
        {
            groups[0 .. count] = 0;
            if (applied != InternalResult.unsupported)
            {
                log.warning("switch refused the port groups; bridges forward in software");
                known = eth_set_port_groups(_mac, groups[0 .. count]).succeeded;
            }
        }

        static if (has!"bridge")
        {
            foreach (bridge; Collection!BridgeInterface().values)
            {
                foreach (i; 0 .. count)
                {
                    if (ports[i])
                        bridge.set_member_hw_domain(ports[i], groups[i] ? cast(ubyte)id.slot : 0);
                }
            }
        }
        return known;
    }
}


struct EthSwitchModule
{
    mixin DeclareStaticModule!"interface.switch";
    static __gshared EthSwitchModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.console.register_collection!EthSwitch();
        static if (has!"bridge")
        {
            g_bridge_members_changed = &regroup;
            register_object_state_handler(&on_object_state);
        }
    }

    void deinit()
    {
        static if (has!"bridge")
            g_bridge_members_changed = null;
    }

    void update()
    {
        Collection!EthSwitch().update_all();
    }

private:

    static if (has!"bridge")
    {
        void regroup()
        {
            foreach (s; Collection!EthSwitch().values)
            {
                if (s.running && !s.program_groups(true))
                    s.restart_deferred();
            }
        }

        void on_object_state(ActiveObject object, StateSignal signal)
        {
            if (lifecycle_signal(signal) && dyn_cast!BridgeInterface(object))
                regroup();
        }
    }
}

}

void assign_port_groups(scope const(ubyte)[] bridge_of, scope ubyte[] groups) pure nothrow @nogc
{
    foreach (p, bridge; bridge_of)
    {
        size_t first = size_t.max, members;
        foreach (q, other; bridge_of)
        {
            if (other != bridge)
                continue;
            if (first == size_t.max)
                first = q;
            ++members;
        }
        groups[p] = bridge && members > 1 ? cast(ubyte)(first + 1) : 0;
    }
}

unittest
{
    static void check(ubyte[5] bridge_of, ubyte[5] expected)
    {
        ubyte[5] groups = 0xFF;
        assign_port_groups(bridge_of, groups);
        assert(groups == expected);
    }

    check([1, 1, 2, 2, 0], [1, 1, 3, 3, 0]);
    check([1, 0, 2, 2, 1], [1, 0, 3, 3, 1]);
    check([1, 2, 3, 0, 0], [0, 0, 0, 0, 0]);
    check([0, 7, 7, 7, 0], [0, 2, 2, 2, 0]);
    check([4, 4, 4, 4, 4], [1, 1, 1, 1, 1]);
    check([0, 0, 0, 0, 0], [0, 0, 0, 0, 0]);
}
