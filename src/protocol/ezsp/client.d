module protocol.ezsp.client;

version (ezsp):

import urt.array;
import urt.endian;
import urt.fibre;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.meta : AliasSeq;
import urt.result;
import urt.string;
import urt.time;
import urt.traits;

import manager.base;
import manager.plugin;

import router.iface;
import router.stream;

import protocol.ezsp;
import protocol.ezsp.ashv2;

public import protocol.ezsp.commands;

//version = DebugMessageFlow;
//version = DebugZigbeeLatency;

nothrow @nogc:


//
// EZSP (EmberZNet Serial Protocol) is a protocol used by EmberZNet to communicate with the radio chip.
// https://www.silabs.com/documents/public/user-guides/ug100-ezsp-reference-guide.pdf
//

enum EZSPStackType : ubyte
{
    unknown = 0,
    router = 1,
    coordinator = 2
}

enum IsEZSPRequest(T) = is(typeof(T.Command) : ushort) && is(T.Request == struct) && is(T.Response == struct);

template EZSPArgs(T)
{
    static assert(IsEZSPRequest!T, T.stringof ~ " is not an EZSP command structure");
    alias EZSPArgs = typeof(T.Request.tupleof);
}

template EZSPResult(T)
{
    static assert(IsEZSPRequest!T, T.stringof ~ " is not an EZSP command structure");
    static if (T.Response.tupleof.length == 0)
        alias EZSPResult = void;
    else static if (T.Response.tupleof.length == 1)
        alias EZSPResult = typeof(T.Response.tupleof[0]);
    else
        alias EZSPResult = T.Response;
}

alias FailShim = void function(void*, void*, void*) nothrow @nogc;

struct EZSPReply(R)
{
    bool ok;
    static if (!is(EZSPResult!R == void))
        EZSPResult!R value;
}

final class EZSPClient : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("ash-stream", ash_stream),
                                 Prop!("ash-interface", ash_interface),
                                 Prop!("concurrency", concurrency),
                                 Prop!("stack-type", stack_type, "status"),
                                 Prop!("stack-version", stack_version, "status"),
                                 Prop!("protocol-version", protocol_version, "status"),
                                 Prop!("queued", queued_count, "status"),
                                 Prop!("peak-queue", peak_queue, "status"));
