module protocol.snmp;

version (snmp):

import manager;
import manager.collection;
import manager.console;
import manager.plugin;

public import protocol.snmp.asn1;
public import protocol.snmp.oid;
public import protocol.snmp.pdu;
public import protocol.snmp.client;
public import protocol.snmp.agent;

nothrow @nogc:


struct SNMPModule
{
    mixin DeclareStaticModule!"protocol.snmp";
nothrow @nogc:

    static void init()
    {
        g_app.register_enum!SNMPVersion();

        g_app.console.register_collection!SNMPClient();
        g_app.console.register_collection!SNMPAgent();
    }

    static void update()
    {
        Collection!SNMPClient().update_all();
        Collection!SNMPAgent().update_all();
    }
}
