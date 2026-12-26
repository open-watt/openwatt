module protocol.http.client;

version (http_client):

import urt.array;
import urt.conv;
import urt.encoding;
import urt.inet;
import urt.kvp;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.meta;
import urt.result;
import urt.string;
import urt.string.format : tconcat;
import urt.time;
import urt.variant : Variant;

import manager;
import manager.base;
import manager.collection;
import manager.value : NonnegativeDuration;

import protocol.http;
import protocol.http.message;
import protocol.ip.client : IPClient;

import router.stream;

//version = DebugHTTPMessageFlow;

nothrow @nogc:

final class HTTPClient : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("remote", remote),
                                 Prop!("stream", stream),
                                 Prop!("timeout", timeout));
nothrow @nogc:

    ~this() {}

    enum type_name = "http-client";
    enum path = "/protocol/http/client";
    enum collection_id = CollectionType.http_client;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!HTTPClient, id, flags);
        parser = HTTPParser(&dispatch_message);
    }

    // Properties...
    const(char)[] remote() const
    {
        auto r = _conn.remote_name();
        return r.empty ? null : tconcat(_tls ? "https://" : "http://", r);
    }
    void remote(InetAddress value)
    {
        _conn.remote(value);
        _tls = false;
        drop_stream();
        mark_set!(typeof(this), [ "remote", "stream" ])();
        restart();
    }
    StringResult remote(String value)
    {
        auto url = decompose_http_url(value[]);
        bool tls;
        if (url.scheme.empty || url.scheme.icmp("http") == 0)
            tls = false;
        else if (url.scheme.icmp("https") == 0)
            tls = true;
        else
            return StringResult(tconcat("unsupported scheme '", url.scheme, "' (expected http or https)"));
        if (url.host.empty)
            return StringResult("host cannot be empty");

        auto r = _conn.remote(url.host.make_string());
        if (r.failed)
            return r;
        _tls = tls;
        drop_stream();
        mark_set!(typeof(this), [ "remote", "stream" ])();
        restart();
        return StringResult.success;
    }

    inout(Stream) stream() inout pure
        => _stream;
    const(char)[] stream(Stream value)
    {
        if (!value)
            return "stream cannot be null";
        if (_stream is value)
            return null;
        drop_stream();
        _conn.clear_remote();
        _stream = value;
        mark_set!(typeof(this), [ "stream", "remote" ])();
        restart();
        return null;
    }

    Duration timeout() const pure
        => _timeout;
    void timeout(NonnegativeDuration value)
    {
        _timeout = value.value;
        mark_set!(typeof(this), "timeout")();
    }

    // API...

    HTTPMessage* request(HTTPMethod method, const(char)[] resource, HTTPMessageHandler response_handler, const void[] content = null, HTTPParam[] params = null, HTTPParam[] additional_headers = null, String username = null, String password = null)
    {
        if (!running)
            return null;

        HTTPMessage* request = alloc!HTTPMessage();
        request.http_version = server_version;
        request.method = method;
        request.request_target = resource.make_string();
        request.username = username.move;
        request.password = password.move;
        request.content = cast(ubyte[])content;
        request.headers = additional_headers.move;
        request.query_params = params.move;
        request.response_handler = response_handler;
        request.timestamp = getSysTime();

        requests ~= request;
        if (requests.length == 1 && !_dispatching)
            send_request(*request);
        return running ? request : null;
    }


protected:

    override bool validate() const pure
        => _conn.has_remote() != !!_stream; // URL xor external stream

    override CompletionStatus startup()
    {
        parser = HTTPParser(&dispatch_message);
        if (!_stream && _conn.has_remote())
        {
            ushort default_port = _tls ? 443 : 80;
            if (!_conn.start(this, default_port, _tls))
                return CompletionStatus.error;
            _stream = _conn.get;
        }
        if (!_stream)
            return CompletionStatus.error;
        if (!_stream.running)
            return CompletionStatus.continue_;
        _stream.rx_handler(&stream_rx);
        _stream.subscribe(&stream_state);
        _subscribed = true;
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        detach_stream();
        foreach (request; requests)
            free(request);
        requests.clear();
        if (_conn.has_remote())
        {
            _conn.stop();
            _stream = null;
        }
        return CompletionStatus.complete;
    }

    override void update()
    {
        if (requests.empty)
            return;

        bool sendNext = false;
        // check for request timeouts...
        MonoTime now = getTime();
        for (size_t i = 0; i < requests.length; )
        {
            HTTPMessage* r = requests[i];
            if (now - r.timestamp > _timeout)
            {
                sendNext |= i == 0;
                HTTPMessage empty;
                complete_request(i, empty);
                if (!running)
                    return;
            }
            else
                ++i;
        }

        if (sendNext && requests.length > 0)
            send_request(*requests[0]);
    }

