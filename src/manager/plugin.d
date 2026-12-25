module manager.plugin;

import manager.features;

nothrow:

version (unittest) enum has_application_shutdown = true;
else version (Embedded) enum has_application_shutdown = false;
else enum has_application_shutdown = true;

enum ModulePhase : ubyte
{
    pre_init,
    init,
    post_init,
    pre_update,
    update,
    post_update,
    deinit,
}

alias ModuleHook = void function() nothrow @nogc;
alias ModuleQuery = bool function() nothrow @nogc;

struct ModuleRegistration
{
    string name;
    void* state;
    ModuleHook[has_application_shutdown ? ModulePhase.max + 1 : ModulePhase.deinit] hooks;
    static if (has_application_shutdown)
        ModuleQuery busy;

    void run(ModulePhase phase) const nothrow @nogc
    {
        if (auto hook = hooks[phase])
            invoke(hook);
    }

    void invoke(ModuleHook hook) const nothrow @nogc
    {
        if (state)
        {
            void delegate() nothrow @nogc dg;
            dg.ptr = cast(void*)state;
            dg.funcptr = hook;
            dg();
        }
        else
            hook();
    }

    static if (has_application_shutdown)
    bool is_busy() const nothrow @nogc
    {
        if (!busy)
            return false;
        if (!state)
            return busy();
        bool delegate() nothrow @nogc dg;
        dg.ptr = cast(void*)state;
        dg.funcptr = busy;
        return dg();
    }
}

mixin template DeclareStaticModule(string name)
{
    enum string ModuleName = name;
    enum is_static_module = true;
    import urt.log : Log;
    alias log = Log!name;
}

__gshared const(ModuleRegistration[]) registrations = collect_modules();

void run_module_phase(ModulePhase phase, scope const(ModuleRegistration)[] modules = registrations) nothrow @nogc
{
    foreach (ref entry; modules)
        entry.run(phase);
}

static if (has_application_shutdown)
bool any_module_busy(scope const(ModuleRegistration)[] modules = registrations) nothrow @nogc
{
    foreach (ref entry; modules)
        if (entry.is_busy())
            return true;
    return false;
}

static assert(module_names_unique(registrations), "Duplicate module name");

private:

bool module_names_unique(scope const ModuleRegistration[] modules)
{
    foreach (i, ref module_; modules)
        foreach (ref previous; modules[0 .. i])
            if (module_.name == previous.name)
                return false;
    return true;
}

