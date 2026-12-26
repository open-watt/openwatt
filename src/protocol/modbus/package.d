module protocol.modbus;

version (modbus_iface):

import urt.map;
import urt.mem;
import urt.meta.nullable;
import urt.string;

import manager;
import manager.collection;
import manager.console.session;
import manager.plugin;

import protocol.modbus.iface;

import router.iface;

nothrow @nogc:


struct ServerMap
{
    String name;
    ubyte local_address;
    ubyte universal_address;
    ModbusInterface iface;
    String profile;
    String model;
}

struct ModbusProtocolModule
{
    mixin DeclareStaticModule!"protocol.mb";
    static __gshared ModbusProtocolModule module_state;
nothrow @nogc:

    Map!(ubyte, ServerMap) remote_servers;
    ubyte[32] _address_in_use;

    void init()
    {
        register_packet_codec!ModbusFrame();

        g_app.register_enum!ModbusProtocol();
        g_app.console.register_collection!ModbusInterface();

        // TODO: should we relocate this command?
        g_app.console.register_command!(remote_server_add, "add")("/interface/modbus/remote-server", &this);
    }

    final ServerMap* find_server_by_name(const(char)[] name)
    {
        foreach (ref map; remote_servers.values)
        {
            if (map.name[] == name)
                return &map;
        }
        return null;
    }

    final ServerMap* find_server_by_local_address(ubyte local_address, BaseInterface iface)
    {
        foreach (ref map; remote_servers.values)
        {
            if (map.local_address == local_address && map.iface is iface)
                return &map;
        }
        return null;
    }

    final ServerMap* find_server_by_universal_address(ubyte universal_address)
    {
        return universal_address in remote_servers;
    }

    // Address space layout:
    //   1-199:   device addresses, allocated low-to-high (stable across restarts via startup.conf replay order)
    //   200-239: ephemeral addresses (clients, master proxies), allocated high-to-low
    //   240-247: reserved for factory-assigned high addresses on end-devices

    final ubyte allocate_universal_address(ubyte preferred = 0, bool ephemeral = false)
    {
        if (ephemeral)
        {
            for (uint candidate = 239; candidate >= 200; --candidate)
            {
                if (_try_claim(cast(ubyte)candidate))
                    return cast(ubyte)candidate;
            }
            assert(false, "No available ephemeral addresses!");
        }

        // device allocation: try the preferred address first (typically the bus-local address)
        if (preferred >= 1 && preferred <= 247 && _try_claim(preferred))
            return preferred;

        // fall back to scanning the device range
        for (uint candidate = 1; candidate < 200; ++candidate)
        {
            if (_try_claim(cast(ubyte)candidate))
                return cast(ubyte)candidate;
        }
        assert(false, "No available device addresses!");
    }

    void release_universal_address(ubyte addr)
    {
        _address_in_use[addr / 8] &= ~cast(ubyte)(1 << (addr % 8));
    }

    bool try_claim_universal_address(ubyte addr)
    {
        return _try_claim(addr);
    }

    private bool _try_claim(ubyte addr)
    {
        if (addr in remote_servers || (_address_in_use[addr / 8] & (1 << (addr % 8))))
            return false;
        _address_in_use[addr / 8] |= cast(ubyte)(1 << (addr % 8));
        return true;
    }

    final ServerMap* add_remote_server(const(char)[] name, ModbusInterface iface, ubyte address, const(char)[] profile, const(char)[] model, ubyte universal_address = 0)
    {
        import urt.mem.temp : tconcat;

        if (!name)
            name = tconcat(iface.name[], '.', address);

        if (!universal_address)
            universal_address = allocate_universal_address(0, true);
        else
        {
            assert(universal_address !in remote_servers, "Universal address already in use.");
            _address_in_use[universal_address / 8] |= cast(ubyte)(1 << (universal_address % 8));
        }

        ServerMap map;
        map.name = name.make_string();
        map.local_address = address;
        map.universal_address = universal_address;
        map.iface = iface;
        map.profile = profile ? profile.make_string() : String();
        map.model = model.make_string();

        remote_servers[universal_address] = map;

        import urt.log;
        log_infof(ModuleName, "create modbus server '{0}' uid: {1}  at-interface: {2}({3})", map.name, map.universal_address, iface.name, map.local_address);

        return universal_address in remote_servers;
    }

    void remote_server_add(Session session, const(char)[] name, const(char)[] _interface, ubyte address, Nullable!(const(char)[]) profile, Nullable!(const(char)[]) model, Nullable!ubyte universal_address)
    {
        if (!_interface)
        {
            session.write_line("Interface must be specified.");
            return;
        }
        if (!address)
        {
            session.write_line("Local address must be specified.");
            return;
        }

        BaseInterface iface = Collection!BaseInterface().get(_interface);
        if (!iface)
        {
            session.write_line("Interface '", _interface, "' not found.");
            return;
        }
        ModbusInterface modbus_interface = dyn_cast!ModbusInterface(iface);
        if (!modbus_interface)
        {
            session.write_line("Interface '", _interface, "' is not a modbus interface.");
            return;
        }

        if (universal_address)
        {
            ServerMap* t = universal_address.value in remote_servers;
            if (t)
            {
                session.write_line("Universal address '", universal_address.value, "' already in use by '", t.name, "'.");
                return;
            }
        }

        add_remote_server(name, modbus_interface, address, profile ? profile.value : null, model ? model.value : null, universal_address ? universal_address.value : 0);
    }

}
