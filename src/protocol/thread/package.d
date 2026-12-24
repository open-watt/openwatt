module protocol.thread;

version (thread):

import manager;
import manager.plugin;

public import protocol.thread.iface;

nothrow @nogc:


struct ThreadModule
{
    mixin DeclareStaticModule!"protocol.thread";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!ThreadInterface();
    }
}