private:
    ObjectRef!Stream _stream;
    IPClient _conn;
    Duration _timeout = 5.seconds;
    bool _tls;
    bool _dispatching;
    bool _subscribed;

    HTTPVersion server_version = HTTPVersion.V1_1;

    HTTPParser parser;
    Array!(HTTPMessage*) requests;

    void drop_stream()
    {
        detach_stream();
        _stream = null;
    }

    void detach_stream()
    {
        if (!_subscribed)
            return;
        if (Stream s = _stream)
        {
            s.release_rx_handler(&stream_rx);
            s.unsubscribe(&stream_state);
        }
        _subscribed = false;
    }

    void stream_state(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart_deferred();
    }

    void stream_rx(Stream stream, const(void)[] data, MonoTime)
    {
        if (parser.feed(cast(const(ubyte)[])data, stream) != 0 && running)
            restart();
    }

    void complete_request(size_t index, ref const HTTPMessage response)
    {
        HTTPMessage* request = requests[index];
        requests.remove(index);
        scope (exit) free(request);
        _dispatching = true;
        scope (exit) _dispatching = false;
        if (request.response_handler)
            request.response_handler(response);
    }

    void send_request(ref HTTPMessage request)
    {
        Array!char head = format_message_head(request, _conn.host[], body_included(request), request.content.length);
        if (head.empty)
            return;
        if (!stream.send_bytes(head[], request.content[]))
        {
            writeWarning("HTTP client: send failed for a ", head.length + request.content.length, "-byte request");
            restart();
            return;
        }

        version (DebugHTTPMessageFlow)
        {
            import urt.meta.enuminfo;
            writeDebug("HTTP: request to ", _conn.host, " - ", enum_key_from_value!HTTPMethod(request.method), " ", request.request_target, " (", request.content.length, " bytes)");
        }
    }

    int dispatch_message(ref const HTTPMessage response)
    {
        version (DebugHTTPMessageFlow)
            writeDebug("HTTP: response from ", _conn.host, " - ", response.status_code, " (", response.content.length, " bytes)");

        if (requests.empty)
            return -1;

        bool should_close = requests[0].http_version == HTTPVersion.V1_0 || requests[0].header("Connection") == "close";

        complete_request(0, response);
        if (!running)
            return 1;

        if (should_close)
        {
            restart();
            return 1;
        }

        if (requests.length > 0)
            send_request(*requests[0]);

        return running ? 0 : 1;
    }
}

unittest
{
    static class TestStream : Stream
    {
    nothrow @nogc:

        ~this() {}
        enum type_name = "http-test-stream";
        uint writes;
        bool fail_write;
        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TestStream, id, flags); }
        void activate() { set_state(State.running); }
        void push(const(char)[] text) { incoming(text, getTime()); }
        override ptrdiff_t transmit(const(void)[] data)
        {
            ++writes;
            return fail_write ? -1 : data.length;
        }
    }

    static struct Handler
    {
    nothrow @nogc:
        HTTPClient client;
        bool timeout, destroy_client;
        uint calls;
        int stop(ref const HTTPMessage response)
        {
            ++calls;
            assert(response.status_code == (timeout ? 0 : 200));
            if (destroy_client)
                client.destroy();
            else
                client.restart();
            return 0;
        }
        int enqueue(ref const HTTPMessage response)
        {
            ++calls;
            assert(client.requests.empty);
            assert(client.request(HTTPMethod.GET, "/next", null) !is null);
            return 0;
        }
    }

    foreach (timeout; [false, true])
        foreach (destroy_client; [false, true])
        {
            TestStream wire = Collection!TestStream().alloc("http-callback-wire");
            Collection!TestStream().add(wire);
            wire.activate();
            HTTPClient client = Collection!HTTPClient().alloc("http-callback-client");
            Collection!HTTPClient().add(client);
            client.stream(wire);
            Collection!HTTPClient().update_all();
            assert(client.running);
            Variant negative = Variant("-5s");
            assert(client.set("timeout", negative).failed && client.timeout == 5.seconds);
            if (timeout)
                client.timeout = NonnegativeDuration(30.seconds);
            Handler handler = Handler(client, timeout, destroy_client);
            client.request(HTTPMethod.GET, "/first", &handler.stop);
            client.request(HTTPMethod.GET, "/second", &handler.stop);
            if (timeout)
            {
                foreach (request; client.requests)
                    request.timestamp = getSysTime() - 10.seconds;
                client.update();
                assert(handler.calls == 0 && client.requests.length == 2 && wire.writes == 1);
                foreach (request; client.requests)
                    request.timestamp = getSysTime() - 40.seconds;
            }
            else
                wire.push("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
            if (client.running)
                client.update();
            assert(handler.calls == 1 && wire.writes == 1 && client.requests.empty && !client.running);
            if (!destroy_client)
            {
                Collection!HTTPClient().update_all();
                assert(client.running);
                client.update();
                assert(handler.calls == 1);
                client.destroy();
            }
            wire.destroy();
            Collection!HTTPClient().update_all();
            Collection!Stream().update_all();
        }

    foreach (timeout; [false, true])
    {
        TestStream wire = Collection!TestStream().alloc("http-enqueue-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-enqueue-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        Collection!HTTPClient().update_all();
        Handler handler = Handler(client);
        auto request = client.request(HTTPMethod.GET, "/first", &handler.enqueue);
        if (timeout)
            request.timestamp = getSysTime() - 10.seconds;
        else
            wire.push("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        client.update();
        assert(handler.calls == 1 && wire.writes == 2 && client.requests.length == 1);
        client.request(HTTPMethod.GET, "/expired-queued", null).timestamp = getSysTime() - 10.seconds;
        client.update();
        assert(wire.writes == 2 && client.requests.length == 1);
        client.restart();
        assert(client.requests.empty);
        Collection!HTTPClient().update_all();
        wire.fail_write = true;
        assert(client.request(HTTPMethod.GET, "/failed", null) !is null && client.running, "a failed line takes the client down after the send, not inside it");
        wire.restart();
        Collection!HTTPClient().update_all();
        assert(!client.running && client.requests.empty);
        client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }
}
