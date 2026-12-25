module apps.ota;

version (ota):

import driver.system;

version (unittest)
    private enum has_ota = true;    // staged in memory, so a test runs on any host and touches no slot

static if (!has_ota)
    pragma(msg, "Warning: OTA not supported on platform!");

static if (has_ota):

import urt.driver.ota : ota_activation_unknown;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.panel : Gesture, Indication, end_indication, indicate;
import apps.automation : AutomationModule;
import manager.plugin;
import manager.value : NonnegativeDuration;

import protocol.http.message;
import protocol.http.server;

import router.stream;

nothrow @nogc:


final class OTAUpdater : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("http-server", http_server),
                                 Prop!("uri", uri),
                                 Prop!("method", method),
                                 Prop!("reboot-delay", reboot_delay),
                                 Prop!("commit-time", commit_time),
                                 Prop!("watchdog", watchdog),
                                 Prop!("max-fail", max_fail));
nothrow @nogc:

    ~this() {}

    enum type_name = "ota";
    enum path = "/apps/ota";
    enum collection_id = CollectionType.ota;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!OTAUpdater, id, flags);
        _reboot_delay = 500.msecs;
        _commit_time = 30.seconds;
        _watchdog = 5.seconds;
        _max_fail = 3;
    }

    inout(HTTPServer) http_server() inout pure
        => _http_server.get();
    final void http_server(HTTPServer value)
    {
        // compared as references, since one whose server is gone reads as null but still names it
        ObjectRef!HTTPServer server = value;
        if (_http_server == server)
            return;
        shutdown();
        _http_server = server;
        mark_set!(typeof(this), "http-server")();
        restart();
    }

    const(char)[] uri() const pure
        => _uri[];
    void uri(const(char)[] value)
    {
        _uri = value.make_string();
        mark_set!(typeof(this), "uri")();
        restart();
    }

    HTTPMethod method() const pure
        => _method;
    void method(HTTPMethod value)
    {
        if (_method == value)
            return;
        _method = value;
        mark_set!(typeof(this), "method")();
        restart();
    }

    Duration reboot_delay() const pure
        => _reboot_delay;
    void reboot_delay(NonnegativeDuration delay)
    {
        _reboot_delay = delay.value;
        mark_set!(typeof(this), "reboot-delay")();
    }

    Duration commit_time() const pure
        => _commit_time;
    void commit_time(Duration value)
    {
        _commit_time = value;
        mark_set!(typeof(this), "commit-time")();
    }

    Duration watchdog() const pure
        => _watchdog;
    void watchdog(Duration value)
    {
        _watchdog = value;
        mark_set!(typeof(this), "watchdog")();
    }

    uint max_fail() const pure
        => _max_fail;
    void max_fail(uint value)
    {
        _max_fail = value;
        mark_set!(typeof(this), "max-fail")();
    }

protected:

    override bool validate() const
        => _http_server.get() !is null && _uri.length > 0 && ota_supported();

    override CompletionStatus startup()
    {
        if (!_http_server || !_http_server.running)
            return CompletionStatus.continue_;

        if (!_http_server.add_uri_handler(_method, _uri[], &begin_request))
        {
            log.error("failed to register handler at ", _uri);
            return CompletionStatus.error;
        }
        _http_server.subscribe(&server_state_change);
        _registered = true;

        ota_push_policy(cast(uint)_commit_time.as!"seconds", cast(uint)_watchdog.as!"msecs", _max_fail);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_registered)
        {
            _http_server.unsubscribe(&server_state_change);
            _http_server.remove_uri_handler(HTTPMethodSet.any, &begin_request);
            _registered = false;
        }
        if (_upload)
        {
            // the session must not deliver the rest to an updater that may be gone
            Stream stream = _upload;
            abort_upload();
            stream.destroy();
        }
        return CompletionStatus.complete;
    }