nothrow @nogc:

    ~this() {}

    enum type_name = "ezsp";
    enum path = "/protocol/ezsp/client";
    enum collection_id = CollectionType.ezsp;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!EZSPClient, id, flags);
    }

    // Properties...

    final inout(Stream) ash_stream() inout pure
        => _stream;
    final void ash_stream(Stream stream)
    {
        if (_stream is stream)
            return;
        _stream = stream;
        _ash_ext = null;
        mark_set!(typeof(this), [ "ash-stream", "ash-interface" ])();
        restart();
    }

    final inout(ASHInterface) ash_interface() inout pure
        => _ash_ext;
    final void ash_interface(ASHInterface iface)
    {
        if (_ash_ext is iface)
            return;
        _ash_ext = iface;
        _stream = null;
        mark_set!(typeof(this), [ "ash-interface", "ash-stream" ])();
        restart();
    }

    final ubyte concurrency() const pure
        => _concurrency;
    final StringResult concurrency(ubyte value)
    {
        if (value < 1 || value > 5)
            return StringResult("concurrency must be between 1 and 5");
        if (_concurrency == value)
            return StringResult.success;

        ubyte previous = _concurrency;
        _concurrency = value;
        if (_ash)
        {
            StringResult result = _ash.window(value);
            if (!result)
            {
                _concurrency = previous;
                return result;
            }
        }
        mark_set!(typeof(this), "concurrency")();
        if (running)
            send_queued_message();
        return StringResult.success;
    }

    final EZSPStackType stack_type() const pure
        => _stack_type;

    final String stack_version() const pure
        => _stack_version;

    final ubyte protocol_version() const pure
        => _known_version;

    final size_t queued_count() const pure
        => _queued_requests.length;
    final ushort peak_queue() const pure
        => _peak_queue;

    // API...

    final void reboot_ncp()
    {
        // the RST that reconnects ASH resets the NCP; a queued ResetNode would die with our own restart
        if (_ash)
            _ash.restart();
        else
            restart();
    }

    EZSPReply!R request(R)(auto ref EZSPArgs!R args)
        if (IsEZSPRequest!R)
    {
        import urt.util : InPlace, Default;

        assert(is_in_fibre(), "EZSPClient.request() must be called from a fibre context");

        struct Result
        {
            YieldEZSP e;
            bool failed;
            static if (!is(EZSPResult!R == void))
                EZSPResult!R result;
        }

        Result r;
        auto ev = InPlace!YieldEZSP(Default);
        r.e = ev;

        static void response(void* user_data, typeof(R.Response.tupleof) results)
        {
            Result* r = cast(Result*)user_data;
            r.e.finished = true;
            enum numResults = R.Response.tupleof.length;
            static if (numResults > 1)
            {
                static foreach (i; 0 .. numResults)
                    r.result.tupleof[i] = results[i];
            }
            else static if (numResults == 1)
                r.result = results[0];
        }

        static void on_fail(void*, void*, void* user_data)
        {
            Result* r = cast(Result*)user_data;
            r.failed = true;
            r.e.finished = true;
        }

        EZSPReply!R reply;
        if (!aborting())
        {
            if (!send_command!R(&response, forward!args, cast(void*)&r, 1, false, &on_fail))
                return reply;
            bool aborted = yield(ev) == YieldResult.aborted;
            if (aborted && !ev.finished)
                cancel_request(cast(void*)&r);
            reply.ok = !aborted && ev.finished && !r.failed;
        }
        static if (!is(EZSPResult!R == void))
        {
            if (reply.ok)
                reply.value = r.result;
        }
        return reply;
    }

    package(protocol) bool lookup_pending(uint request)
    {
        foreach (ref req; _queued_requests)
            if (req.cmd == EZSP_LookupEui64ByNodeId.Command && cast(size_t)req.user_data == request)
                return true;
        return false;
    }

    final void cancel_request(void* user_data)
    {
        foreach (i; 0 .. _queued_requests.length)
        {
            if (_queued_requests[i].user_data !is user_data)
                continue;

            auto fail = _queued_requests[i].fail_shim;
            void* cb = _queued_requests[i].cb_funcptr, inst = _queued_requests[i].cb_instance;
            forget_request(i);
            if (fail)
                fail(cb, inst, user_data);
            return;
        }
    }

    final void cancel_requests_for(const(void)* instance)
    {
        for (size_t i = _queued_requests.length; i-- > 0; )
        {
            if (_queued_requests[i].cb_instance is instance)
                forget_request(i);
        }
    }

    final void set_message_handler(void delegate(ubyte, ushort, const(ubyte)[]) nothrow @nogc callback) pure
    {
        _message_handler = callback;
    }

    template set_callback_handler(EZSP_Command)
        if (IsEZSPRequest!EZSP_Command)
    {
        alias ResponseParams = typeof(EZSP_Command.Response.tupleof);

        final void set_callback_handler(Callback)(Callback response_handler, void* user_data = null)
        {
            if (response_handler is null)
            {
                ushort command = EZSP_Command.Command;
                _command_handlers.remove(command);
                return;
            }
            static if (!is(Callback == typeof(null)))
            {
                alias Args = Parameters!Callback;
                static assert (is(Args == ResponseParams) || is(Args == AliasSeq!(void*, ResponseParams)), "Callback must be a function with arguments matching " ~ EZSP_Command.stringof ~ ".Response, and optionally a `void* user_data` argument in the first position.");
                enum HasUserData = Args.length > 0 && is(Args[0] == void*);

                version(DebugMessageFlow)
                {
                    import urt.string.format;
                    if ((EZSP_Command.Command in commandNames) is null)
                        commandNames.insert(EZSP_Command.Command, CommandData(EZSP_Command.stringof[5 .. $],
                                                                              (const(ubyte)[] data){ EZSP_Command.Request r; data.ezsp_deserialise(r); return tconcat(r); },
                                                                              (const(ubyte)[] data){ EZSP_Command.Response r; data.ezsp_deserialise(r); return tconcat(r); }));
                }

                auto handler = &_command_handlers.replace(EZSP_Command.Command, CommandHandler());

                handler.response_shim = &response_shim!(HasUserData, ResponseParams);
                handler.user_data = HasUserData ? user_data : null;
                static if (is_delegate!Callback)
                {
                    handler.cb_funcptr = response_handler.funcptr;
                    handler.cb_instance = response_handler.ptr;
                }
                else
                {
                    handler.cb_funcptr = response_handler;
                    handler.cb_instance = null;
                }
            }
        }
    }

    template send_command(EZSP_Command)
        if (IsEZSPRequest!EZSP_Command)
    {
        alias RequestParams = typeof(EZSP_Command.Request.tupleof);
        alias ResponseParams = typeof(EZSP_Command.Response.tupleof);

        final bool send_command(Callback)(Callback response_handler, auto ref RequestParams args,
                                          void* user_data = null, ubyte priority = 1, bool dei = false,
                                          FailShim fail_override = null)
        {
            if (!running)
                return false;

            static if (!is(Callback == typeof(null)))
            {
                alias Args = Parameters!Callback;
                static assert (is(Args == ResponseParams) || is(Args == AliasSeq!(void*, ResponseParams)), "Callback must be a function with arguments matching " ~ EZSP_Command.stringof ~ ".Response, and optionally a `void* user_data` argument in the first position.");
                enum HasUserData = Args.length > 0 && is(Args[0] == void*);
            }

            version(DebugMessageFlow)
            {
                import urt.string.format;
                if ((EZSP_Command.Command in commandNames) is null)
                    commandNames.insert(EZSP_Command.Command, CommandData(EZSP_Command.stringof[5 .. $],
                                                                          (const(ubyte)[] data){ EZSP_Command.Request r; data.ezsp_deserialise(r); return tconcat(r); },
                                                                          (const(ubyte)[] data){ EZSP_Command.Response r; data.ezsp_deserialise(r); return tconcat(r); }));
            }

            ubyte[max_payload] buffer = void;
            EZSP_Command.Request tr = void;
            tr.tupleof[] = args[];
            size_t offset = tr.ezsp_serialise(buffer[]);

            static if (is(Callback == typeof(null)))
                return send_command_impl(EZSP_Command.Command, buffer[0..offset], null, null, null, null, null, priority, dei);
            else
            {
                FailShim on_fail = fail_override ? fail_override : &fail_shim!(HasUserData, ResponseParams);
                static if (is_delegate!Callback)
                    return send_command_impl(EZSP_Command.Command, buffer[0..offset], &response_shim!(HasUserData, ResponseParams), on_fail, response_handler.funcptr, response_handler.ptr, HasUserData ? user_data : null, priority, dei);
                else
                    return send_command_impl(EZSP_Command.Command, buffer[0..offset], &response_shim!(HasUserData, ResponseParams), on_fail, response_handler, null, HasUserData ? user_data : null, priority, dei);
            }
        }
    }

