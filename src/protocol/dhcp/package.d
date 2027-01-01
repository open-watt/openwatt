module protocol.dhcp;

version (dhcp_client) version = DHCP;
version (dhcp_server) version = DHCP;
version (DHCP):

import manager;
import manager.collection;
import manager.console;
import manager.features : has;
import manager.plugin;

import protocol.dhcp.client;
import protocol.dhcp.client6;
import protocol.dhcp.lease;
import protocol.dhcp.option;
import protocol.dhcp.server;
import protocol.dhcp.server_ipv4;

nothrow @nogc:


struct DHCPModule
{
    mixin DeclareStaticModule!"protocol.dhcp";
nothrow @nogc:

    static void init()
    {
        version (dhcp_client)
        {
            g_app.console.register_collection!DHCPClient();
            version (UseInternalIPStack)
            static if (has!"inet6")
                g_app.console.register_collection!DHCP6Client();
        }
        version (dhcp_server)
        {
            g_app.register_enum!DHCPOptionType();
            g_app.console.register_collection!DHCPOption();
            g_app.console.register_collection!DHCPLease();
            g_app.console.register_collection!DHCPServer();
            register_front_end(ipv4_front_end);
        }
    }

    static void update()
    {
        version (dhcp_client)
        {
            Collection!DHCPClient().update_all();
            version (UseInternalIPStack)
            static if (has!"inet6")
                Collection!DHCP6Client().update_all();
        }
        version (dhcp_server)
            Collection!DHCPServer().update_all();
    }
}
