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
import urt.result : StringResult;
import urt.string;
import urt.time;
import urt.variant : Variant;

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
                                 SupervisorProperties);
nothrow @nogc:

    ~this() {}

    enum type_name = "ota";
    enum path = "/apps/ota";
    enum collection_id = CollectionType.ota;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!OTAUpdater, id, flags);
        _reboot_delay = 500.msecs;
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

    version (linux)
    {
        alias SupervisorProperties = AliasSeq!(Prop!("commit-time", commit_time),
                                               Prop!("watchdog", watchdog),
                                               Prop!("max-fail", max_fail));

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
    }
    else
    {
        alias SupervisorProperties = AliasSeq!();

        // Older builds saved these on every platform, and refusing one would lose the whole updater.
        override StringResult set_unknown_property(scope const(char)[] property, ref const Variant value)
        {
            if (property == "commit-time" || property == "watchdog" || property == "max-fail")
            {
                log.warning("ignored ", property, ", which only Linux uses");
                return StringResult.success;
            }
            return super.set_unknown_property(property, value);
        }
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

        version (linux)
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
        if (_handle != 0)
            abandon_upload();
        return CompletionStatus.complete;
    }


private:

    enum stalled_after = 10.seconds;

    ObjectRef!HTTPServer _http_server;
    String _uri;
    HTTPMethod _method = HTTPMethod.PUT;
    Duration _reboot_delay;
    version (linux)
    {
        Duration _commit_time = 30.seconds;
        Duration _watchdog = 5.seconds;
        uint _max_fail = 3;
    }
    bool _registered;
    bool _subscribed;
    Stream _uploader;
    MonoTime _last_chunk;
    Indication _upgrading;
    uint _handle;
    size_t _total;
    size_t _received;
    size_t _next_progress_log;

    void server_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    void uploader_state_change(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.offline)
            return;
        log.warning("upload cut off at ", _received, " of ", _total, " bytes");
        abandon_upload();
    }

    void release_uploader()
    {
        _uploader.unsubscribe(&uploader_state_change);
        _uploader = null;
    }

    void abandon_upload()
    {
        release_uploader();
        ota_abort(_handle);
        _handle = 0;
        end_indication(_upgrading);
    }

    StreamingChunkHandler begin_request(ref const HTTPMessage req, ref Stream stream)
    {
        size_t partition = ota_partition_size();
        if (req.contentLength == 0)
            return reject(stream, req, 411, "Content-Length required");
        if (req.contentLength > partition)
            return reject(stream, req, 413, "firmware too large for partition");

        // a client that vanishes never closes its connection
        if (_handle != 0 && getTime() - _last_chunk >= stalled_after)
            _uploader.destroy();
        if (_handle != 0)
            return reject(stream, req, 503, "OTA already in progress");

        int err = ota_begin(req.contentLength, _handle);
        if (err != 0)
        {
            log.error("ota_begin failed: ", err);
            return reject(stream, req, 500, "ota_begin failed");
        }

        _uploader = stream;
        _uploader.subscribe(&uploader_state_change);
        _last_chunk = getTime();
        _upgrading = indicate(Gesture.upgrading);
        _total = req.contentLength;
        _received = 0;
        _next_progress_log = _total / 10;

        log.notice("receiving ", req.contentLength, " bytes");
        return &on_chunk;
    }

    int on_chunk(ref const HTTPMessage req, const(ubyte)[] chunk, bool final_chunk, ref Stream stream)
    {
        if (stream !is _uploader)
            return -1;
        if (chunk.length > 0)
        {
            _last_chunk = getTime();
            int err = ota_write(_handle, chunk);
            if (err != 0)
            {
                log.error("ota_write failed: ", err);
                abandon_upload();
                send_response(stream, req, 500, "ota_write failed");
                return -1;
            }
            _received += chunk.length;
            while (_total > 0 && _received >= _next_progress_log && _next_progress_log < _total)
            {
                uint pct = cast(uint)((_received * 100) / _total);
                log.info("progress ", pct, "% (", _received, "/", _total, " bytes)");
                _next_progress_log += _total / 10;
            }
        }

        if (final_chunk)
        {
            release_uploader();
            int err = ota_end(_handle);
            _handle = 0;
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

unittest
{
    import apps.automation : Automation;
    import manager.expression : EvalContext, free_expression, parse_expression;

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