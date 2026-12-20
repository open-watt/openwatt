module protocol.thread;

import manager;
import manager.plugin;

public import protocol.thread.iface;
public import protocol.thread.mle;

nothrow @nogc:


struct ThreadProtocolModule
{
    mixin DeclareStaticModule!"protocol.thread";
nothrow @nogc:

    static void init()
    {
        g_app.register_enum!ThreadRole();
        g_app.console.register_collection!ThreadInterface();
    }
}