ModuleRegistration[] collect_modules()
{
    ModuleRegistration[] result;
    import manager.fs, manager.log, manager.cron, manager.object_signal, manager.panel, manager.record;
    result ~= collect_module!(manager.fs)();
    result ~= collect_module!(manager.log)();
    result ~= collect_module!(manager.cron)();
    result ~= collect_module!(manager.object_signal)();
    result ~= collect_module!(manager.panel)();
    result ~= collect_module!(manager.record)();
    static if (has!"sync")
    {
        import manager.sync, manager.sync.discovery, manager.sync.peering;
        result ~= collect_module!(manager.sync)();
        result ~= collect_module!(manager.sync.discovery)();
        result ~= collect_module!(manager.sync.peering)();
    }

    version (NoIDFLog) {}
    else version (ESP8266) {}
    else version (Espressif)
    {
        import driver.esp32.idf_log_bridge;
        result ~= collect_module!(driver.esp32.idf_log_bridge)();
    }

    import router.port;
    result ~= collect_module!(router.port)();

    version (ui)
    {
        import apps.ui;
        result ~= collect_module!(apps.ui)();
    }
    version (Guition4848S040)
    {
        version (touch_gt911)
        {
            import driver.boards.guition_touch;
            result ~= collect_module!(driver.boards.guition_touch)();
        }
        version (display_guition_rgb)
        {
            import driver.boards.guition_4848s040;
            result ~= collect_module!(driver.boards.guition_4848s040)();
        }
    }
    version (SmartEVSE)
    {
        import driver.boards.smartevse;
        result ~= collect_module!(driver.boards.smartevse)();
    }

    version (routerboot)
    {
        import driver.boards.routerboot;
        result ~= collect_module!(driver.boards.routerboot)();
    }

    version (HapAc2)
    {
        import driver.boards.hap_ac2;
        result ~= collect_module!(driver.boards.hap_ac2)();
    }

    version (HapAx2)
    {
        import driver.boards.hap_ax2;
        result ~= collect_module!(driver.boards.hap_ax2)();
    }

    version (linux)
    {
        import driver.linux.fdwatch;
        result ~= collect_module!(driver.linux.fdwatch)();
        import driver.linux.netlink;
        result ~= collect_module!(driver.linux.netlink)();
        import driver.linux.netlink_write;
        result ~= collect_module!(driver.linux.netlink_write)();
        version (KernelMirror)
        {
            import driver.linux.bridge;
            result ~= collect_module!(driver.linux.bridge)();
            import driver.linux.netlink_dump;
            result ~= collect_module!(driver.linux.netlink_dump)();
        }
    }

    static if (has!"pcap_binary")
    {
        import router.pcap;
        result ~= collect_module!(router.pcap)();
    }

    import router.stream, router.stream.usb_serial;
    result ~= collect_module!(router.stream)();
    result ~= collect_module!(router.stream.bridge)();
    version (Embedded) {}
    else
        result ~= collect_module!(router.stream.console)();
    result ~= collect_module!(router.stream.duplex)();
    static if (has!"fs")
        result ~= collect_module!(router.stream.file)();
    result ~= collect_module!(router.stream.memory)();
    static if (has!"serial")
        result ~= collect_module!(router.stream.serial)();
    result ~= collect_module!(router.stream.usb_serial)();

    import manager.console.session;
    result ~= collect_module!(manager.console.session)();

    import router.iface;
    result ~= collect_module!(router.iface)();
    static if (has!"bridge")
        result ~= collect_module!(router.iface.bridge)();
    import router.iface.i2c, router.iface.wifi_ap;
    result ~= collect_module!(router.iface.i2c)();
    result ~= collect_module!(router.iface.wifi)();
    result ~= collect_module!(router.iface.wifi_ap)();
    static if (has!"wpan")
        result ~= collect_module!(router.iface.wpan)();
    version (BL808)
    {
        import driver.bl808.xram;
        result ~= collect_module!(driver.bl808.xram)();
    }

    import driver.ethernet, driver.wifi, driver.wpan;
    static if (has!"ethernet")
        result ~= collect_module!(driver.ethernet)();
    result ~= collect_module!(driver.wifi)();
    static if (has!"wpan" && is(WpanModule))
        result ~= collect_module!(driver.wpan)();

    import driver.sfp;
    result ~= collect_module!(driver.sfp)();

    import driver.power.regulator, driver.rtc.pcf85063;
    result ~= collect_module!(driver.power.regulator)();
    result ~= collect_module!(driver.rtc.pcf85063)();

    import driver.ble, driver.can;
    import protocol.ble, protocol.can, protocol.cpc, protocol.dhcp, protocol.dns, protocol.esphome, protocol.ezsp,
           protocol.goodwe, protocol.gpio, protocol.http, protocol.http.binding, protocol.ip, protocol.modbus,
           protocol.mqtt, protocol.ntp, protocol.obd, protocol.ppp, protocol.spinel, protocol.tls,
           protocol.zigbee;
    result ~= collect_module!(protocol.ble)();
    static if (is(BLEDriverModule))
        result ~= collect_module!(driver.ble)();
    result ~= collect_module!(protocol.can)();
    static if (is(CANDriverModule))
        result ~= collect_module!(driver.can)();
    result ~= collect_module!(protocol.cpc)();
    result ~= collect_module!(protocol.dhcp)();
    result ~= collect_module!(protocol.dns)();
    static if (has!"mdns")
    {
        import protocol.dns.mdns;
        result ~= collect_module!(protocol.dns.mdns)();
    }
    result ~= collect_module!(protocol.esphome)();
    result ~= collect_module!(protocol.ezsp)();
    result ~= collect_module!(protocol.goodwe)();
    result ~= collect_module!(protocol.gpio)();
    result ~= collect_module!(protocol.http)();
    result ~= collect_module!(protocol.http.binding)();
    result ~= collect_module!(protocol.ip)();
    result ~= collect_module!(protocol.modbus)();
    result ~= collect_module!(protocol.mqtt)();
    result ~= collect_module!(protocol.ntp)();
    result ~= collect_module!(protocol.obd)();
    result ~= collect_module!(protocol.ppp)();
//    result ~= collect_module!(protocol.snmp)();
    result ~= collect_module!(protocol.spinel)();
    static if (has!"telnet")
    {
        import protocol.telnet;
        result ~= collect_module!(protocol.telnet)();
    }
    static if (has!"tesla_twc" || has!"tesla_vehicle")
    {
        import protocol.tesla;
        result ~= collect_module!(protocol.tesla)();
    }
    result ~= collect_module!(protocol.zigbee)();
    result ~= collect_module!(protocol.tls)();

    import apps.api, apps.automation, apps.energy, apps.ota;
    result ~= collect_module!(apps.api)();
    result ~= collect_module!(apps.automation)();
    result ~= collect_module!(apps.energy)();
    result ~= collect_module!(apps.ota)();
    return result;
}


