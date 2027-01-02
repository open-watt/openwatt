module protocol.dns;

version (dns_server):

import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.string;

import manager;
import manager.collection;
import manager.console.command;
import manager.console.session;
import manager.plugin;

import protocol.dns;
import protocol.dns.server;

nothrow @nogc:


struct NSLookupResult
{
    bool ready;
    // TODO: details...
}

struct DNSModule
{
    mixin DeclareStaticModule!"protocol.dns";
    static __gshared DNSModule module_state;
nothrow @nogc:

    // TODO - DNS/name cache

    void init()
    {
        g_app.console.register_collection!DNSServer();

        g_app.console.register_command!(request, "lookup")("/protocol/dns", &this);
    }

    void update()
    {
        Collection!DNSServer().update_all();
    }


    static final class DNSRequestState : CommandState
    {
    nothrow @nogc:

        CommandCompletionState state = CommandCompletionState.in_progress;

        this(Session session)
        {
            super(session, null);
        }

        ~this()
        {
        }

        override CommandCompletionState update()
        {
            // TODO: how to handle request cancellation? if we bail, then the client will try and call a dead delegate...

            return state;
        }

        override void request_cancel()
        {
            // TODO: how to handle request cancellation? if we bail, then the client will try and call a dead delegate...
        }
    }

    DNSRequestState request(Session session, const(char)[] hostname)
    {
        // try:
        // Local DNS/hostname cache
        // Hosts file
        // DNS servers (or mDNS for .local)
        // LLMNR (if enabled)
        // NBNS broadcast (if NetBIOS over TCP/IP is enabled)
        // WINS (if configured)

        DNSRequestState state = alloc!DNSRequestState(session);
//        c.request(method, uri, &state.response_handler);
        return state;
    }
}
