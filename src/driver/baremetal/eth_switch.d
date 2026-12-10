module driver.baremetal.eth_switch;

version (eth_switch):

import urt.driver.ethernet;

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
import manager.plugin;

import router.iface;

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
        if (id.slot > ubyte.max)
            return fail("too many objects to own ports");
        immutable slot = cast(ubyte)id.slot;
        immutable mac = mac_resolve(_device[], true);
        if (mac >= num_ethernet)
            return fail("no such device");
        immutable count = eth_ports(mac);
        if (count < 2)
            return fail("device is not a switch");
        if (_port_names.length > count)
            return fail("more port names than ports");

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
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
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
    Array!String _port_names;
    String _device;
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
}


struct EthSwitchModule
{
    mixin DeclareStaticModule!"interface.switch";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!EthSwitch();
    }

    static void update()
    {
        Collection!EthSwitch().update_all();
    }
}

}
