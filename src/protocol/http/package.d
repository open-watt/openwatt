module protocol.http;

version (http_server) version = HTTP;
version (http_client) version = HTTP;
version (HTTP):

import urt.array;
import urt.lifetime;
import urt.mem;
import urt.string;
import urt.string.format : tconcat;

import manager.base;
import manager.collection;
import manager.console;
import manager.expression : NamedArgument;
import manager.plugin;

import protocol.http.client;
import protocol.http.message;
import protocol.http.server;
import protocol.http.fileserver;
import protocol.http.websocket;

nothrow @nogc:


struct HttpUrl
{
    const(char)[] scheme;
    const(char)[] host;
    const(char)[] path;
}

HttpUrl decompose_http_url(const(char)[] url) pure
{
    HttpUrl r;
    auto sep = url.findFirst("://");
    if (sep < url.length)
    {
        r.scheme = url[0 .. sep];
        url = url[sep + 3 .. $];
    }
    auto slash = url.findFirst('/');
    if (slash < url.length)
    {
        r.path = url[slash .. $];
        url = url[0 .. slash];
    }
    r.host = url;
    return r;
}

version (http_client)
bool http_request(const(char)[] url,
                  HTTPMessageHandler on_response,
                  HTTPMethod method = HTTPMethod.GET,
                  const(void)[] content = null,
                  HTTPParam[] headers = null,
                  String username = null,
                  String password = null,
                  HTTPFlags flags = HTTPFlags.None)
{
    if (on_response is null)
        return false;

    HttpUrl parsed = decompose_http_url(url);
    if (parsed.host.empty)
        return false;

    const(char)[] scheme = parsed.scheme.empty ? "http" : parsed.scheme;
    if (scheme.icmp("http") != 0 && scheme.icmp("https") != 0)
        return false;

    HTTPOneShot one = alloc!HTTPOneShot();
    one.user_handler = on_response;
    one.method = method;
    one.path = (parsed.path.empty ? "/" : parsed.path).make_string();
    if (content.length > 0)
        one.content ~= cast(const(ubyte)[])content;
    one.username = username.move;
    one.password = password.move;
    one.flags = flags;

    // copy caller's headers and force Connection: close so the client's temporary
    // flag tears the connection down after exactly one response.
    foreach (ref h; headers)
    {
        if (h.key[].icmp("Connection") == 0)
            continue;
        one.headers ~= HTTPParam(h.key, h.value);
    }
    one.headers ~= HTTPParam(StringLit!"Connection", StringLit!"close");

    String remote_str = tconcat(scheme, "://", parsed.host).make_string();
    const(char)[] client_name = Collection!HTTPClient().generate_name("http-req");
    HTTPClient c = Collection!HTTPClient().create(client_name, cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary), NamedArgument("remote", remote_str));
    if (!c)
    {
        free(one);
        return false;
    }

    one.client = c;
    c.subscribe(&one.on_state);

    // HACK: create() advances the state machine one tick. The client is usually still
    // `starting` (waiting on TCP connect) at this point, but cover the case where
    // it became running synchronously.
    // TODO: clean this up when we stop this terrible eager update policy!
    if (c.running)
        one.on_state(c, StateSignal.online);

    return true;
}


struct HTTPModule
{
    mixin DeclareStaticModule!"http";
    static __gshared HTTPModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.register_enum!HTTPMethod();

        version (http_server)
            g_app.console.register_collection!HTTPServer();
        version (http_client)
        {
            g_app.console.register_collection!HTTPClient();
            g_app.console.register_command!request("/protocol/http", &this);
        }
        version (http_files)
        {
            g_app.register_enum!FileServerAccess();
            g_app.console.register_collection!FileServer();
        }
        version (websocket)
        {
            g_app.console.register_collection!WebSocketServer();
            g_app.console.register_collection!WebSocket();
        }
    }

    void update()
    {
        version (http_server)
            Collection!HTTPServer().update_all();
        version (http_client)
            Collection!HTTPClient().update_all();
        version (http_files)
            Collection!FileServer().update_all();
        version (websocket)
            Collection!WebSocketServer().update_all();
    }

    version (http_client):
    static final class HTTPRequestState : CommandState
    {
    nothrow @nogc:

        ~this() {}

        CommandCompletionState state = CommandCompletionState.in_progress;

        this(Session session)
        {
            super(session, null);
        }

        override CommandCompletionState update()
            => state;

        override void request_cancel()
        {
            // TODO: thread cancellation through to http_request's HTTPOneShot
        }

        final int response_handler(ref const HTTPMessage response)
        {
            if (response.status_code == 0)
            {
                session.writef("HTTP request failed!");
                state = CommandCompletionState.error;
                return -1;
            }

            session.writef("HTTP response: {0}\n{1}", response.status_code, cast(const char[])response.content[]);
            state = CommandCompletionState.finished;
            return 0;
        }
    }

    HTTPRequestState request(Session session, const(char)[] url, HTTPMethod method = HTTPMethod.GET)
    {
        HTTPRequestState state = alloc!HTTPRequestState(session);
        if (!http_request(url, &state.response_handler, method))
        {
            session.writef("HTTP request setup failed for '{0}'", url);
            free(state);
            return null;
        }
        return state;
    }
}