private:

    ObjectRef!HTTPServer _http_server;
    String _uri;
    HTTPMethod _method = HTTPMethod.PUT;
    Duration _reboot_delay;
    Duration _commit_time;
    Duration _watchdog;
    uint _max_fail;
    bool _registered;
    Indication _upgrading;
    Stream _upload;
    uint _handle;
    size_t _total;
    size_t _received;
    size_t _next_progress_log;
    size_t _chunks_since_progress;
    size_t _min_chunk_size;
    size_t _max_chunk_size;

    void server_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    // whatever cuts a request short, its session closes the stream
    void upload_state_change(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.offline)
            return;
        log.warning("upload cut short at ", _received, "/", _total, " bytes");
        abort_upload();
    }

    void abort_upload()
    {
        ota_abort(_handle);
        end_upload();
        end_indication(_upgrading);
    }

    void end_upload()
    {
        _upload.unsubscribe(&upload_state_change);
        _upload = null;
        _handle = 0;
    }

    StreamingChunkHandler begin_request(ref const HTTPMessage req, ref Stream stream)
    {
        if (_upload)
            return reject(stream, req, 503, "OTA already in progress");

        size_t partition = ota_partition_size();
        if (req.contentLength == 0)
            return reject(stream, req, 411, "Content-Length required");
        if (req.contentLength > partition)
            return reject(stream, req, 413, "firmware too large for partition");

        int err = ota_begin(req.contentLength, _handle);
        if (err != 0)
        {
            log.error("ota_begin failed: ", err);
            return reject(stream, req, 500, "ota_begin failed");
        }

        _upload = stream;
        stream.subscribe(&upload_state_change);
        _upgrading = indicate(Gesture.upgrading);
        _total = req.contentLength;
        _received = 0;
        _next_progress_log = _total / 10;
        _chunks_since_progress = 0;
        _min_chunk_size = size_t.max;
        _max_chunk_size = 0;

        log.notice("receiving ", req.contentLength, " bytes");
        return &on_chunk;
    }

    int on_chunk(ref const HTTPMessage req, const(ubyte)[] chunk, bool final_chunk, ref Stream stream)
    {
        if (chunk.length > 0)
        {
            int err = ota_write(_handle, chunk);
            if (err != 0)
            {
                log.error("ota_write failed: ", err);
                abort_upload();
                send_response(stream, req, 500, "ota_write failed");
                return -1;
            }
            _received += chunk.length;
            ++_chunks_since_progress;
            if (chunk.length < _min_chunk_size) _min_chunk_size = chunk.length;
            if (chunk.length > _max_chunk_size) _max_chunk_size = chunk.length;
            while (_total > 0 && _received >= _next_progress_log && _next_progress_log < _total)
            {
                uint pct = cast(uint)((_received * 100) / _total);
                log.info("progress ", pct, "% (", _received, "/", _total, " bytes, ",
                         _chunks_since_progress, " chunks min=", _min_chunk_size, " max=", _max_chunk_size, ")");
                _next_progress_log += _total / 10;
                _chunks_since_progress = 0;
                _min_chunk_size = size_t.max;
                _max_chunk_size = 0;
            }
        }

        if (final_chunk)
        {
            int err = ota_end(_handle);
            end_upload();
            if (err != 0)
            {
                immutable message = err == ota_activation_unknown
                    ? "OTA activation unknown. The image may install on reboot."
                    : "ota_end failed";
                log.error("OTA error ", err, ": ", message);
                end_indication(_upgrading);
                send_response(stream, req, 500, message);
                return -1;
            }

            send_response(stream, req, 200, "OTA accepted, rebooting");
            log.notice("complete, rebooting in ", _reboot_delay);
            get_module!AutomationModule.schedule_oneshot(_reboot_delay, "/system/reboot");
        }
        return 0;
    }

    StreamingChunkHandler reject(ref Stream stream, ref const HTTPMessage req, ushort code, const(char)[] reason)
    {
        send_response(stream, req, code, reason);
        log.warning(code, " ", reason);
        return null;
    }

    void send_response(ref Stream stream, ref const HTTPMessage req, ushort code, const(char)[] body_)
    {
        HTTPMessage response = create_response(req.http_version, code, StringLit!"text/plain", body_);
        respond(stream, response);
    }
}


struct OTAModule
{
    mixin DeclareStaticModule!"apps.ota";
nothrow @nogc:

    static void init()
    {
        g_app.console.register_collection!OTAUpdater();
    }

    static void update()
    {
        Collection!OTAUpdater().update_all();
    }
}


version (unittest):

import manager.panel : indicating;
import urt.array : Array;
import urt.mem.pagepool : Page, page_free;
import urt.string.format : tconcat;

