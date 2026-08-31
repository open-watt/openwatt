module protocol.dhcp;

import manager;
import manager.collection;
import manager.console;
import manager.features : has;
import manager.plugin;

import protocol.dhcp.client;
import protocol.dhcp.client6;
import protocol.dhcp.lease;
import protocol.dhcp.lease6;
import protocol.dhcp.option;
import protocol.dhcp.server;
import protocol.dhcp.server6;

nothrow @nogc:


struct DHCPModule
{
    mixin DeclareStaticModule!"protocol.dhcp";
nothrow @nogc:

    static void init()
    {
        g_app.register_enum!DHCPOptionType();

        g_app.console.register_collection!DHCPClient();
        version (UseInternalIPStack)
        static if (has!"inet6")
            g_app.console.register_collection!DHCP6Client();
        g_app.console.register_collection!DHCPOption();
        static if (has!"dhcp_server")
        {
            g_app.console.register_collection!DHCPLease();
            g_app.console.register_collection!DHCPServer();
            version (UseInternalIPStack)
            static if (has!"inet6")
            {
                g_app.console.register_collection!DHCP6Lease();
                g_app.console.register_collection!DHCP6Server();
            }
        }
    }

    static void update()
    {
        Collection!DHCPClient().update_all();
        version (UseInternalIPStack)
        static if (has!"inet6")
            Collection!DHCP6Client().update_all();
        static if (has!"dhcp_server")
        {
            Collection!DHCPServer().update_all();
            version (UseInternalIPStack)
            static if (has!"inet6")
                Collection!DHCP6Server().update_all();
        }
    }
}