private:

version (http_client)
final class HTTPOneShot
{
nothrow @nogc:

    HTTPClient client;
    HTTPMessageHandler user_handler;

    HTTPMethod method;
    String path;
    Array!ubyte content;
    Array!HTTPParam headers;
    String username;
    String password;
    HTTPFlags flags;

    HTTPMessage* request;   // in flight
    bool submitting;
    bool fired;

    void on_state(ActiveObject, StateSignal sig)
    {
        final switch (sig)
        {
            case StateSignal.online:
                submitting = true;
                request = client.request(method, path[], &on_response, content[], null, headers[], username.move, password.move, null, flags);
                submitting = false;
                if (request is null)
                    free(this); // the refusal restarted the client, which being temporary was destroyed
                break;

            case StateSignal.offline:
            case StateSignal.link_up:
            case StateSignal.link_down:
                break;

            case StateSignal.destroyed:
                client.unsubscribe(&on_state);
                if (request !is null)
                    client.cancel(request);
                fire_failure();
                if (!submitting)
                    free(this);
                break;
        }
    }

    int on_response(ref const HTTPMessage response)
    {
        request = null;
        fire(response);
        if (response.status_code == 0)
        {
            // failure path; the success path triggers teardown via
            // the Connection: close header + temporary flag
            HTTPClient c = client;
            c.destroy();
        }
        return 0;
    }

    void fire(ref const HTTPMessage response)
    {
        if (fired || user_handler is null)
            return;
        fired = true;
        user_handler(response);
    }

    void fire_failure()
    {
        if (fired)
            return;
        HTTPMessage empty;
        fire(empty);
    }
}

// however a one-shot request ends, its handler hears once
version (http_client) version (http_server)
unittest
{
    import urt.time;
    import router.stream : Stream;

    static struct Outcome
    {
    nothrow @nogc:
        uint calls;
        ushort status;
        int take(ref const HTTPMessage response)
        {
            ++calls;
            status = response.status_code;
            return 0;
        }
    }

    foreach (cause; 0 .. 6)
    {
        Line line = Collection!Line().alloc("http-one-line");
        Collection!Line().add(line);
        line.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-one-client", cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary));
        Collection!HTTPClient().add(client);
        client.stream(line);

        Outcome outcome;
        HTTPOneShot one = alloc!HTTPOneShot();
        one.user_handler = &outcome.take;
        one.path = StringLit!"/";
        one.flags = HTTPFlags.NoDefaults;
        one.headers ~= HTTPParam(StringLit!"Connection", StringLit!"close");
        one.client = client;
        client.subscribe(&one.on_state);
        if (cause == 5)
            line.room = 0;
        Collection!HTTPClient().update_all();
        assert(outcome.calls == (cause == 5));
        assert(cause == 5 || line.output[] == "GET / HTTP/1.1\r\nConnection: close\r\n\r\n");

        final switch (cause)
        {
            case 0: line.rx_handler()(line, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", MonoTime()); break;
            case 1: line.restart(); break;
            case 2: client.destroy(); break;
            case 3: client.disabled = true; break;
            case 4: client.timeout = (-1).seconds; break;
            case 5: break;
        }
        foreach (_; 0 .. 2)
        {
            Collection!Stream().update_all();
            Collection!HTTPClient().update_all();
        }
        assert(outcome.calls == 1 && outcome.status == (cause == 0 ? 200 : 0));
        assert(Collection!HTTPClient().item_count == 0);

        line.destroy();
        Collection!Stream().update_all();
    }
}