public void test_ota(Application app)
{
    import apps.automation : Automation;
    import manager.expression : EvalContext, free_expression, parse_expression;
    import urt.variant : Variant;

    auto updater = Collection!OTAUpdater().alloc("test-ota");
    scope(exit) free(updater);
    foreach (input; ["-1s", "-1ns", "-0.1ns", `"-1ns"`, `"-0.1ns"`])
    {
        const(char)[] text = input;
        auto expr = parse_expression(text);
        assert(expr && !text.length);
        scope(exit) free_expression(expr);
        EvalContext ctx;
        Variant invalid = expr.evaluate(ctx);
        assert(input[0] == '"' ? invalid.isString : invalid.isDuration);
        if (input == "-0.1ns")
            assert(invalid.asDuration == Duration.zero);
        assert(!updater.set("reboot-delay", invalid));
        assert(updater.reboot_delay == 500.msecs);
    }
    Variant delay = Variant("0s");
    assert(updater.set("reboot-delay", delay));
    assert(updater.reboot_delay == Duration.zero);

    auto once = get_module!AutomationModule.schedule_oneshot(updater.reboot_delay, "/device/print");
    assert(once && once.run_count == 0);
    app.process_due();
    assert(once.run_count == 1 && once.next_run() == SysTime());
    app.process_due();
    assert(once.run_count == 1);
    once.destroy();
    Collection!Automation().update_all();

    auto rule = Collection!Automation().alloc("test-schedule");
    scope(exit) free(rule);
    const(Automation) view = rule;
    Variant interval = Variant("5s");
    assert(rule.set("schedule", interval));
    assert(view.on()[0] == "every:5s");
    foreach (input; ["0s", "-1s"])
    {
        interval = Variant(input);
        assert(!rule.set("schedule", interval));
        assert(view.on()[0] == "every:5s");
    }

    test_binding();
    test_interrupted_upload();
}

private:

struct Staged
{
    uint handle, last;
    size_t size, received;
    bool bootable, fail_write;
}

__gshared Staged g_staged;

bool ota_supported()
    => true;

size_t ota_partition_size()
    => 100;

void ota_push_policy(uint, uint, uint)
{
}

int ota_begin(size_t image_size, ref uint handle)
{
    if (g_staged.handle)
        return -1;
    handle = ++g_staged.last;
    g_staged = Staged(handle, handle, image_size);
    return 0;
}

int ota_write(uint handle, const(ubyte)[] data)
{
    if (!handle || handle != g_staged.handle || g_staged.fail_write)
        return -1;
    g_staged.received += data.length;
    return 0;
}

int ota_end(uint handle)
{
    if (!handle || handle != g_staged.handle)
        return -1;
    g_staged.handle = 0;
    g_staged.bootable = g_staged.received == g_staged.size;
    return g_staged.bootable ? 0 : -1;
}

void ota_abort(uint handle)
{
    if (handle == g_staged.handle)
        g_staged.handle = 0;
}

final class Line : Stream
{
nothrow @nogc:
    enum type_name = "ota-test-line";
    ~this() {}
    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!Line, id, flags);
    }
    override size_t tx_request() const
        => size_t.max;
    override void queue_tx_page(Page* page)
    {
        output ~= cast(const(char)[])page.data;
        page_free(page);
    }
    void receive(const(char)[] text)
    {
        incoming(text, getTime());
    }
    Array!char output;
}

Line connect(HTTPServer server, const(char)[] text)
{
    Line line = Collection!Line().create(Collection!Line().generate_name("ota-test-line"));
    assert(line && line.running);
    server.test_serve(line);
    line.receive(text);
    return line;
}

HTTPServer serve(const(char)[] name)
{
    HTTPServer server = Collection!HTTPServer().create(name);
    server.test_serve(null);
    assert(server.running);
    return server;
}

void settle()
{
    foreach (_; 0 .. 4)
    {
        Collection!OTAUpdater().update_all();
        Collection!HTTPServer().update_all();
        Collection!Stream().update_all();
    }
}

// whether a request reaches the updater, which refuses one with no body
bool claimed(HTTPServer server, const(char)[] method = "PUT")
{
    Line line = connect(server, tconcat(method, " /ota HTTP/1.1\r\nHost: x\r\n\r\n"));
    bool taken = line.output[].startsWith("HTTP/1.1 411 ");
    assert(taken || line.output[].startsWith("HTTP/1.1 404 "));
    line.destroy();
    settle();
    return taken;
}

