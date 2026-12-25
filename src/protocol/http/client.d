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

import manager;
import manager.base;
import manager.collection;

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
                                 Prop!("timeout", timeout),
                                 Prop!("max-response-body", max_response_body));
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
        => _conn.has_remote() ? null : _stream.get;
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
    void timeout(Duration value)
    {
        _timeout = value;
        mark_set!(typeof(this), "timeout")();
    }

    size_t max_response_body() const pure
        => _max_response_body;
    void max_response_body(size_t value)
    {
        _max_response_body = value;
        mark_set!(typeof(this), "max-response-body")();
        parser.max_buffered_body = value;
    }

    // API...

    // With a body_handler, the body is passed to it as it arrives and response_handler receives the
    // completed response without content. A non-zero return from it fails the request.
    // Unless this returns null, response_handler is called once, and neither handler before this returns, even if
    // the stream answers or closes inside the send. A null may restart the client. A request that times out, that is
    // lost as the client goes down, or whose response is malformed, refused or too large, completes with a
    // status_code of 0. Unless it was still queued, a request that fails also restarts the client, and a stream
    // it was given: the rest of the response could otherwise be read as the answer to a later request.
    // The handler may restart or destroy the client, but not destroy one whose destroyed signal has gone out.
    HTTPMessage* request(HTTPMethod method, const(char)[] resource, HTTPMessageHandler response_handler, const void[] content = null, HTTPParam[] params = null, HTTPParam[] additional_headers = null, String username = null, String password = null, HTTPBodyHandler body_handler = null, HTTPFlags flags = HTTPFlags.None)
    {
        if (!running || _lost)
            return null;

        HTTPMessage* request = alloc!HTTPMessage();
        request.http_version = server_version;
        request.method = method;
        request.flags = flags;
        request.request_target = resource.make_string();
        request.username = username.move;
        request.password = password.move;
        request.content = cast(ubyte[])content;
        request.headers = additional_headers.move;
        request.query_params = params.move;
        request.response_handler = response_handler;
        request.body_handler = body_handler;
        request.timestamp = getSysTime();

        requests ~= request;
        if (requests.length > 1 || _dispatching || send_request(*request))
            return request;
        request.response_handler = null;
        restart();
        return null;
    }

    // Forgets a request, whose handler is not called. False if it was already sent, and so may take effect.
    bool cancel(HTTPMessage* request)
    {
        foreach (i, r; requests[])
        {
            if (r !is request)
                continue;
            if (i == 0 && _sent)
            {
                r.response_handler = null; // its response must still be read
                r.body_handler = null;
                _cancelled = true;
                parser.divert_body(&body_chunk);
                return false;
            }
            requests.remove(i);
            free(r);
            return true;
        }
        return false;
    }


protected:

    override bool validate() const pure
        => _conn.has_remote() != !!_stream; // URL xor external stream

    override CompletionStatus startup()
    {
        reset_parser();
        _held = false;
        _lost = false;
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
        {
            _switched = false;
            return CompletionStatus.continue_;
        }
        _stream.rx_handler(&stream_rx);
        _stream.subscribe(&stream_state);
        _conn.disown();
        _subscribed = true;
        if (_switched)
            warn_switched();
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        detach_stream();
        if (_conn.has_remote())
        {
            _conn.stop();
            _stream = null;
        }
        while (!requests.empty)
            fail_request(0);
        return CompletionStatus.complete;
    }

    override void update()
    {
        if (_held || _lost)
        {
            receive(_stream, null);
            if (!running)
                return;
        }
        MonoTime now = getTime();
        // a handler may add a request, which waits for the next update
        for (size_t i = 0, count = requests.length; count > 0 && i < requests.length; --count)
        {
            if (!_unanswered && !_switched && now - requests[i].timestamp <= _timeout)
            {
                ++i;
                continue;
            }
            if (i == 0 && !_switched)
            {
                // A late response could be taken for the next request's. A new connection rules that out,
                // but restarting a stream we were given may not, so there a cancelled one must arrive first.
                if (_cancelled && !_conn.has_remote())
                {
                    if (!_unanswered)
                        log.warning("a cancelled request is unanswered, and others fail until its response arrives; restart stream '", _stream.name, "' if it does not");
                    _unanswered = true;
                    ++i;
                    continue;
                }
                fail_response();
                return;
            }
            fail_request(i);
            if (!running)
                return;
        }
    }