protected:

    override bool validate() const pure
        => (_stream !is null) != (_ash_ext !is null);

    override CompletionStatus startup()
    {
        import manager : get_module;
        import manager.expression : NamedArgument;

        if (!_ash)
        {
            if (_ash_ext)
                _ash = _ash_ext;
            else
            {
                auto ash_coll = Collection!ASHInterface();
                // our previous instance may still be tearing down (destroy defers through the state
                // machine); wait for it to vanish rather than spawn a suffixed duplicate that fights
                // it for the stream's rx_handler
                if (ash_coll.get(name[]))
                    return CompletionStatus.continue_;
                _ash = ash_coll.create(name[], ObjectFlags.dynamic, NamedArgument("stream", _stream));
                if (!_ash)
                    return CompletionStatus.error;
            }
            PacketFilter filter;
            filter.type = PacketType.raw;
            filter.direction = PacketDirection.incoming;
            _ash.subscribe(&incoming_packet, filter);
            _ash.subscribe(&ash_state_change);
        }

        // Apply on every startup as an externally supplied ASH interface may have been tuned while
        // this client was stopped. This is a live limit change and does not restart or drop ASH.
        StringResult window_result = _ash.window(_concurrency);
        if (!window_result)
        {
            log.error("failed to configure ASH window: ", window_result.message);
            return CompletionStatus.error;
        }

        if (_known_version)
            return CompletionStatus.complete;

        if (_ash.running)
        {
            if (_requested_version == 0)
            {
                log.debug_("connecting...");

                _requested_version = PREFERRED_VERSION;
                send_version();

                _last_event = getTime();
            }
            else if (getTime() - _last_event > 10.seconds)
                return CompletionStatus.error;
        }
        return CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        _known_version = 0;
        _requested_version = 0;
        _sequence_number = 0;
        _stack_type = EZSPStackType.unknown;
        _stack_version = null;
        mark_set!(typeof(this), [ "stack-type", "stack-version", "protocol-version" ])();

        // complete every outstanding request as failed; nothing may be left waiting on a
        // response that can never arrive (send_command rejects new requests while not running)
        _in_flight = 0;
        while (_queued_requests.length)
        {
            QueuedRequest req = _queued_requests[0];
            _queued_requests.popFront();
            mark_set!(typeof(this), "queued")();
            packet_free(req.request);
            if (req.fail_shim)
                req.fail_shim(req.cb_funcptr, req.cb_instance, req.user_data);
        }

        if (_ash)
        {
            _ash.unsubscribe(&incoming_packet);
            _ash.unsubscribe(&ash_state_change);
            if (_stream)
                _ash.destroy();
            _ash = null;
        }

        return CompletionStatus.complete;
    }

    override void update()
    {
        // A healthy NCP responds in milliseconds. This timeout is deliberately longer than ASH's
        // complete retry cycle so the transport owns link-loss recovery rather than being torn down
        // while it still has retransmissions in progress.
        // fail the request and restart for a clean slate
        MonoTime now = getTime();
        if (_in_flight > 0 && now - _queued_requests[0].ts > request_timeout)
        {
            log.errorf("cmd x{0,04x} (seq {1}) timed out after {2}ms; restarting NCP link", _queued_requests[0].cmd, _queued_requests[0].sequence_number, (now - _queued_requests[0].ts).as!"msecs");
            auto fail = _queued_requests[0].fail_shim;
            void* cb = _queued_requests[0].cb_funcptr, inst = _queued_requests[0].cb_instance, ud = _queued_requests[0].user_data;
            _queued_requests.popFront();
            --_in_flight;
            mark_set!(typeof(this), "queued")();
            if (fail)
                fail(cb, inst, ud);
            restart();
        }
    }

