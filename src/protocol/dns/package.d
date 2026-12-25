module protocol.dns;

version (dns_client) version = DNS;
version (dns_server) version = DNS;
version (DNS):

import urt.inet;
import urt.mem;
import urt.meta.nullable;

import manager;
import manager.collection;
import manager.console.command;
import manager.console.session;
import manager.console.table : Table, print_table;
import manager.plugin;

import protocol.dns.client;
import protocol.dns.server;
version (fs)
    import protocol.dns.server_hosts;
import protocol.dns.server_names;

nothrow @nogc:


struct DNSModule
{
    mixin DeclareStaticModule!"protocol.dns";
    static __gshared DNSModule module_state;
nothrow @nogc:

    void init()
    {
        version (dns_server)
        {
            g_app.console.register_collection!DNSServer();
            g_app.console.register_collection!DNSStatic();
            version (fs)
                g_app.console.register_collection!DNSHosts();
            g_app.console.register_command!(cache_print, "print")("/protocol/dns/cache", &this);
            g_app.console.register_command!(cache_flush, "flush")("/protocol/dns/cache", &this);
        }
        version (dns_client)
        {
            g_app.console.register_command!(set, "set")("/protocol/dns", &this);
            g_app.console.register_command!(lookup, "lookup")("/protocol/dns", &this);
        }
    }

    void update()
    {
        version (dns_server)
        {
            Collection!DNSServer().update_all();
            version (fs)
                Collection!DNSHosts().update_all();
        }
    }

    version (dns_server)
    {
        CommandState cache_print(Session session)
        {
            Table table;
            table.add_column("name");
            table.add_column("type");
            table.add_column("answers", Table.TextAlign.right);
            table.add_column("ttl", Table.TextAlign.right);
            table.add_column("server");
            foreach (server; Collection!DNSServer().values)
                server.list_cached(table);
            return print_table(session, table);
        }

        void cache_flush(Session session)
        {
            foreach (server; Collection!DNSServer().values)
                server.flush_cache();
        }
    }

    version (dns_client):

    static final class LookupState : CommandState
    {
    nothrow @nogc:

        this(Session session)
        {
            super(session, null);
        }

        ~this() {}

        override CommandCompletionState update()
            => _state;

        override void request_cancel()
        {
            if (!_request)
                return;
            dns_cancel(_request);
            _request = null;
            _state = CommandCompletionState.cancelled;
        }

    private:
        DNSRequest* _request;
        CommandCompletionState _state = CommandCompletionState.in_progress;

        void resolved(const(InetAddress)[] addresses)
        {
            _request = null;
            _state = addresses.length ? CommandCompletionState.finished : CommandCompletionState.error;
            if (!addresses.length)
                session.write_line("No address found");
            foreach (ref a; addresses)
            {
                if (a.family == AddressFamily.ipv6)
                    session.write_line(a._a.ipv6.addr);
                else
                    session.write_line(a._a.ipv4.addr);
            }
        }
    }

    void set(Session session, InetAddress[] servers)
    {
        if (!set_dns_servers(servers))
            session.write_line("At most ", max_dns_servers, " servers");
    }

    LookupState lookup(Session session, const(char)[] hostname, Nullable!bool ipv6)
    {
        LookupState state = alloc!LookupState(session);
        state._request = dns_resolve(hostname, ipv6 && ipv6.value ? AddressFamily.ipv6 : AddressFamily.ipv4, &state.resolved);
        if (state._request)
            return state;
        session.write_line("Invalid name, or no DNS server is known");
        free(state);
        return null;
    }
}