private:
    ObjectRef!Stream _stream;
    IPClient _conn;
    Duration _timeout = 5.seconds;
    size_t _max_response_body = 64 * 1024;
    bool _tls;
    bool _dispatching;
    bool _sent;     // the first of the requests was
    bool _cancelled; // and then it was cancelled
    bool _unanswered; // and has timed out
    bool _switched; // the server left HTTP, on a stream we were given
    bool _sending;
    bool _held;     // the parser has what came during a send, unread
    bool _lost;     // the connection is, and the next update restarts
    bool _subscribed;

    HTTPVersion server_version = HTTPVersion.V1_1;

    HTTPParser parser;
    Array!(HTTPMessage*) requests;

    void reset_parser()
    {
        parser = HTTPParser(&dispatch_message);
        parser.headers_ready_handler = &headers_ready;
        parser.max_buffered_body = _max_response_body;
        if (!requests.empty)
            parser.request_method = requests[0].method;
    }

    void drop_stream()
    {
        detach_stream();
        _stream = null;
        _switched = false;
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
        {
            _switched = false;
            if (_sending || _held)
                _lost = true;
            else
                restart_deferred();
        }
    }

    void stream_rx(Stream stream, const(void)[] data, MonoTime)
    {
        if (_switched || _lost)
            return;
        if (!_sending)
            return receive(stream, data);

        enum max_head = 8 * 1024;
        if (_max_response_body && parser.tail.length + data.length > max_head + _max_response_body)
        {
            log.warning("the response is too large to hold while its request is sent, reconnecting");
            stream.restart_deferred();
            return;
        }
        parser.tail ~= cast(const(ubyte)[])data;
        _held = true;
    }

    void receive(Stream stream, const(void)[] data)
    {
        _held = false;
        int result = parser.feed(cast(const(ubyte)[])data, stream);
        if (!running || _switched)
            return;
        if (_lost)
            return restart();
        // whatever came behind a response, or with nothing asked, cannot answer a request that is still to be sent
        if (result == 0 && (_sent || parser.idle))
        {
            if (!_sent && !requests.empty && !send_request(*requests[0]))
                restart();
            return;
        }
        // what cannot be read does not show that a cancelled request's response is over
        if (_cancelled && !_conn.has_remote())
            reset_parser();
        else
        {
            log.warning("cannot read what the server sent, reconnecting");
            fail_response();
        }
    }

    void fail_response()
    {
        if (!requests.empty)
        {
            _lost = true;
            fail_request(0);
        }
        if (running)
            restart();
        if (!_conn.has_remote())
        {
            Stream s = _stream;
            if (s && s.running)
                s.restart_deferred();
        }
    }

    // Keep it shared: -O3 would copy it into every failure path.
    pragma(inline, false)
    void fail_request(size_t index)
    {
        HTTPMessage empty;
        complete_request(index, empty);
    }

    void complete_request(size_t index, ref const HTTPMessage response)
    {
        HTTPMessage* request = requests[index];
        requests.remove(index);
        if (index == 0)
        {
            _sent = false;
            _cancelled = false;
            _unanswered = false;
        }
        scope (exit) free(request);
        _dispatching = true;
        scope (exit) _dispatching = false;
        if (request.response_handler)
            request.response_handler(response);
    }

    void warn_switched()
    {
        log.warning("the server switched to another protocol, and requests fail until stream '", _stream.name, "' is restarted");
    }

    bool send_request(ref HTTPMessage request)
    {
        if (_switched)
            return true; // update() fails it
        Array!char head = format_message_head(request, _conn.host[], body_included(request), request.content.length);
        if (head.empty)
            return false;
        parser.request_method = request.method;
        _sent = true;
        _sending = true;
        scope (exit) _sending = false;
        if (!_stream.send_bytes(head[], request.content[]))
        {
            writeWarning("HTTP client: send failed for a ", head.length + request.content.length, "-byte request");
            return false;
        }

        version (DebugHTTPMessageFlow)
        {
            import urt.meta.enuminfo;
            writeDebug("HTTP: request to ", _conn.host, " - ", enum_key_from_value!HTTPMethod(request.method), " ", request.request_target, " (", request.content.length, " bytes)");
        }
        return true;
    }

    int headers_ready(ref const HTTPMessage response, out StreamingChunkHandler chunk_handler)
    {
        if (!_sent)
            return -1;
        if (!_cancelled)
        {
            if (!requests[0].body_handler)
                return 0;
            String encoding = response.header("Content-Encoding");
            if (!encoding.empty && encoding[] != "identity")
                return -1;
        }
        chunk_handler = &body_chunk;
        return 0;
    }

    int body_chunk(ref const HTTPMessage response, const(ubyte)[] chunk, bool final_chunk, ref Stream)
    {
        if (final_chunk)
            return dispatch_message(response);
        if (_cancelled)
            return 0;
        int result = requests[0].body_handler(response, chunk);
        return result != 0 || !running ? -1 : 0;
    }

    int dispatch_message(ref const HTTPMessage response)
    {
        version (DebugHTTPMessageFlow)
            writeDebug("HTTP: response from ", _conn.host, " - ", response.status_code, " (", response.content.length, " bytes)");

        if (!_sent)
            return -1;

        // the server left HTTP, which was not asked for
        if (response.status_code == 101)
        {
            if (!_conn.has_remote() && !_lost)
            {
                _switched = true;
                warn_switched();
            }
            return -1;
        }

        bool should_close = requests[0].http_version == HTTPVersion.V1_0 || requests[0].header("Connection") == "close";

        complete_request(0, response);
        if (!running)
            return 1;

        if (should_close)
        {
            restart();
            return 1;
        }
        return 0;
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
        bool close;             // once it has answered
        const(char)[][2] answer; // inside the write
        Array!char in_transit;  // lost when the stream restarts
        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TestStream, id, flags); }
        void activate() { set_state(State.running); }
        void push(const(char)[] text) { incoming(text, getTime()); }
        void arrive()
        {
            Array!char data = in_transit.move;
            if (!data.empty)
                push(data[]);
        }
        override CompletionStatus shutdown()
        {
            in_transit.clear();
            return super.shutdown();
        }
        override ptrdiff_t transmit(const(void)[] data)
        {
            ++writes;
            foreach (text; answer)
                push(text);
            if (close)
                restart_deferred();
            return fail_write ? -1 : data.length;
        }
    }

    static void reconnect()
    {
        foreach (i; 0 .. 2)
        {
            Collection!Stream().update_all();
            Collection!HTTPClient().update_all();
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
            assert(response.status_code == (timeout || calls > 1 ? 0 : 200));
            if (calls > 1)
                return 0;
            if (destroy_client)
                client.destroy();
            else
                client.restart();
            return 0;
        }
        int count(ref const HTTPMessage response)
        {
            ++calls;
            timeout = response.status_code == 0;
            return 0;
        }
        int enqueue(ref const HTTPMessage response)
        {
            ++calls;
            assert(client.requests.empty);
            assert(!client.request(HTTPMethod.GET, "/next", null) == timeout, "a client about to restart cannot take a request");
            return 0;
        }
    }

    static struct Answers
    {
    nothrow @nogc:
        Array!ushort status;
        Array!char text;
        int take(ref const HTTPMessage response)
        {
            status ~= response.status_code;
            text ~= cast(const(char)[])response.content[];
            return 0;
        }
        int chunk(ref const HTTPMessage, const(ubyte)[] data)
        {
            text ~= cast(const(char)[])data;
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
            assert(client.timeout == 5.seconds);
            if (timeout)
                client.timeout = 30.seconds;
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
            assert(handler.calls == 2 && wire.writes == 1 && client.requests.empty && !client.running);
            if (!destroy_client)
            {
                reconnect();
                assert(client.running);
                client.update();
                assert(handler.calls == 2);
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
        Handler handler = Handler(client, timeout);
        auto request = client.request(HTTPMethod.GET, "/first", &handler.enqueue);
        if (timeout)
            request.timestamp = getSysTime() - 10.seconds;
        else
            wire.push("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        client.update();
        if (timeout)
        {
            assert(handler.calls == 1 && wire.writes == 1 && client.requests.empty && !client.running);
            reconnect();
            assert(client.request(HTTPMethod.GET, "/next", null));
        }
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

    // on a stream it was given, nothing follows a cancelled request until its response has come, however late
    static void count_warnings(void* context, scope ref const LogMessage message)
    {
        *cast(uint*)context += message.message.findFirst("a cancelled request is unanswered") < message.message.length;
    }

    foreach (cancel; [true, false])
    {
        uint warnings;
        LogSinkHandle sink = register_log_sink(&count_warnings, &warnings, LogFilter(Severity.warning));
        scope(exit) unregister_log_sink(sink);

        TestStream wire = Collection!TestStream().alloc("http-cancel-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-cancel-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        Collection!HTTPClient().update_all();

        enum reply = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
        Handler first = Handler(client), second = Handler(client), third = Handler(client), fourth = Handler(client);
        auto request = client.request(HTTPMethod.GET, "/first", cancel ? &first.count : null);
        client.request(HTTPMethod.GET, "/second", &second.count);
        if (cancel)
            assert(!client.cancel(request));
        request.timestamp = getSysTime() - 10.seconds;
        client.update();
        assert(client.running == cancel && wire.running == cancel, "a request without a handler was not cancelled");
        assert(wire.writes == 1 && second.calls == 1 && second.timeout && warnings == cancel);
        if (cancel)
        {
            client.request(HTTPMethod.GET, "/third", &third.count);
            client.update();
            assert(third.calls == 1 && third.timeout && wire.writes == 1 && warnings == 1);

            // neither of these is the response
            foreach (early; ["HTTP/1.1 103 Early Hints\r\n\r\n", "not HTTP\r\n"])
            {
                wire.push(early);
                client.request(HTTPMethod.GET, "/early", &third.count);
                assert(client.running && wire.writes == 1);
                client.update();
                assert(third.timeout && wire.writes == 1 && warnings == 1);
            }
            assert(third.calls == 3);

            wire.push(reply);
            client.request(HTTPMethod.GET, "/fourth", &fourth.count);
            assert(client.running && wire.writes == 2 && fourth.calls == 0);
            wire.push("HTTP/1.1 100 Continue\r\n\r\n");
            assert(fourth.calls == 0);
            wire.push(reply);
            assert(fourth.calls == 1 && !fourth.timeout && first.calls == 0);
        }

        client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }

    // nor does anything follow a switch to another protocol, until the stream restarts
    foreach (cancel; [true, false])
    {
        TestStream wire = Collection!TestStream().alloc("http-switch-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-switch-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        Collection!HTTPClient().update_all();

        enum reply = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
        Handler first = Handler(client), later = Handler(client);
        auto request = client.request(HTTPMethod.GET, "/first", &first.count);
        client.request(HTTPMethod.GET, "/second", &later.count);
        if (cancel)
            assert(!client.cancel(request));
        wire.push("HTTP/1.1 101 Switching Protocols\r\n\r\n" ~ reply);
        wire.push(reply);
        client.update();
        assert(first.calls == !cancel && first.timeout == !cancel && later.calls == 1 && later.timeout);

        client.restart();
        Collection!HTTPClient().update_all();
        client.request(HTTPMethod.GET, "/third", &later.count);
        wire.push(reply);
        assert(client.running && wire.running && wire.writes == 1 && later.calls == 1);
        client.update();
        assert(later.calls == 2 && later.timeout);

        wire.restart();
        foreach (i; 0 .. 2)
        {
            Collection!Stream().update_all();
            Collection!HTTPClient().update_all();
        }
        client.request(HTTPMethod.GET, "/fourth", &later.count);
        wire.push(reply);
        assert(wire.writes == 2 && later.calls == 3 && !later.timeout);

        // with nothing outstanding it is no switch, and the connection starts again
        wire.push("HTTP/1.1 101 Switching Protocols\r\n\r\n");
        assert(!client.running && !wire.running);
        reconnect();
        client.request(HTTPMethod.GET, "/fifth", &later.count);
        wire.push(reply);
        assert(client.running && wire.writes == 3 && later.calls == 4 && !later.timeout);

        client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }

    // a client with its own connection makes a new one
    {
        TestStream[2] wires;
        HTTPClient client = Collection!HTTPClient().alloc("http-reconnect-client");
        Collection!HTTPClient().add(client);
        client.remote(StringLit!"http://device");
        Handler first = Handler(client), second = Handler(client), third = Handler(client);
        foreach (i, ref wire; wires)
        {
            wire = Collection!TestStream().alloc(i ? "http-reconnect-new" : "http-reconnect-old");
            Collection!TestStream().add(wire);
            wire.activate();
            client._conn.attach(client, wire);
            Collection!HTTPClient().update_all();
            assert(client.running);
            if (i == 0)
            {
                auto request = client.request(HTTPMethod.GET, "/first", &first.count);
                client.request(HTTPMethod.GET, "/second", &second.count);
                assert(!client.cancel(request));
                request.timestamp = getSysTime() - 10.seconds;
                client.update();
                assert(!client.running && client.requests.empty && wire.writes == 1);
            }
        }
        client.request(HTTPMethod.GET, "/third", &third.count);
        wires[1].push("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        assert(third.calls == 1 && !third.timeout && first.calls == 0 && second.calls == 1 && second.timeout);

        client.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }

    static struct Sink
    {
    nothrow @nogc:
        HTTPClient client;
        Array!char received;
        uint completed;
        ushort status;
        size_t content;
        bool refuse;
        int chunk(ref const HTTPMessage response, const(ubyte)[] data)
        {
            assert(response.status_code == 200 && !completed);
            received ~= cast(const(char)[])data;
            return refuse ? -1 : 0;
        }
        int complete(ref const HTTPMessage response)
        {
            ++completed;
            status = response.status_code;
            content = response.content.length;
            return 0;
        }
    }

    static struct Case
    {
        string response;
        string received;    // what a sink is given
        ushort status;
        bool sink;
        bool refuse;
        bool stall;         // the response never finishes
    }

    enum plain = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123456789";
    enum chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n0123\r\n6\r\n456789\r\n0\r\n\r\n";
    enum encoded = "HTTP/1.1 200 OK\r\nContent-Encoding: br\r\nContent-Length: 2\r\n\r\nxx";
    static immutable Case[9] cases = [
        Case(plain, "0123456789", 200, true),
        Case(chunked, "0123456789", 200, true),
        Case("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "", 200, true),
        Case(plain, "0", 0, true, true),
        Case(plain[0 .. $ - 4], "012345", 0, true, false, true),
        Case(encoded, "", 0, true),
        Case(encoded, "", 0),
        Case(plain, "", 0),
        Case(chunked, "", 0),
    ];
    foreach (ref c; cases)
    {
        TestStream wire = Collection!TestStream().alloc("http-sink-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-sink-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        client.max_response_body = 9;
        Collection!HTTPClient().update_all();

        Sink sink = Sink(client);
        sink.refuse = c.refuse;
        auto request = client.request(HTTPMethod.GET, "/", &sink.complete, null, null, null, String(), String(), c.sink ? &sink.chunk : null);
        size_t headers = c.response[].findFirst("\r\n\r\n") + 4;
        wire.push(c.response[0 .. headers]);
        foreach (i; headers .. c.response.length)
            wire.push(c.response[i .. i + 1]);
        if (c.stall)
        {
            assert(!sink.completed);
            request.timestamp = getSysTime() - 10.seconds;
            client.update();
        }
        assert(sink.completed == 1 && sink.status == c.status && sink.content == 0 && sink.received[] == c.received, c.response);
        assert(client.running == (c.status == 200), "a failed response leaves the connection out of step");

        client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }

    // a reply that comes after its request timed out is not given to the next request
    foreach (started; [false, true])
    {
        TestStream wire = Collection!TestStream().alloc("http-late-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-late-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        Collection!HTTPClient().update_all();

        enum late = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nlate";
        Sink first = Sink(client), second = Sink(client);
        auto request = client.request(HTTPMethod.GET, "/first", &first.complete, null, null, null, String(), String(), &first.chunk);
        if (started)
            wire.push(late[0 .. 10]);
        wire.in_transit ~= started ? late[10 .. $] : late;
        request.timestamp = getSysTime() - 10.seconds;
        client.update();
        assert(first.completed == 1 && first.status == 0 && !client.running && !wire.running);

        wire.arrive();
        reconnect();
        assert(client.running && wire.running);
        assert(client.request(HTTPMethod.GET, "/second", &second.complete, null, null, null, String(), String(), &second.chunk));
        wire.arrive();
        assert(!second.completed && second.received.empty);
        wire.push("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond");
        assert(second.completed == 1 && second.status == 200 && second.received[] == "second" && first.received.empty);

        client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }

    // a cancelled response is read to its end, even one that would have been refused
    foreach (sink; [true, false])
        foreach (response; [plain, chunked, encoded])
            foreach (started; [false, true])
            {
                if (started && response == (sink ? encoded : plain))
                    continue; // already refused

                TestStream wire = Collection!TestStream().alloc("http-part-wire");
                Collection!TestStream().add(wire);
                wire.activate();
                HTTPClient client = Collection!HTTPClient().alloc("http-part-client");
                Collection!HTTPClient().add(client);
                client.stream(wire);
                client.max_response_body = 9;
                Collection!HTTPClient().update_all();

                Sink first = Sink(client), second = Sink(client);
                auto request = client.request(HTTPMethod.GET, "/first", &first.complete, null, null, null, String(), String(), sink ? &first.chunk : null);
                client.request(HTTPMethod.GET, "/second", &second.complete, null, null, null, String(), String(), &second.chunk);
                size_t cut = started ? response.findFirst("\r\n\r\n") + 5 : 0;
                wire.push(response[0 .. cut]);
                assert(!client.cancel(request));
                assert(wire.writes == 1);
                wire.push(response[cut .. $]);
                assert(client.running && wire.running && wire.writes == 2 && !first.completed, response);
                assert(first.received.length == (started && response == plain), "nothing is delivered once cancelled");
                wire.push("HTTP/1.1 103 Early Hints\r\n\r\n");
                wire.push(plain);
                assert(second.completed == 1 && second.status == 200 && second.received[] == "0123456789");
                wire.push("HTTP/1.1 101 Switching Protocols\r\n\r\n");
                assert(!client.running && !client._switched, "nothing was outstanding");

                client.destroy();
                wire.destroy();
                Collection!HTTPClient().update_all();
                Collection!Stream().update_all();
            }

    // a response with no body ends at its headers whatever they say, and is not decoded
    {
        TestStream wire = Collection!TestStream().alloc("http-bodyless-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-bodyless-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        Collection!HTTPClient().update_all();

        enum ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nab";
        static struct Bodyless
        {
            HTTPMethod method;
            ushort status;
        }
        foreach (answer; [Bodyless(HTTPMethod.HEAD, 200), Bodyless(HTTPMethod.HEAD, 404), Bodyless(HTTPMethod.GET, 204), Bodyless(HTTPMethod.GET, 304)])
            foreach (const(char)[] fields; ["", "Content-Length: 5\r\n", "Content-Length: 4000000000\r\n", "Transfer-Encoding: chunked\r\n",
                                            "Content-Encoding: gzip\r\nContent-Length: 29\r\n", "Content-Encoding: br\r\n"])
                foreach (sink; [false, true])
                {
                    Answers answers;
                    wire.writes = 0;
                    client.request(answer.method, "/a", &answers.take, null, null, null, String(), String(), sink ? &answers.chunk : null);
                    client.request(HTTPMethod.GET, "/b", &answers.take);
                    wire.push(tconcat("HTTP/1.1 ", answer.status, " x\r\n", fields, "\r\n"));
                    assert(answers.status[] == [answer.status] && wire.writes == 2, fields);
                    wire.push(ok);
                    assert(client.running && answers.status[] == [answer.status, 200] && answers.text[] == "ab", fields);
                }

        // an interim response answers nothing, however many come and whatever their headers say
        foreach (method; [HTTPMethod.GET, HTTPMethod.HEAD])
        {
            Answers answers;
            client.request(method, "/a", &answers.take);
            wire.push("HTTP/1.1 100 Continue\r\n\r\n");
            wire.push("HTTP/1.1 102 Processing\r\nContent-Length: 5\r\n\r\nHTTP/1.1 103 Early Hints\r\nContent-Encoding: br\r\n");
            assert(answers.status.empty && client.requests.length == 1);
            wire.push(tconcat("\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", method == HTTPMethod.HEAD ? "" : "ab"));
            assert(client.running && client.requests.empty && answers.status[] == [200] && answers.text[] == (method == HTTPMethod.HEAD ? "" : "ab"));
        }

        // nor does the parser forget the method when it starts again on a cancelled request
        Answers answers;
        assert(!client.cancel(client.request(HTTPMethod.HEAD, "/a", &answers.take)));
        client.request(HTTPMethod.GET, "/b", &answers.take);
        wire.push("not HTTP\r\n");
        wire.push("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n");
        wire.push(ok);
        assert(client.running && answers.status[] == [200] && answers.text[] == "ab");

        client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }

    // what comes behind a response, or with nothing asked, answers no request, and the connection starts again
    enum ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n";
    foreach (method; [HTTPMethod.GET, HTTPMethod.HEAD])
        foreach (const(char)[] surplus; [ok ~ "xy", ok ~ "x", ok, ok[0 .. 20], "HTTP/1.1 204 x\r\n\r\n", "HTTP/1.1 101 x\r\n\r\n", "\r\n", "x"])
            foreach (own; [false, true])
                foreach (idle; [false, true])
                {
                    TestStream wire = Collection!TestStream().alloc("http-surplus-wire");
                    Collection!TestStream().add(wire);
                    wire.activate();
                    HTTPClient client = Collection!HTTPClient().alloc("http-surplus-client");
                    Collection!HTTPClient().add(client);
                    if (own)
                    {
                        client.remote(StringLit!"http://device");
                        client._conn.attach(client, wire);
                    }
                    else
                        client.stream(wire);
                    Collection!HTTPClient().update_all();

                    Answers first, second;
                    client.request(method, "/first", &first.take);
                    if (!idle)
                        client.request(HTTPMethod.GET, "/second", &second.take, null, null, null, String(), String(), &second.chunk);
                    const(char)[] response = method == HTTPMethod.HEAD ? ok : ok ~ "ab";
                    if (idle)
                    {
                        wire.push(response);
                        assert(client.running);
                        wire.push(surplus);
                    }
                    else
                        wire.push(tconcat(response, surplus));
                    assert(!client.running && wire.writes == 1 && first.status[] == [200], surplus);
                    assert(second.status.length == !idle && (idle || second.status[0] == 0) && second.text.empty, surplus);

                    if (!own)
                    {
                        reconnect();
                        Answers third;
                        client.request(HTTPMethod.GET, "/third", &third.take);
                        assert(wire.writes == 2);
                        wire.push(ok ~ "cd");
                        assert(client.running && third.status[] == [200] && third.text[] == "cd", surplus);
                    }
                    client.destroy();
                    if (!own)
                        wire.destroy();
                    Collection!HTTPClient().update_all();
                    Collection!Stream().update_all();
                }

    // however the client goes down, each request hears once, but for those cancelled
    foreach (cause; 0 .. 6)
    {
        TestStream wire = Collection!TestStream().alloc("http-lost-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-lost-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        Collection!HTTPClient().update_all();

        Answers answers, cancelled;
        HTTPMessage*[2] gone;
        foreach (ref request; gone)
        {
            request = client.request(HTTPMethod.GET, "/gone", &cancelled.take);
            client.request(HTTPMethod.GET, "/a", &answers.take);
        }
        assert(!client.cancel(gone[0]) && client.cancel(gone[1]));
        final switch (cause)
        {
            case 0: wire.push(ok ~ "abcd"); break;
            case 1: wire.restart(); break;
            case 2: client.restart(); break;
            case 3: client.disabled = true; break;
            case 4: client.destroy(); break;
            case 5: // the line refuses the next request
                wire.fail_write = true;
                wire.send_bytes("x");
                wire.push(ok ~ "ab");
                break;
        }
        foreach (_; 0 .. 2)
        {
            reconnect();
            assert(answers.status[] == [0, 0] && cancelled.status.empty);
        }
        if (cause != 4)
            client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }

    // a request refused at once is null, and its handler never hears
    foreach (cause; [false, true])
    {
        TestStream wire = Collection!TestStream().alloc("http-refused-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-refused-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        Collection!HTTPClient().update_all();

        Answers answers;
        if (cause)
        {
            wire.fail_write = true;
            wire.send_bytes("x");
        }
        assert(!client.request(HTTPMethod.GET, "/a", &answers.take, null, null, null, cause ? String() : StringLit!"user-without-password"));
        assert(!client.running && client.requests.empty);
        wire.fail_write = false;
        wire.restart();
        reconnect();
        assert(client.running && answers.status.empty);
        client.request(HTTPMethod.GET, "/a", &answers.take);
        wire.push(ok ~ "ab");
        assert(answers.status[] == [200]);

        client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }

    // an answer that comes inside the send waits for the call to return, and so does the loss of the connection
    static struct Held
    {
        string[2] answer;
        string text;
        ushort status;
        bool close;
        bool running;   // the client, once it has read the answer
    }

    enum answer = ok ~ "ab";
    enum switching = "HTTP/1.1 101 Switching Protocols\r\n\r\n";
    static immutable string oversize = "HTTP/1.1 200 OK\r\nContent-Length: 9000\r\n\r\n";
    static immutable char[9000] filler = 'x';
    enum interim = "HTTP/1.1 100 Continue\r\n\r\n";
    enum interims = interim ~ "HTTP/1.1 102 Processing\r\nContent-Length: 5\r\n\r\nHTTP/1.1 103 Early Hints\r\n\r\n";
    static immutable Held[18] held = [
        Held([interim ~ answer, ""], "ab", 200, false, true),
        Held([interim ~ answer, ""], "ab", 200, true, false),
        Held([interim[0 .. 10], interim[10 .. $] ~ answer], "ab", 200, true, false),
        Held([interims ~ answer, ""], "ab", 200, true, false),
        Held([interims ~ answer[0 .. 25], answer[25 .. $]], "ab", 200, true, false),
        Held([interim ~ answer, interim ~ answer], "ab", 200, true, false),
        Held([interims, ""], "", 0, true, false),
        Held([answer, ""], "ab", 200, false, true),
        Held([answer[0 .. 25], answer[25 .. $]], "ab", 200, false, true),
        Held([answer, ""], "ab", 200, true, false),
        Held([answer[0 .. $ - 1], ""], "", 0, true, false),
        Held(["", ""], "", 0, true, false),
        Held([answer, answer], "ab", 200, false, false),
        Held([answer, answer], "ab", 200, true, false),
        Held(["not HTTP\r\n", ""], "", 0, false, false),
        Held([switching, ""], "", 0, false, true),
        Held([switching, ""], "", 0, true, false),
        Held([oversize, filler[]], "", 0, false, false),
    ];
    foreach (ref h; held)
        foreach (own; [false, true])
            foreach (sink; [false, true])
            {
                TestStream wire = Collection!TestStream().alloc("http-held-wire");
                Collection!TestStream().add(wire);
                wire.activate();
                HTTPClient client = Collection!HTTPClient().alloc("http-held-client");
                Collection!HTTPClient().add(client);
                client.max_response_body = 100;
                if (own)
                {
                    client.remote(StringLit!"http://device");
                    client._conn.attach(client, wire);
                }
                else
                    client.stream(wire);
                Collection!HTTPClient().update_all();

                Answers first, second;
                wire.answer = h.answer;
                wire.close = h.close;
                HTTPMessage* request = client.request(HTTPMethod.GET, "/first", &first.take, null, null, null, String(), String(), sink ? &first.chunk : null);
                assert(client.running && client.requests[] == [request] && first.status.empty && first.text.empty, h.answer[0]);
                wire.answer = wire.answer.init;
                wire.close = false;
                if (h.close)
                {
                    assert(!client.request(HTTPMethod.GET, "/lost", &second.take));
                    if (own)
                        wire.destroy();
                    if (own || sink) // else the stream is still down when the answer is read
                        foreach (_; 0 .. 2)
                            Collection!Stream().update_all();
                    assert(own || wire.running == sink);
                }
                client.update();
                bool switched = h.answer[0] == switching && !h.close;
                assert(client.running == (h.running && !(own && switched)) && client._switched == (switched && !own), h.answer[0]);
                assert(first.status[] == [h.status] && (sink && !h.status || first.text[] == h.text), h.answer[0]);

                if (!own && !switched)
                {
                    reconnect();
                    assert(client.running && wire.running);
                    client.request(HTTPMethod.GET, "/second", &second.take);
                    wire.push(answer);
                    assert(second.status[] == [200] && second.text[] == "ab");
                }
                ObjectRef!Stream left = wire;
                client.destroy();
                Collection!HTTPClient().update_all();
                Collection!Stream().update_all();
                if (Stream s = left)
                    s.destroy(); // the client had already let go of it
                Collection!Stream().update_all();
                assert(first.status.length == 1);
            }

    // the rest of a held answer follows it, a cancelled one is read in silence, and one asked for in a callback waits its turn
    {
        static struct Chain
        {
        nothrow @nogc:
            HTTPClient client;
            uint calls, depth;
            int next(ref const HTTPMessage response)
            {
                assert(!depth++ && response.status_code == 200);
                scope (exit) --depth;
                ++calls;
                assert(client.request(HTTPMethod.GET, "/next", &next));
                return 0;
            }
        }

        TestStream wire = Collection!TestStream().alloc("http-chain-wire");
        Collection!TestStream().add(wire);
        wire.activate();
        HTTPClient client = Collection!HTTPClient().alloc("http-chain-client");
        Collection!HTTPClient().add(client);
        client.stream(wire);
        Collection!HTTPClient().update_all();

        Answers answers;
        wire.answer[0] = answer[0 .. 25];
        client.request(HTTPMethod.GET, "/a", &answers.take);
        wire.push(answer[25 .. $]);
        assert(answers.status[] == [200] && answers.text[] == "ab");

        wire.answer[0] = answer;
        assert(!client.cancel(client.request(HTTPMethod.GET, "/b", &answers.take)));
        client.update();
        assert(client.running && client.requests.empty && answers.status.length == 1);

        // two answers held as the stream closes: the second is not for the request queued behind
        foreach (back; [false, true])
        {
            Answers first, second, queued;
            wire.answer = wire.answer.init;
            wire.writes = 0;
            client.request(HTTPMethod.GET, "/first", &first.take);
            client.request(HTTPMethod.GET, "/second", &second.take);
            client.request(HTTPMethod.GET, "/queued", &queued.take);
            wire.answer = [interim ~ answer, interim ~ answer];
            wire.close = true;
            wire.push(answer);
            wire.answer = wire.answer.init;
            wire.close = false;
            assert(first.status[] == [200] && second.status.empty && client.requests.length == 2);
            if (back)
                foreach (_; 0 .. 2)
                    Collection!Stream().update_all();
            assert(wire.running == back);
            client.update();
            assert(second.status[] == [200] && second.text[] == "ab" && queued.status[] == [0] && queued.text.empty && wire.writes == 2);
            reconnect();
            assert(client.running);
        }
        wire.answer[0] = answer;
        wire.writes = 2;

        Chain chain = Chain(client);
        client.request(HTTPMethod.GET, "/c", &chain.next);
        assert(chain.calls == 0);
        foreach (i; 1 .. 4)
        {
            client.update();
            assert(chain.calls == i && wire.writes == i + 3 && client.requests.length == 1);
        }
        assert(!client.cancel(client.requests[0]));

        client.destroy();
        wire.destroy();
        Collection!HTTPClient().update_all();
        Collection!Stream().update_all();
    }
}