private:

    static final class YieldEZSP : AwakenEvent
    {
    nothrow @nogc:
        bool finished;
        override bool ready() { return finished; }
    }

    struct QueuedRequest
    {
        MonoTime ts;
        ubyte sequence_number;
        ubyte priority;         // pcp rank; higher jumps ahead of pending lower-priority commands
        bool dei;
        ushort cmd;
        void function(const(ubyte)[], void*, void*, void*) nothrow @nogc response_shim;
        void function(void*, void*, void*) nothrow @nogc fail_shim;
        void* cb_funcptr;
        void* cb_instance;
        void* user_data;
        Packet* request;        // the serialised parameters until the request is sent
    }

    struct CommandHandler
    {
        void function(const(ubyte)[], void*, void*, void*) nothrow @nogc response_shim;
        void* cb_funcptr;
        void* cb_instance;
        void* user_data;
    }

    enum PREFERRED_VERSION = 13;

    enum max_queued_requests = 32;

    // sequence, frame control and command, either 2 bytes each of the latter (v8) or 1 each behind a legacy 0xFF 0x00
    enum ubyte max_header = 5;
    enum size_t max_payload = 256;

    enum request_timeout = 20.seconds;

    MonoTime _last_event;

    ubyte _in_flight;
    ubyte _concurrency = 1;
    bool _draining;

    ubyte _requested_version;
    ubyte _known_version;
    EZSPStackType _stack_type;
    String _stack_version;

    ubyte _sequence_number;

    ObjectRef!Stream _stream;
    ObjectRef!ASHInterface _ash_ext;
    ASHInterface _ash;

    void delegate(ubyte, ushort, const(ubyte)[]) nothrow @nogc _message_handler;
    Map!(ushort, CommandHandler) _command_handlers;
    Array!QueuedRequest _queued_requests;
    ushort _peak_queue;         // high-water mark of the command queue, for back-pressure visibility

    version(DebugMessageFlow)
    {
        struct CommandData
        {
            string name;
            const(char)[] function(const(ubyte)[]) nothrow @nogc reqFmt;
            const(char)[] function(const(ubyte)[]) nothrow @nogc resFmt;
        }
        Map!(ushort, CommandData) commandNames;
    }

    void send_version()
    {
        ubyte[4] version_msg = [ _sequence_number++, 0x00, 0x00, _requested_version ];
        StackPacket p;
        p.init!RawFrame(version_msg[]);
        _ash.forward(&p.packet);
    }

    void ash_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart_deferred();
        else if (signal == StateSignal.destroyed)
        {
            _ash.unsubscribe(&incoming_packet);
            _ash.unsubscribe(&ash_state_change);
            _ash = null;
            restart();
        }
    }

    void incoming_packet(const(Packet)* p, BaseInterface iface, PacketDirection dir, void* ud)
    {
        const(ubyte)[] msg = cast(const(ubyte)[])p.data();
//        writeWarningf("ASHv2: [!!!] empty frame received! [x{0,02x}]", control);

        ubyte seq;
        ushort control;
        ushort cmd;
        if (_known_version >= 8)
        {
            if (msg.length < 5)
            {
                log.warning("invalid frame; frame is too short!");
                return;
            }

            seq = msg[0];
            control = msg[1] | (msg[2] << 8);
            cmd = msg[3] | (msg[4] << 8);
            msg = msg[5 .. $];
        }
        else
        {
            if (msg.length < 3)
            {
                log.warning("invalid frame; frame is too short!");
                return;
            }

            seq = msg[0];
            control = msg[1];

            if (msg[2] == 0xff)
            {
                if (msg.length < 5)
                {
                    log.warning("invalid frame; frame is too short!");
                    return;
                }

                cmd = msg[4];
                msg = msg[5..$];
            }
            else
            {
                cmd = msg[2];
                msg = msg[3..$];
            }
        }

        if (!(control & 0x80))
        {
            log.warning("invalid EZSP frame; response bit is not set");
            return;
        }

        bool overflow = (control & 0x1) != 0;
        bool truncated = (control & 0x2) != 0;
        bool callback_pending = (control & 0x4) != 0;
        ubyte callback_type = (control >> 3) & 0x3;
        ubyte network_index = (control >> 5) & 0x3;
        ubyte frame_format_version = (control >> 8) & 0x3;
        bool padding_enabled = (control & 0x4000) != 0;
        bool security_enabled = (control & 0x8000) != 0;

        _last_event = getTime();

        dispatch_command(seq, callback_type, cmd, msg);
    }

    void dispatch_command(ubyte seq, ubyte cb_type, ushort command, const(ubyte)[] msg)
    {
        switch (command)
        {
            case 0x0000: // version
                EZSP_Version.Response r;
                msg.ezsp_deserialise(r);

                if (r.protocolVersion != _requested_version)
                {
                    // we'll negotiate down to the version it supports
                    _requested_version = r.protocolVersion;
                    send_version();
                    break;
                }

                import urt.string.format : tformat;
                import urt.mem;

                _stack_type = cast(EZSPStackType)r.stackType;
                _stack_version = tformat("{0}.{1}.{2}.{3}", r.stackVersion >> 12, (r.stackVersion >> 8) & 0xF, (r.stackVersion >> 4) & 0xF, r.stackVersion & 0xF).make_string();

                _known_version = _requested_version;
                _requested_version = 0;

                mark_set!(typeof(this), [ "stack-type", "stack-version", "protocol-version" ])();

                log.noticef("connected: {0} V{1} - protocol version {2}", r.stackType == 1 ? "ROUTER" : r.stackType == 2 ? "COORDINATOR" : "UNKNOWN", _stack_version, _known_version);
                break;

            case 0x0058: // invalid command
                EzspStatus reason = cast(EzspStatus)msg[0];
                log.warning("invalid command: ", reason);
                break;

            default:
                version(DebugMessageFlow)
                {
                    CommandData* cmdName = command in commandNames;
                    log.tracef("<-- [{0,!2}{1,?2}] - {3}(x{4,04x}) - {5,?7}{6,!7}", seq, "CB", cb_type != 0, cmdName ? cmdName.name : "UNKNOWN", command, cmdName ? cmdName.resFmt(msg) : null, cast(void[])msg, cmdName !is null);
                }

                if (cb_type == 1)
                    log.warningf("TODO: EZSP solicited callback received: seq={0}, command=x{1,04x}", seq, command);

                if (cb_type == 0)
                {
                    // responses arrive strictly in order on the reliable ASH link, so each one must
                    // match the oldest in-flight request exactly; equality is wraparound-immune,
                    // unlike ordered comparisons on the ubyte sequence
                    if (_in_flight == 0)
                    {
                        // response to a request we already failed (timeout/restart raced it)
                        log.debug_("stale response - seq: ", seq, " cmd: ", command);
                        return;
                    }
                    if (seq != _queued_requests[0].sequence_number || command != _queued_requests[0].cmd)
                    {
                        log.errorf("response stream corrupt: got seq {0}/cmd x{1,04x}, expected seq {2}/cmd x{3,04x}; restarting", seq, command, _queued_requests[0].sequence_number, _queued_requests[0].cmd);
                        restart();
                        return;
                    }

                    // copy out and pop before invoking; the callback may enqueue new requests,
                    // which can grow (reallocate) the array under us
                    auto shim = _queued_requests[0].response_shim;
                    void* cb = _queued_requests[0].cb_funcptr, inst = _queued_requests[0].cb_instance, ud = _queued_requests[0].user_data;
                    version (DebugZigbeeLatency)
                        Duration rtt = getTime() - _queued_requests[0].ts;
                    _queued_requests.popFront();
                    --_in_flight;
                    mark_set!(typeof(this), "queued")();

                    version (DebugZigbeeLatency)
                    {
                        if (rtt > 100.msecs)
                            log.debugf("slow response: cmd x{0,04x} took {1}ms", command, rtt.as!"msecs");
                    }

                    if (shim)
                        shim(msg, cb, inst, ud);

                    send_queued_message();
                }
                else
                {
                    // message is some callback...

                    if (auto cmdHandler = command in _command_handlers)
                        cmdHandler.response_shim(msg, cmdHandler.cb_funcptr, cmdHandler.cb_instance, cmdHandler.user_data);
                    else if (_message_handler)
                        _message_handler(seq, command, msg);
                    else
                    {
                        // TODO: unhandled message?
                    }
                }
                break;
        }
    }

    // a full queue takes a request only in place of a queued DEI request of no higher priority
    bool send_command_impl(ushort cmd, const(ubyte)[] data,
                           void function(const(ubyte)[], void*, void*, void*) nothrow @nogc response_handler,
                           void function(void*, void*, void*) nothrow @nogc failure_handler,
                           void* cb, void* inst, void* user_data, ubyte priority = 1, bool dei = false)
    {
        size_t evict = size_t.max;
        if (_queued_requests.length >= max_queued_requests)
        {
            if (!dei)
            {
                foreach (i; _in_flight .. _queued_requests.length)
                {
                    if (_queued_requests[i].dei && _queued_requests[i].priority <= priority &&
                        (evict == size_t.max || _queued_requests[i].priority < _queued_requests[evict].priority))
                        evict = i;
                }
            }
            if (evict == size_t.max)
            {
                log.warningf("command queue full ({0}); rejecting cmd x{1,04x} pri {2}", max_queued_requests, cmd, priority);
                return false;
            }
        }
        // the evicted request's page is freed before its replacement allocates, so eviction needs no spare page
        void function(void*, void*, void*) nothrow @nogc dropped_fail;
        void* dropped_cb;
        void* dropped_inst;
        void* dropped_ud;
        if (evict != size_t.max)
        {
            dropped_fail = _queued_requests[evict].fail_shim;
            dropped_cb = _queued_requests[evict].cb_funcptr;
            dropped_inst = _queued_requests[evict].cb_instance;
            dropped_ud = _queued_requests[evict].user_data;
            packet_free(_queued_requests[evict].request);
            _queued_requests.remove(evict);
        }

        Packet* request = alloc_packet!RawFrame(data, max_header);
        if (request)
        {
            ref QueuedRequest req = _queued_requests.pushBack();
            req.cmd = cmd;
            req.priority = priority;
            req.dei = dei;
            req.response_shim = response_handler;
            req.fail_shim = failure_handler;
            req.cb_funcptr = cb;
            req.cb_instance = inst;
            req.user_data = user_data;
            req.request = request;
        }
        mark_set!(typeof(this), "queued")();

        if (_queued_requests.length > _peak_queue)
        {
            _peak_queue = cast(ushort)_queued_requests.length;
            mark_set!(typeof(this), "peak-queue")();
        }

        version (DebugZigbeeLatency)
        {
            if (_queued_requests.length >= 4)
                log.debugf("queue depth {0} peak {1} (submitting cmd x{2,04x} pri {3})", _queued_requests.length, _peak_queue, cmd, priority);
        }

        if (dropped_fail)
            dropped_fail(dropped_cb, dropped_inst, dropped_ud);
        if (!request)
            return false;

        send_queued_message();
        return true;
    }

    // Requests [0 .. _in_flight) have been transmitted and await ordered responses. The ASH window
    // is kept equal to this limit, so changing concurrency live changes admission without dropping
    // frames already on the wire.
    // takes the queue's own packets, which are unique and reserve max_header
    bool send_message(ubyte seq, ushort cmd, Packet* packet)
    {
        bool v8 = _known_version >= 8;
        bool extended = cmd != 0 && !v8;
        size_t length = (v8 ? 5 : 3) + (extended ? 2 : 0);
        ubyte[] buffer = cast(ubyte[])packet.alloc_prefix(length);
        debug assert(buffer, "a queued request reserves the EZSP header");
        size_t i = 0;

        buffer[i++] = seq;

        // the EZSP frame control byte (0x00)
        buffer[i++] = 0x00;
        if (v8)
            buffer[i++] = 0x01;

        // For all EZSPv6 or EZSPv7 frames except 'version' frame, force an extended header 0xff 0x00
        if (extended)
        {
            buffer[i++] = 0xFF;
            buffer[i++] = 0x00;
        }

        buffer[i++] = cast(ubyte)cmd;
        if (v8)
            buffer[i++] = cmd >> 8;

        version(DebugMessageFlow)
        {
            CommandData* cmdName = cmd in commandNames;
            log.tracef("--> [{0}] - {1}(x{2, 04x}) - {3,?5}{4,!5}", seq, cmdName ? cmdName.name : "UNKNOWN", cmd, cmdName ? cmdName.reqFmt(cast(const(ubyte)[])packet.data[length .. $]) : null, packet.data, cmdName !is null);
        }

        if (_ash.forward(packet) < 0)
        {
            version(DebugMessageFlow)
                log.trace("send failed!");
            return false;
        }
        return true;
    }

    void forget_request(size_t i)
    {
        if (i < _in_flight)
        {
            // the NCP still owes a response for this slot; keep it so the reply stream stays aligned
            _queued_requests[i].response_shim = null;
            _queued_requests[i].fail_shim = null;
            _queued_requests[i].cb_funcptr = null;
            _queued_requests[i].cb_instance = null;
            _queued_requests[i].user_data = null;
        }
        else
        {
            packet_free(_queued_requests[i].request);
            _queued_requests.remove(i);
            mark_set!(typeof(this), "queued")();
        }
    }

    // a request submitted while a send is handing off waits for the outer pass, which keeps the wire in queue order
    void send_queued_message()
    {
        if (_draining)
            return;
        _draining = true;
        scope (exit) _draining = false;

        while (running && _in_flight < _concurrency && _in_flight < _queued_requests.length)
        {
            size_t best = _in_flight;
            foreach (i; _in_flight + 1 .. _queued_requests.length)
            {
                if (_queued_requests[i].priority > _queued_requests[best].priority)
                    best = i;
            }
            if (best != _in_flight)
            {
                QueuedRequest* a = &_queued_requests[_in_flight];
                QueuedRequest* b = &_queued_requests[best];
                QueuedRequest tmp = *a;
                *a = *b;
                *b = tmp;
            }

            // in flight before the send, whose observers may submit or cancel
            ref QueuedRequest req = _queued_requests[_in_flight++];
            Packet* request = req.request;
            req.request = null;
            ubyte seq = _sequence_number++;
            ushort cmd = req.cmd;
            req.sequence_number = seq;
            req.ts = getTime();
            log.tracef("--> cmd x{0,04x} seq {1} pri {2} (in-flight {3}, queued {4})", cmd, seq, req.priority, _in_flight, _queued_requests.length - _in_flight);
            if (!send_message(seq, cmd, request))
                fail_unsent(seq, cmd);
        }
    }

    void fail_unsent(ubyte seq, ushort cmd)
    {
        log.warningf("transport rejected cmd x{0,04x}; completing as failed", cmd);
        foreach (i; 0 .. _in_flight)
        {
            if (_queued_requests[i].sequence_number != seq)
                continue;
            auto fail = _queued_requests[i].fail_shim;
            void* cb = _queued_requests[i].cb_funcptr, inst = _queued_requests[i].cb_instance, ud = _queued_requests[i].user_data;
            _queued_requests.remove(i);
            --_in_flight;
            mark_set!(typeof(this), "queued")();
            if (fail)
                fail(cb, inst, ud);
            return;
        }
    }

    version (unittest)
    {
        // Accept requests but keep them in the queue instead of sending them over ASH.
        package(protocol) void hold_commands_for_test(bool hold)
        {
            _draining = hold;
            _known_version = hold ? PREFERRED_VERSION : 0;
            _stack_type = hold ? EZSPStackType.coordinator : EZSPStackType.unknown;
            _state = hold ? State.running : State.disabled;
        }

        package(protocol) ushort first_queued_command() const
            => _queued_requests[0].cmd;

        package(protocol) void inject_callback_for_test(ushort command, const(ubyte)[] data)
        {
            dispatch_command(0, 2, command, data);
        }

        package(protocol) const(ubyte)[] first_queued_data() const
            => cast(const(ubyte)[])_queued_requests[0].request.data;

        package(protocol) void answer_for_test(const(ubyte)[] response)
        {
            assert(!_in_flight && queued_count);
            ref req = _queued_requests[0];
            // Model ASH taking ownership. Dispatch the reply through the actual queue.
            packet_free(req.request);
            req.request = null;
            req.sequence_number = 1;
            _in_flight = 1;
            dispatch_command(1, 0, req.cmd, response);
        }

        package(protocol) void complete_lookup_for_test(ubyte[8] eui, EmberStatus status = EmberStatus.SUCCESS)
        {
            assert(queued_count == 1 && first_queued_command == EZSP_LookupEui64ByNodeId.Command);
            assert(_queued_requests[0].user_data);
            ubyte[9] response;
            response[0] = status;
            response[1..$] = eui[];
            answer_for_test(response[]);
            assert(!queued_count);
        }
    }
}

