module protocol.tesla.twc;

version (tesla_twc):

import manager;
import manager.collection;
import manager.plugin;

import protocol.tesla.twc.binding;
import protocol.tesla.twc.iface;
import protocol.tesla.twc.master;
import protocol.tesla.twc.message;

import router.iface;

nothrow @nogc:


struct TeslaTWCModule
{
    mixin DeclareStaticModule!"protocol.tesla.twc";
    static __gshared TeslaTWCModule module_state;
nothrow @nogc:

    void init()
    {
        register_packet_codec!TWCFrame();
        g_app.register_enum!(TeslaTWCMaster.ChargerState)();
        g_app.register_enum!TWCState();

        g_app.console.register_collection!TeslaInterface();
        g_app.console.register_collection!TeslaTWCMaster();
        g_app.console.register_collection!TeslaTWCBinding();
    }

    void update()
    {
        Collection!TeslaTWCMaster().update_all();
    }
}
