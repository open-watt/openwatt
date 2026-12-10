module driver.sfp;

version (sfp):

import manager;
import manager.plugin;

import router.iface.sfp;

version (Windows)
    alias SFPPort = SFPInterface;
else version (linux)
    alias SFPPort = SFPInterface;
else
{
    import driver.ethernet : has_builtin_ethernet;
    static if (has_builtin_ethernet)
    {
        import driver.baremetal.sfp : BuiltinSFP;
        alias SFPPort = BuiltinSFP;
    }
    else
        alias SFPPort = SFPInterface;
}

nothrow @nogc:


struct SFPModule
{
    mixin DeclareStaticModule!"driver.sfp";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!SFPPort();
        SFPInterface.init_doorbell();
        g_app.console.register_collection!SFPBinding();
    }
}