// Completion contract: every queued request completes exactly once. When no response will ever
// arrive (timeout, transport rejection, shutdown), this delivers the callback with default args,
// substituting a synthetic failure for a leading status field so callers observe !SUCCESS.
void fail_shim(bool withUserdata, Args...)(void* cb, void* inst, void* user_data)
{
    import urt.meta.tuple;

    Tuple!Args args;
    static if (Args.length > 0 && is(Args[0] == EmberStatus))
        args[0] = cast(EmberStatus)0xFF; // synthetic host-side failure; reads as !SUCCESS
    else static if (Args.length > 0 && is(Args[0] == EzspStatus))
        args[0] = cast(EzspStatus)0xFF;
    else static if (Args.length > 0 && is(Args[0] == sl_status))
        args[0] = sl_status.FAIL;

    invoke_callback!withUserdata(cb, inst, user_data, args.expand);
}

void response_shim(bool withUserdata, Args...)(const(ubyte)[] response, void* cb, void* inst, void* user_data)
{
    import urt.meta.tuple;

    Tuple!Args args;
    static if (Args.length > 0)
    {
        if (!valid_response_size(response, response.ezsp_deserialise(args)))
            return;
    }

    invoke_callback!withUserdata(cb, inst, user_data, args.expand);
}

private:

