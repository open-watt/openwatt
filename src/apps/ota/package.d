module apps.ota;

version (ota):

import driver.system;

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
        if (_http_server is value)
            return;
        if (_subscribed)
        {
            _http_server.unsubscribe(&server_state_change);
            _subscribed = false;
        }
        _http_server = value;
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
        _registered = true;
        _http_server.subscribe(&server_state_change);
        _subscribed = true;

        ota_push_policy(cast(uint)_commit_time.as!"seconds", cast(uint)_watchdog.as!"msecs", _max_fail);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            _http_server.unsubscribe(&server_state_change);
            _subscribed = false;
        }
        if (_registered)
        {
            _http_server.remove_uri_handler(_method, &begin_request);
            _registered = false;
        }
        if (_finishing)
            return CompletionStatus.continue_;
        abort_upload();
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
    bool _subscribed;
    Indication _upgrading;
    uint _handle;
    size_t _total;
    size_t _received;
    size_t _next_progress_log;
    size_t _chunks_since_progress;
    size_t _min_chunk_size;
    size_t _max_chunk_size;

    ObjectRef!Stream _stream;
    HTTPVersion _reply_version;
    bool _finishing;

    void release_stream()
    {
        if (auto stream = _stream.get)
            stream.unsubscribe(&stream_state_change);
        _stream = null;
    }

    void stream_state_change(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.offline)
            return;
        if (_finishing)
            release_stream();
        else
            abort_upload();
    }

    void abort_upload()
    {
        release_stream();
        if (_handle == 0)
            return;
        ota_abort(_handle);
        _handle = 0;
        end_indication(_upgrading);
    }

    void server_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    StreamingChunkHandler begin_request(ref const HTTPMessage req, ref Stream stream)
    {
        if (_handle != 0)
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

        _upgrading = indicate(Gesture.upgrading);
        _total = req.contentLength;
        _received = 0;
        _next_progress_log = _total / 10 + 1;
        _chunks_since_progress = 0;
        _min_chunk_size = size_t.max;
        _max_chunk_size = 0;

        _stream = stream;
        stream.subscribe(&stream_state_change);

        log.notice("receiving ", req.contentLength, " bytes");
        return &on_chunk;
    }

    int on_chunk(ref const HTTPMessage req, const(ubyte)[] chunk, bool final_chunk, ref Stream stream)
    {
        // The updater has restarted since this upload began.
        if (stream !is _stream.get)
            return -1;
        if (chunk.length > 0)
        {
            int err = ota_write(_handle, chunk);
            if (err != 0)
            {
                log.error("ota_write failed: ", err);
                abort_upload();
                send_response(stream, req.http_version, 500, "ota_write failed");
                return -1;
            }
            _received += chunk.length;
            ++_chunks_since_progress;
            if (chunk.length < _min_chunk_size) _min_chunk_size = chunk.length;
            if (chunk.length > _max_chunk_size) _max_chunk_size = chunk.length;
            while (_received >= _next_progress_log && _next_progress_log < _total)
            {
                uint pct = cast(uint)((_received * 100) / _total);
                log.info("progress ", pct, "% (", _received, "/", _total, " bytes, ",
                         _chunks_since_progress, " chunks min=", _min_chunk_size, " max=", _max_chunk_size, ")");
                _next_progress_log += _total / 10 + 1;
                _chunks_since_progress = 0;
                _min_chunk_size = size_t.max;
                _max_chunk_size = 0;
            }
        }

        if (final_chunk)
        {
            _finishing = true;
            _reply_version = req.http_version;
            ota_finish(_handle, &upload_finished);
            if (_finishing)
                respond_later(stream);
        }
        return 0;
    }

    void upload_finished(int result)
    {
        auto stream = _stream.get;
        release_stream();
        _finishing = false;
        _handle = 0;

        const(char)[] message = "OTA accepted, rebooting";
        if (result == 0)
        {
            log.notice("complete, rebooting in ", _reboot_delay);
            g_app.schedule(get_time() + _reboot_delay, (MonoTime) { system_reboot(); });
        }
        else
        {
            message = result == ota_activation_unknown
                ? "OTA activation unknown. The image may install on reboot."
                : "OTA failed";
            log.error("OTA error ", result, ": ", message);
            end_indication(_upgrading);
        }
        if (stream)
            send_response(stream, _reply_version, result == 0 ? 200 : 500, message);
    }

    StreamingChunkHandler reject(ref Stream stream, ref const HTTPMessage req, ushort code, const(char)[] reason)
    {
        send_response(stream, req.http_version, code, reason);
        log.warning(code, " ", reason);
        return null;
    }

    void send_response(ref Stream stream, HTTPVersion version_, ushort code, const(char)[] body_)
    {
        HTTPMessage response = create_response(version_, code, StringLit!"text/plain", body_);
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

unittest
{
    import apps.automation : Automation, AutomationModule;
    import manager.expression : EvalContext, free_expression, parse_expression;
    import urt.variant : Variant;

    auto app = create_application();
    scope(exit) shutdown_application();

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
}