ModuleRegistration[] collect_module(alias mod)()
{
    ModuleRegistration[] result;
    static foreach (m; __traits(allMembers, mod))
    {{
        static if (is(__traits(getMember, mod, m) == struct))
        {
            alias T = __traits(getMember, mod, m);
            static if (__traits(hasMember, T, "is_static_module"))
                result ~= describe_static_module!T();
        }
    }}
    return result;
}

ModuleRegistration describe_static_module(T)()
{
    ModuleRegistration result;
    result.name = T.ModuleName;
    enum stateful = __traits(hasMember, T, "module_state");
    static if (stateful)
    {
        static assert(is(typeof(T.module_state) == T));
        static assert(__traits(isZeroInit, T), T.stringof ~ " state must be zero-initialized");
        result.state = cast(void*)&T.module_state;
    }

    static foreach (phase; __traits(allMembers, ModulePhase))
    {{
        static if ((has_application_shutdown || phase != "deinit") &&
                   __traits(hasMember, T, phase) && __traits(compiles, &__traits(getMember, T, phase)))
        {
            alias hook = __traits(getMember, T, phase);
            static assert(__traits(isStaticFunction, hook) != stateful,
                T.stringof ~ "." ~ phase ~ " must match the module's state");
            result.hooks[__traits(getMember, ModulePhase, phase)] = &hook;
        }
    }}
    static if (has_application_shutdown && __traits(hasMember, T, "busy"))
    {
        static assert(__traits(isStaticFunction, T.busy) != stateful, T.stringof ~ ".busy must match the module's state");
        result.busy = &T.busy;
    }
    return result;
}

unittest
{
    static struct Stateful
    {
    nothrow @nogc:
        int count;
        void update() { ++count; }
    }

    static struct Stateless
    {
    nothrow @nogc:
        static __gshared int count;
        static void update() { ++count; }
    }

    Stateful state;
    ModuleRegistration entry;
    entry.state = &state;
    entry.hooks[ModulePhase.update] = &Stateful.update;
    entry.run(ModulePhase.pre_init);
    assert(state.count == 0);
    entry.run(ModulePhase.update);
    assert(state.count == 1);

    entry.state = null;
    entry.hooks[ModulePhase.update] = &Stateless.update;
    entry.run(ModulePhase.update);
    assert(Stateless.count == 1);
}