bool valid_response_size(const(ubyte)[] response, size_t taken)
{
    if (taken == 0 || taken > response.length)
    {
        log_warning("ezsp", "error deserialising response");
        return false;
    }
    if (taken < response.length)
    {
        // TODO: WE SEE THIS WEIRD 02 TAIL BYTE ALL THE TIME IN NORMAL COMMUNICATION!
        //       WTF IS IT? WHY DO WE SEE IT?
        if (taken != response.length - 1 || response[$ - 1] != 0x02)
            log_warning("ezsp", "response buffer contains more bytes than expected! tail bytes: ", cast(void[])response[taken .. $]);
    }
    return true;
}

void invoke_callback(bool withUserdata, Args...)(void* cb, void* inst, void* user_data, Args args)
{
    if (inst)
    {
        void delegate() callback;
        callback.ptr = inst;
        callback.funcptr = cast(void function())cb;
        static if (withUserdata)
            (cast(void delegate(void*, Args) nothrow @nogc)callback)(user_data, args);
        else
            (cast(void delegate(Args) nothrow @nogc)callback)(args);
    }
    else
    {
        static if (withUserdata)
            (cast(void function(void*, Args) nothrow @nogc)cb)(user_data, args);
        else
            (cast(void function(Args) nothrow @nogc)cb)(args);
    }
}