void test_binding()
{
    HTTPServer server = serve("ota-test-http");
    HTTPServer other = serve("ota-test-other");
    OTAUpdater updater = Collection!OTAUpdater().create("ota-test", ObjectFlags.none, NamedArgument("http-server", server), NamedArgument("uri", "/ota"));
    settle();
    assert(updater.running && claimed(server) && !claimed(other));

    updater.http_server = other;
    settle();
    assert(updater.running && !claimed(server) && claimed(other));

    updater.method = HTTPMethod.POST;
    settle();
    assert(updater.running && claimed(other, "POST") && !claimed(other, "PUT"));
    updater.method = HTTPMethod.PUT;

    updater.reset("http-server");
    settle();
    assert(!updater.running && !claimed(other));

    // the shutdown of an object being disabled comes after the binding has changed
    updater.http_server = server;
    settle();
    assert(claimed(server));
    updater.disabled = true;
    updater.http_server = null;
    settle();
    assert(!claimed(server));
    updater.disabled = false;

    // a binding cleared while its server is gone does not come back with the server
    updater.http_server = server;
    settle();
    server.destroy();
    settle();
    assert(!updater.running && !updater.http_server);
    updater.http_server = null;
    server = serve("ota-test-http");
    settle();
    assert(!updater.running && !claimed(server));

    updater.destroy();
    server.destroy();
    other.destroy();
    settle();
}

void test_interrupted_upload()
{
    import apps.automation : Automation;

    enum head = "PUT /ota HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\n";
    enum Cut { client, fault, updater_disabled, updater_changed, server_changed, server_cleared, updater_destroyed, server_disabled, server_destroyed }

    foreach (cut; Cut.min .. cast(Cut)(Cut.max + 1))
    {
        HTTPServer server = serve("ota-test-http");
        HTTPServer other = serve("ota-test-other");
        HTTPServer bound = server;
        // the reboot an accepted image schedules must never come
        OTAUpdater updater = Collection!OTAUpdater().create("ota-test", ObjectFlags.none, NamedArgument("http-server", server), NamedArgument("uri", "/ota"), NamedArgument("reboot-delay", 3600.seconds));
        settle();
        assert(updater.running);

        Line first = connect(server, tconcat(head, "abcd"));
        assert(g_staged.handle && g_staged.received == 4 && indicating(updater._upgrading));

        // one refused beside it takes nothing from it, coming or going
        Line second = connect(server, tconcat(head, "wxyz"));
        assert(second.output[].startsWith("HTTP/1.1 503 "));
        settle();
        assert(Collection!Line().item_count == 1 && g_staged.handle && g_staged.received == 4);

        final switch (cut)
        {
            case Cut.client:
                first.destroy();
                break;
            case Cut.fault:
                g_staged.fail_write = true;
                first.receive("ef");
                assert(first.output[].startsWith("HTTP/1.1 500 "));
                break;
            case Cut.updater_disabled:
                updater.disabled = true;
                Collection!OTAUpdater().update_all();
                break;
            case Cut.updater_changed:
                updater.uri = "/ota";
                break;
            case Cut.server_changed:
                updater.http_server = bound = other;
                break;
            case Cut.server_cleared:
                updater.reset("http-server");
                break;
            case Cut.updater_destroyed:
                updater.destroy();
                break;
            case Cut.server_disabled:
                server.disabled = true;
                break;
            case Cut.server_destroyed:
                server.destroy();
                break;
        }
        assert(!g_staged.handle && !g_staged.bootable, "the staged image outlives its upload");

        if (cut < Cut.updater_destroyed)
        {
            assert(!indicating(updater._upgrading));
            updater.disabled = false;
            if (cut == Cut.server_cleared)
            {
                Collection!OTAUpdater().update_all();
                assert(!updater.running);
                updater.http_server = bound = other;
            }
            foreach (_; 0 .. 4)
                Collection!OTAUpdater().update_all();
            Line next = connect(bound, tconcat(head, "abcd"));
            assert(g_staged.handle, "an upload cut short refuses the next");
            first.receive("ef");
            assert(g_staged.received == 4, "bytes of the upload cut short reach the next");
            next.receive("efghij");
            assert(next.output[].startsWith("HTTP/1.1 200 ") && g_staged.bootable && !g_staged.handle);
            foreach (reboot; Collection!Automation().values)
                reboot.destroy();
            Collection!Automation().update_all();
            next.destroy();
            assert(g_staged.bootable);
            end_indication(updater._upgrading);
        }
        assert(cut == Cut.fault || !first.running, "the connection outlives the updater it feeds");
        assert(bound is server || !claimed(server), "the old server keeps the route");
        if (cut != Cut.updater_destroyed)
            updater.destroy();
        if (cut != Cut.server_destroyed)
            server.destroy();
        other.destroy();
        settle();
        assert(Collection!Line().item_count == 0);
    }
}
