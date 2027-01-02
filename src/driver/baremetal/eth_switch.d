module driver.baremetal.eth_switch;

version (eth_switch):

import urt.attribute : optStrategy;
import urt.driver.ethernet;
import urt.result : InternalResult, Result;
import urt.util : ctz;

import manager.base;
import manager.collection;
import manager.features : has;

import router.iface;
static if (has!"bridge")
    import router.iface.bridge;
static if (has!"lag")
    import router.iface.lag;


@optStrategy("optsize")
bool group_ports(const(BaseInterface)[] ports, ubyte domain, bool offload, scope bool delegate(const(EthSwitchPort)[] settings) nothrow @nogc write) nothrow @nogc
{
    EthSwitchPort[max_ports] buffer;
    EthSwitchPort[] settings = buffer[0 .. ports.length];
    BaseInterface[max_ports] members;
    bool trunked = offload && assign_groups(ports, settings, members, true);
    if (!write(settings))
    {
        // without the trunks the chip may still take the other bridges
        settings[] = EthSwitchPort.init;
        if (trunked)
            assign_groups(ports, settings, members, false);
        if (!trunked || !write(settings))
        {
            settings[] = EthSwitchPort.init;
            if (!write(settings))
                return false; // the chip may still forward in its old groups
        }
    }

    static if (has!"bridge")
    {
        foreach (iface; Collection!BaseInterface().values)
        {
            if (iface.hw_domain == domain)
                iface.hw_domain = 0;
        }
        foreach (i, ref port; settings)
        {
            if (port.group)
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

// Groups the ports of each bridge the chip can forward. Returns whether any LAG became a trunk; unless it may, its bridge
// stays in software.
@optStrategy("optsize")
private bool assign_groups(const(BaseInterface)[] ports, EthSwitchPort[] settings, ref BaseInterface[max_ports] members, bool trunks) nothrow @nogc
{
    bool trunked = false;
    static if (has!"bridge")
    {
        foreach (bridge; Collection!BridgeInterface().values)
        {
            bool offloadable = bridge.running && !bridge.software_only;
            uint mask = 0;
            foreach (i; 0 .. bridge.member_count)
            {
                BaseInterface iface = bridge.member_iface(i);
                immutable carried = carriers(ports, iface);
                immutable several = (carried & (carried - 1)) != 0;
                static if (has!"lag")
                {
                    // The LAG's ports would have to stay standalone, and the ac2's chip drops what a standalone
                    // port receives for an address it learned on a grouped one.
                    auto lag = dyn_cast!LAGInterface(iface);
                    if (lag && lag.several_active && !(several && trunks))
                        offloadable = false;
                }
                mask |= carried;
                for (uint left = carried; left; left &= left - 1)
                {
                    members[ctz(left)] = iface;
                    settings[ctz(left)].trunk = several ? cast(ubyte)(ctz(carried) + 1) : 0;
                }
            }
            for (uint left = mask; left; left &= left - 1)
            {
                ref port = settings[ctz(left)];
                if (offloadable)
                    port.group = cast(ubyte)(ctz(mask) + 1);
                else
                    port.trunk = 0;
                trunked |= port.trunk != 0;
            }
        }
    }
    return trunked;
}

// The ports that carry an interface's traffic, as a mask; none if any of it goes another way
private uint carriers(const(BaseInterface)[] ports, BaseInterface iface) nothrow @nogc
{
    static if (has!"lag")
    {
        if (auto lag = dyn_cast!LAGInterface(iface))
        {
            uint mask = 0;
            auto active = lag.active;
            foreach (ref member; active)
            {
                immutable carried = carriers(ports, member.get);
                if (!carried)
                    return 0;
                mask |= carried;
            }
            return mask;
        }
    }
    immutable index = port_index(ports, iface);
    return index < ports.length ? 1u << index : 0;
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
        String device_name = _device ? _device : eth_switch_name(mac).make_string();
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
            return fail("switch refused its port groups; an ethernet interface may be using it");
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

    bool write_groups(const(EthSwitchPort)[] settings)
    {
        Result result = eth_set_port_groups(_mac, settings);
        // a chip without trunks leaves their bridges to the CPU
        if (result.failed && result != InternalResult.unsupported)
            log.warning("switch refused its port groups");
        {
            import urt.mem.temp : tconcat;
            const(char)[] text = result.succeeded ? "groups" : "groups refused";
            foreach (ref p; settings)
                text = tconcat(text, ' ', p.group);
            text = tconcat(text, " trunks");
            foreach (ref p; settings)
                text = tconcat(text, ' ', p.trunk);
            log.notice(text);
        }
        return result.succeeded;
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
