module driver.baremetal.eth_switch;

version (eth_switch):

import urt.driver.ethernet;
import urt.util : ctz;

import manager.base;
import manager.collection;
import manager.features : has;

import router.iface;
static if (has!"bridge")
    import router.iface.bridge;
static if (has!"lag")
    import router.iface.lag;


bool group_ports(const(BaseInterface)[] ports, ubyte domain, bool offload, scope bool delegate(const(ubyte)[] groups) nothrow @nogc write) nothrow @nogc
{
    ubyte[max_ports] buffer;
    ubyte[] groups = buffer[0 .. ports.length];
    static if (has!"bridge")
    {
        BaseInterface[max_ports] members;
        foreach (bridge; Collection!BridgeInterface().values)
        {
            bool offloadable = offload;
            // The chip floods reports, and a host that hears another's withholds its own
            version (bridge_snooping)
                offloadable = offloadable && !bridge.igmp_snooping;
            uint mask = 0;
            foreach (i; 0 .. bridge.member_count)
            {
                BaseInterface iface = bridge.member_iface(i);
                static if (has!"lag")
                {
                    // The LAG's ports would have to stay standalone, and the ac2's chip drops what a standalone
                    // port receives for an address it learned on a grouped one.
                    auto lag = dyn_cast!LAGInterface(iface);
                    if (lag && lag.several_active)
                        offloadable = false;
                }
                immutable index = jack_index(ports, iface);
                if (index == ports.length || !bridge.chip_forwards(i))
                    continue;
                members[index] = iface;
                mask |= 1u << index;
            }
            if (!offloadable)
                continue;
            for (uint left = mask; left; left &= left - 1)
                groups[ctz(left)] = cast(ubyte)(ctz(mask) + 1);
        }
    }

    if (!write(groups))
    {
        groups[] = 0;
        if (!write(groups))
            return false; // the chip may still forward in its old groups
    }

    static if (has!"bridge")
    {
        foreach (iface; Collection!BaseInterface().values)
        {
            if (iface.hw_domain == domain)
                iface.hw_domain = 0;
        }
        foreach (i, group; groups)
        {
            if (group)
                members[i].hw_domain = domain;
        }
        version (bridge_rstp)
        {
            foreach (bridge; Collection!BridgeInterface().values)
                bridge.ports_regrouped();
        }
    }
    return true;
}

private enum max_ports = 8;

// The port that carries a bridge member's traffic
private size_t jack_index(const(BaseInterface)[] ports, BaseInterface iface) nothrow @nogc
{
    static if (has!"lag")
    {
        if (auto lag = dyn_cast!LAGInterface(iface))
            iface = lag.sole_active;
    }
    return port_index(ports, iface);
}

// Out of line: the optimiser copies these into every step of the loops over the ports.
pragma(inline, false)
private size_t port_index(const(BaseInterface)[] ports, const BaseInterface iface) nothrow @nogc
{
    foreach (i, port; ports)
    {
        if (port && port is iface)
            return i;
    }
    return ports.length;
}


static if (num_ethernet > 0)
{

import urt.array;
import urt.mem.temp;
import urt.meta : AliasSeq;
import urt.string;

import manager;
import manager.console;
import manager.plugin;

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
                immutable owned = port_index(_ports[], existing);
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
            if (port && port_index(ports[], port) == max_ports)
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
    Array!String _port_names;
    String _device;
    BuiltinEthernet[max_ports] _ports;
    ubyte _mac;
    bool _bound;

    const(char)[] port_name(size_t i) const
        => i < _port_names.length ? _port_names[i][] : tconcat(name[], '-', i + 1);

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
        => group_ports(_ports[0 .. eth_ports(_mac)], cast(ubyte)(_mac + 1), offload, &write_groups);

    version (bridge_rstp)
    {
        void flush_port(BaseInterface iface)
        {
            immutable index = jack_index(_ports[], iface);
            if (index == max_ports || eth_flush_addresses(_mac, 1u << index).succeeded)
                return;
            log.warning("switch refused to forget its addresses");
            restart_deferred();
        }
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
            version (bridge_rstp)
                g_bridge_port_flushed = &flush;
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

        version (bridge_rstp)
        {
            void flush(BaseInterface iface)
            {
                foreach (s; Collection!EthSwitch().values)
                {
                    if (s.running)
                        s.flush_port(iface);
                }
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
