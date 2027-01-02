module driver.baremetal.eth_switch;

version (eth_switch):

import urt.driver.ethernet;


// Falls back to standalone ports. A switch that refuses those too may still forward as before, so the domains stay as they are.
bool write_port_groups(ubyte[] groups, ubyte*[] domains, ubyte domain, scope bool delegate(const(ubyte)[] groups) nothrow @nogc write) nothrow @nogc
{
    if (!write(groups))
    {
        groups[] = 0;
        if (!write(groups))
            return false;
    }
    foreach (i, group; groups)
    {
        if (domains[i])
            *domains[i] = group ? domain : 0;
    }
    return true;
}


static if (num_ethernet > 0)
{

import urt.array;
import urt.mem.temp;
import urt.meta : AliasSeq;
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
                                 Prop!("port-names", port_names));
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

protected:

    override CompletionStatus startup()
    {
        immutable mac = mac_resolve(_device[], true);
        if (mac >= num_ethernet)
            return fail("no such device");
        immutable count = eth_ports(mac);
        assert(count <= max_ports);
        if (count < 2)
            return fail("device is not a switch");
        if (_port_names.length > count)
            return fail("more port names than ports");

        BuiltinEthernet[max_ports] ports;
        foreach (i; 0 .. count)
        {
            const(char)[] n = port_name(i);
            if (!n.length)
                return fail("port name is empty");
            if (const(char)[] error = check_name(n))
                return fail(error);
            foreach (k; 0 .. i)
            {
                if (port_name(k) == n)
                    return fail("port name repeated");
            }
            if (BaseInterface existing = Collection!BaseInterface().get(n))
            {
                immutable owned = port_index(_ports, existing);
                if (owned == max_ports)
                    return fail("port name in use");
                ports[i] = _ports[owned];
            }
        }
        foreach (other; Collection!EthSwitch().values)
        {
            if (other !is this && other._bound && other._mac == mac)
                return fail("device in use by another switch");
        }

        foreach (port; _ports)
        {
            if (port && port_index(ports, port) == max_ports)
                destroy_port(port);
        }
        _ports = ports;
        _mac = mac;
        _bound = true;
        String device_name = _device ? _device : eth_name(mac).make_string();
        foreach (i, ref port; _ports[0 .. count])
        {
            immutable create = !port;
            if (create)
            {
                port = Collection!BuiltinEthernet().alloc(port_name(i));
                if (!port)
                    return fail("port name in use");
                port.subscribe(&port_state_change);
            }
            port.bind_switch_port(device_name, cast(ubyte)i);
            if (create)
                Collection!BuiltinEthernet().add(port);
        }
        if (!program_groups(true))
            return fail("switch refused its port groups");
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_bound)
        {
            program_groups(false);
            foreach (port; _ports)
            {
                if (port)
                    port.unbind_switch_port();
            }
            _bound = false;
        }
        return CompletionStatus.complete;
    }

private:
    enum max_ports = 8;

    Array!String _port_names;
    String _device;
    BuiltinEthernet[max_ports] _ports;
    ubyte _mac;
    bool _bound;

    const(char)[] port_name(size_t i) const
        => i < _port_names.length ? _port_names[i][] : tconcat(name[], '-', i + 1);

    // Out of line: the optimiser copies these into every step of the loops over the ports.
    pragma(inline, false)
    static size_t port_index(ref const BuiltinEthernet[max_ports] ports, const BaseInterface iface)
    {
        foreach (i, port; ports)
        {
            if (port && port is iface)
                return i;
        }
        return max_ports;
    }

    pragma(inline, false)
    void destroy_port(BuiltinEthernet port)
    {
        port.unsubscribe(&port_state_change);
        port.destroy();
    }

    void own_state_change(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.destroyed)
            return;
        foreach (ref port; _ports)
        {
            if (port)
                destroy_port(port);
            port = null;
        }
    }

    void port_state_change(ActiveObject object, StateSignal signal)
    {
        if (signal != StateSignal.destroyed)
            return;
        foreach (ref port; _ports)
        {
            if (port is object)
                port = null;
        }
        if (_bound)
            restart_deferred();
    }

    CompletionStatus fail(const(char)[] reason)
    {
        _fail_reason = reason;
        return CompletionStatus.error;
    }

    bool program_groups(bool offload)
    {
        ubyte[max_ports] buffer;
        ubyte[] groups = buffer[0 .. eth_ports(_mac)];
        ubyte*[max_ports] domains;
        static if (has!"bridge")
        {
            foreach (bridge; Collection!BridgeInterface().values)
            {
                bool offloadable = offload && bridge.running && !bridge.software_only;
                // The chip floods reports, and a host that hears another's withholds its own
                version (bridge_snooping)
                    offloadable = offloadable && !bridge.igmp_snooping;
                ubyte group;
                foreach (i; 0 .. bridge.member_count)
                {
                    immutable index = port_index(_ports, bridge.member_iface(i));
                    if (index == max_ports)
                        continue;
                    domains[index] = &bridge.member_port(i).hw_domain;
                    if (!offloadable)
                        continue;
                    if (!group)
                        group = cast(ubyte)(index + 1);
                    groups[index] = group;
                }
            }
        }

        return write_port_groups(groups, domains[], cast(ubyte)(_mac + 1), &write_groups);
    }

    bool write_groups(const(ubyte)[] groups)
    {
        if (eth_set_port_groups(_mac, groups).succeeded)
            return true;
        log.warning("switch refused its port groups");
        return false;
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
            g_bridge_ports_changed = &regroup;
            register_object_state_handler(&on_object_state);
        }
    }

    void update()
    {
        Collection!EthSwitch().update_all();
    }

private:

    static if (has!"bridge")
    {
        void regroup(BridgeInterface)
        {
            foreach (s; Collection!EthSwitch().values)
            {
                if (s.running && !s.program_groups(true))
                    s.restart_deferred();
            }
        }

        void on_object_state(ActiveObject object, StateSignal signal)
        {
            auto bridge = dyn_cast!BridgeInterface(object);
            if (bridge && lifecycle_signal(signal))
                regroup(bridge);
        }
    }
}

}
