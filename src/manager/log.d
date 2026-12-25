module manager.log;

import urt.array;
import urt.log;
import urt.mem;
import urt.mem.reclaim;
import urt.mem.temp : tconcat;
import urt.meta.nullable;
import urt.string;
import urt.string.ansi : visible_width;
import urt.time;
import urt.variant;

import manager;
import manager.base;
import manager.collection;
import manager.console;
import manager.console.command;
import manager.console.function_command;
import manager.console.live_view;
import manager.console.session;
import manager.plugin;
import manager.syslog;
import manager.system : hostname;

import router.stream;


// The text follows the lengths, so this is only ever allocated by create().
private struct RetainedLogMessage
{
    SysTime timestamp;
    uint message_length;
    ushort tag_length;
    ushort object_name_length;
    ushort hostname_length;
    Severity severity;
    bool own_hostname;
    char[0] text;
nothrow @nogc:

    static void[] create(scope ref const LogMessage msg, size_t prefix = 0)
    {
        static const(char)[] clip(const(char)[] s)
            => s.length > ushort.max ? s[0 .. ushort.max] : s;

        const(char)[] tag = clip(msg.tag);
        const(char)[] object_name = clip(msg.object_name);
        bool own_hostname = msg.hostname is hostname[];
        const(char)[] host = own_hostname ? null : clip(msg.hostname);

        void[] mem = alloc(prefix + text.offsetof + tag.length + object_name.length + msg.message.length + host.length, MemFlags.slow);
        if (!mem.ptr)
            return null;

        auto r = cast(RetainedLogMessage*)(mem.ptr + prefix);
        r.timestamp = msg.timestamp;
        r.message_length = cast(uint)msg.message.length;
        r.tag_length = cast(ushort)tag.length;
        r.object_name_length = cast(ushort)object_name.length;
        r.hostname_length = cast(ushort)host.length;
        r.severity = msg.severity;
        r.own_hostname = own_hostname;

        char* t = r.text.ptr;
        const(char)[][4] parts = [tag, object_name, msg.message, host];
        foreach (part; parts)
        {
            t[0 .. part.length] = part[];
            t += part.length;
        }
        return mem;
    }

    void[] allocation(size_t prefix = 0)
        => (cast(void*)&this - prefix)[0 .. prefix + text.offsetof + tag_length + object_name_length + message_length + hostname_length];

    pragma(inline, false)
    LogMessage message()
    {
        const(char)* object_name = text.ptr + tag_length;
        const(char)* message = object_name + object_name_length;
        const(char)* host = message + message_length;
        return LogMessage(severity, text.ptr[0 .. tag_length], object_name[0 .. object_name_length], message[0 .. message_length],
                          own_hostname ? hostname[] : host[0 .. hostname_length], timestamp);
    }
}

struct LogConsumerHandle
{
    int index = -1;
nothrow @nogc:

    bool valid() const pure
        => index >= 0 && index < LogModule.max_consumers;
}

private struct StoredLogMessage
{
    StoredLogMessage* previous;
    StoredLogMessage* next;
    void* source;
    ushort pending;
    bool historical;
    RetainedLogMessage message;     // must be last: its text runs on past the struct
nothrow @nogc:

    static assert(LogModule.max_consumers <= pending.sizeof * 8);
    static assert(LogModule.max_consumers < LogModule.delivery_queue_size, "a full queue must hold a line no consumer has in hand");

    static StoredLogMessage* create(scope ref const LogMessage msg)
        => cast(StoredLogMessage*)RetainedLogMessage.create(msg, message.offsetof).ptr;

    void[] allocation()
        => message.allocation(message.offsetof);
}

private struct LogConsumerSlot
{
    LogFilter filter = LogFilter(Severity.emergency);
    StoredLogMessage* cursor;
    StoredLogMessage* current;
    uint lost;          // messages evicted before this consumer read them, until it reports them
    bool active;
}


struct LogModule
{
    mixin DeclareStaticModule!"log";
    static __gshared LogModule module_state;
nothrow @nogc:

    enum max_consumers = 16;
    enum history_reclaim_willingness = 128;
    version (Tiny)
    {
        enum delivery_queue_size = 32;
        enum max_history_messages = 32;
        enum default_history_messages = 0;
    }
    else
    {
        enum delivery_queue_size = 128;
        enum max_history_messages = 1024;
        enum default_history_messages = max_history_messages;
    }

    void pre_init()
    {
        _ingress_sink = LogSinkHandle.init;
        _history_limit = default_history_messages;
        _history_max_severity = Severity.info;
        _global_max_severity = Severity.trace;
    }

    void init()
    {
        foreach (ref command; log_commands)
            g_app.console.register_command("/log", Command(&command.command));
        g_app.console.register_command!(log_print, "print")("/log", &this);
        g_app.console.register_command!(history_get, "get")("/log/history", &this);
        g_app.console.register_command!(history_set, "set")("/log/history", &this);
        g_app.console.register_command!(history_clear, "clear")("/log/history", &this);
        g_app.register_enum!LogFormat();
        g_app.register_enum!LogLineEnding();
        g_app.console.register_collection!LogSink();

        _ingress_sink = register_log_sink(&ingress, cast(void*)&this, LogFilter(Severity.trace));
        recalc_ingress_filter();

        bool registered = register_reclaimer(&reclaim_history, history_reclaim_willingness, false);
        debug assert(registered, "log history reclaimer registration failed");
    }

    void update()
    {
        Collection!LogSink().update_all();
    }

    void deinit()
    {
        unregister_reclaimer(&reclaim_history);
        if (_ingress_sink.valid)
        {
            unregister_log_sink(_ingress_sink);
            _ingress_sink = LogSinkHandle.init;
        }
        while (_records_head)
        {
            StoredLogMessage* next = _records_head.next;
            free(_records_head.allocation);
            _records_head = next;
        }
        _records_tail = null;
        _history_head = null;
        _history_count = 0;
        _delivery_count = 0;
        foreach (ref consumer; _consumers)
            consumer = LogConsumerSlot.init;
    }

    LogConsumerHandle register_consumer(LogFilter filter)
    {
        foreach (i, ref consumer; _consumers)
        {
            if (consumer.active)
                continue;

            consumer.filter = filter;
            consumer.active = true;
            recalc_ingress_filter();

            retire_bootstrap_log_sink();

            return LogConsumerHandle(cast(int)i);
        }
        return LogConsumerHandle.init;
    }

    void unregister_consumer(LogConsumerHandle handle)
    {
        if (!handle.valid || !_consumers[handle.index].active)
            return;

        uint bit = uint(1) << handle.index;
        StoredLogMessage* record = _records_head;
        while (record)
        {
            StoredLogMessage* next = record.next;
            if (record.pending & bit)
            {
                record.pending &= ~bit;
                if (!record.pending)
                {
                    record.source = null;
                    --_delivery_count;
                    release(record);
                }
            }
            record = next;
        }
        _consumers[handle.index] = LogConsumerSlot.init;
        recalc_ingress_filter();
    }

    void set_consumer_filter(LogConsumerHandle handle, LogFilter filter)
    {
        if (!handle.valid || !_consumers[handle.index].active)
            return;
        _consumers[handle.index].filter = filter;
        recalc_ingress_filter();
    }

    bool next_message(LogConsumerHandle handle, out LogMessage msg, out void* source)
    {
        if (!handle.valid || !_consumers[handle.index].active)
            return false;

        ref consumer = _consumers[handle.index];
        StoredLogMessage* record = consumer.current;
        uint bit = uint(1) << handle.index;
        if (!record)
        {
            record = consumer.cursor;
            while (record && !(record.pending & bit))
                record = record.next;
            consumer.cursor = record;
        }
        if (!record)
            return false;

        consumer.current = record;
        msg = record.message.message();
        source = record.source;
        return true;
    }

    bool next_message(LogConsumerHandle handle, out LogMessage msg)
    {
        void* source;
        return next_message(handle, msg, source);
    }

    void source(void* value)
    {
        _source = value;
    }

    void set_max_severity(Severity severity)
    {
        _global_max_severity = severity;
        recalc_ingress_filter();
    }

    uint lost(LogConsumerHandle handle) const
        => handle.valid && _consumers[handle.index].active ? _consumers[handle.index].lost : 0;

    void record_lost(LogConsumerHandle handle)
    {
        if (handle.valid && _consumers[handle.index].active)
            ++_consumers[handle.index].lost;
    }

    void clear_lost(LogConsumerHandle handle, uint count = uint.max)
    {
        if (handle.valid)
        {
            ref lost = _consumers[handle.index].lost;
            lost = lost > count ? lost - count : 0;
        }
    }

    void acknowledge(LogConsumerHandle handle)
    {
        if (!handle.valid || !_consumers[handle.index].active)
            return;

        ref consumer = _consumers[handle.index];
        StoredLogMessage* record = consumer.current;
        if (!record)
            return;

        uint bit = uint(1) << handle.index;
        assert(record.pending & bit);
        StoredLogMessage* next = record.next;
        record.pending &= ~bit;
        consumer.current = null;
        consumer.cursor = next;
        if (!record.pending)
        {
            record.source = null;
            --_delivery_count;
            release(record);
        }
    }

    bool history_enabled() const pure
        => _history_limit > 0;

    uint history_count() const pure
        => _history_count;

    private bool next_history(ref StoredLogMessage* cursor, out LogMessage msg)
    {
        StoredLogMessage* record = cursor ? next_historical(cursor.next) : _history_head;
        if (!record)
            return false;
        cursor = record;
        msg = record.message.message();
        return true;
    }

    void history_get(Session session)
    {
        trim_history();
        session.write_line("max-messages=", _history_limit,
                           " max-age=", _history_max_age,
                           " max-severity=", severity_names[_history_max_severity],
                           " tag=", _history_tag,
                           " retained=", _history_count,
                           " delivery-queued=", _delivery_count,
                           " delivery-dropped=", _delivery_dropped);
    }

    void history_set(Session, Nullable!uint max_messages, Nullable!Duration max_age, Nullable!Severity max_severity, Nullable!(const(char)[]) tag)
    {
        if (max_messages)
            resize_history(max_messages.value < max_history_messages ? max_messages.value : max_history_messages);
        if (max_age)
            _history_max_age = max_age.value;
        if (max_severity)
            _history_max_severity = max_severity.value;
        if (tag)
            _history_tag = tag.value.make_string();

        if (max_severity || tag)
            filter_history();
        trim_history();
        recalc_ingress_filter();
    }

    void history_clear(Session)
    {
        clear_history();
    }

private:
    LogConsumerSlot[max_consumers] _consumers;
    StoredLogMessage* _records_head;
    StoredLogMessage* _records_tail;
    StoredLogMessage* _history_head;
    LogSinkHandle _ingress_sink = LogSinkHandle(0);
    String _history_tag;
    Duration _history_max_age;
    void* _source;
    uint _delivery_count;
    uint _delivery_dropped;
    uint _history_count;
    uint _history_limit;
    Severity _history_max_severity;
    Severity _global_max_severity;
    bool _history_reading;

    static void ingress(void* context, scope ref const LogMessage msg)
    {
        (cast(LogModule*)context).enqueue(msg);
    }

    void enqueue(scope ref const LogMessage msg)
    {
        uint pending;
        foreach (i, ref consumer; _consumers)
        {
            if (!consumer.active)
                continue;
            if (!matches_filter(msg, consumer.filter))
                continue;
            pending |= uint(1) << i;
        }
        bool historical = _history_limit && matches_history(msg);
        if (!pending && !historical)
            return;

        StoredLogMessage* record = StoredLogMessage.create(msg);
        if (!record)
        {
            // Can't report the failure: reporting logs, and logging allocates down this path.
            ++_delivery_dropped;
            return;
        }
        // only now, as storing it can log and fill the queue
        while (pending && _delivery_count >= delivery_queue_size)
            evict_oldest_delivery();
        record.source = pending ? _source : null;
        record.pending = cast(ushort)pending;
        record.historical = historical;
        record.previous = _records_tail;
        record.next = null;
        if (_records_tail)
            _records_tail.next = record;
        else
            _records_head = record;
        _records_tail = record;

        if (pending)
        {
            ++_delivery_count;
            foreach (i, ref consumer; _consumers)
            {
                uint bit = uint(1) << i;
                if ((pending & bit) && !consumer.current && !consumer.cursor)
                    consumer.cursor = record;
            }
        }
        if (historical)
        {
            if (!_history_head)
                _history_head = record;
            ++_history_count;
            trim_history();
        }
    }

    // A full queue drops the oldest delivery, which only consumers behind it still hold, so a consumer
    // that stops reading loses its own backlog rather than stopping delivery to the rest. A line some
    // consumer has in hand stays: copying it can log and land here.
    void evict_oldest_delivery()
    {
        StoredLogMessage* record = _records_head;
        while (record && (!record.pending || in_hand(record)))
            record = record.next;
        if (!record)
            return;
        foreach (i, ref consumer; _consumers)
        {
            if (!(record.pending & (uint(1) << i)))
                continue;
            ++consumer.lost;
            if (consumer.cursor is record)
                consumer.cursor = record.next;
        }
        record.pending = 0;
        record.source = null;
        --_delivery_count;
        ++_delivery_dropped;
        release(record);
    }

    bool in_hand(StoredLogMessage* record) const
    {
        foreach (ref consumer; _consumers)
            if (consumer.current is record)
                return true;
        return false;
    }

    void release(StoredLogMessage* record)
    {
        if (record.pending || record.historical)
            return;

        foreach (ref consumer; _consumers)
        {
            if (consumer.cursor is record)
                consumer.cursor = record.next;
        }
        if (record.previous)
            record.previous.next = record.next;
        else
            _records_head = record.next;
        if (record.next)
            record.next.previous = record.previous;
        else
            _records_tail = record.previous;
        free(record.allocation);
    }

    void recalc_ingress_filter()
    {
        Severity max_severity = Severity.emergency;
        bool enabled;
        if (_history_limit)
        {
            enabled = true;
            max_severity = _history_max_severity;
        }
        foreach (ref consumer; _consumers)
        {
            if (!consumer.active)
                continue;
            enabled = true;
            if (consumer.filter.max_severity > max_severity)
                max_severity = consumer.filter.max_severity;
        }
        if (_ingress_sink.valid)
        {
            if (max_severity > _global_max_severity)
                max_severity = _global_max_severity;
            set_sink_filter(_ingress_sink, LogFilter(max_severity));
            set_sink_enabled(_ingress_sink, enabled);
        }
    }

    bool matches_history(scope ref const LogMessage msg)
    {
        if (msg.severity > _history_max_severity)
            return false;
        return _history_tag.length == 0 || msg.tag.startsWith(_history_tag[]);
    }

    void trim_history()
    {
        // copying a line out allocates, which can log and land here under the reader's cursor
        if (_history_reading)
            return;

        while (_history_count > _history_limit)
            drop_oldest_history();

        if (_history_max_age <= Duration.zero)
            return;
        SysTime now = getSysTime();
        while (_history_head && _history_head.message.timestamp < now && now - _history_head.message.timestamp > _history_max_age)
            drop_oldest_history();
    }

    void filter_history()
    {
        StoredLogMessage* record = _history_head;
        while (record)
        {
            StoredLogMessage* next = next_historical(record.next);
            LogMessage msg = record.message.message();
            if (!matches_history(msg))
                drop_history(record);
            record = next;
        }
    }

    void drop_oldest_history()
    {
        assert(_history_head && _history_head.historical);
        drop_history(_history_head);
    }

    pragma(inline, false)
    void drop_history(StoredLogMessage* record)
    {
        assert(record && record.historical);
        if (_history_head is record)
            _history_head = next_historical(record.next);
        record.historical = false;
        --_history_count;
        release(record);
    }

    StoredLogMessage* next_historical(StoredLogMessage* record)
    {
        while (record && !record.historical)
            record = record.next;
        return record;
    }

    void resize_history(uint limit)
    {
        _history_limit = limit;
        trim_history();
    }

    void clear_history()
    {
        while (_history_count)
            drop_oldest_history();
        _history_head = null;
    }

    ReclaimResult reclaim_history(size_t)
    {
        if (_history_reading)
            return ReclaimResult.exhausted;
        StoredLogMessage* record = _history_head;
        while (record)
        {
            StoredLogMessage* next = next_historical(record.next);
            if (!record.pending)
            {
                drop_history(record);
                while (next && next.pending)
                    next = next_historical(next.next);
                return next ? ReclaimResult.more : ReclaimResult.exhausted;
            }
            record = next;
        }
        return ReclaimResult.exhausted;
    }
}

private bool matches_filter(scope ref const LogMessage msg, scope ref const LogFilter filter) nothrow @nogc
{
    if (msg.severity > filter.max_severity)
        return false;
    return filter.tag_prefix.length == 0 || msg.tag.startsWith(filter.tag_prefix);
}


nothrow @nogc:


enum default_log_sink_name = "default";


enum LogFormat : ubyte
{
    text,
    syslog,
}

enum LogLineEnding : ubyte
{
    lf,
    crlf,
}


final class LogSink : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("stream", stream),
                                 Prop!("format", format),
                                 Prop!("line-ending", line_ending),
                                 Prop!("max-severity", max_severity),
                                 Prop!("tag", tag));
nothrow @nogc:

    ~this() {}

    enum type_name = "log-sink";
    enum path = "/log/sink";
    enum collection_id = CollectionType.log_sink;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!LogSink, id, flags);
    }

    final inout(Stream) stream() inout pure
        => _stream;
    final void stream(Stream value)
    {
        if (_stream is value)
            return;
        unsubscribe();
        _stream = value;
        mark_set!(typeof(this), "stream")();
        restart();
    }

    final LogFormat format() const pure
        => _format;
    final void format(LogFormat value)
    {
        if (_format == value)
            return;
        _format = value;
        mark_set!(typeof(this), "format")();
    }

    final LogLineEnding line_ending() const pure
        => _line_ending;
    final void line_ending(LogLineEnding value)
    {
        if (_line_ending == value)
            return;
        _line_ending = value;
        mark_set!(typeof(this), "line-ending")();
    }

    final Severity max_severity() const pure
        => _max_severity;
    final void max_severity(Severity value)
    {
        if (_max_severity == value)
            return;
        _max_severity = value;
        mark_set!(typeof(this), "max-severity")();
        update_filter();
    }

    final ref const(String) tag() const pure
        => _tag;
    final void tag(String value)
    {
        if (_tag == value)
            return;
        _tag = value.move;
        mark_set!(typeof(this), "tag")();
        update_filter();
    }

    override bool validate() const pure
        => _stream !is null;

    override CompletionStatus startup()
    {
        Stream s = _stream;
        if (!s || !s.running)
            return CompletionStatus.continue_;

        s.subscribe(&stream_state_change);
        _subscribed = true;
        _consumer = get_module!LogModule.register_consumer(filter());
        if (!_consumer.valid)
        {
            unsubscribe();
            return CompletionStatus.error;
        }
        retire_bootstrap_log_sink();
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_consumer.valid)
        {
            get_module!LogModule.unregister_consumer(_consumer);
            _consumer = LogConsumerHandle.init;
        }
        unsubscribe();
        _line.clear();
        return CompletionStatus.complete;
    }

    override void update()
    {
        Stream s = _stream;
        if (!s || !s.running)
            return;

        LogModule* log_module = get_module!LogModule;
        while (true)
        {
            if (_line.length == 0)
            {
                LogMessage msg;
                if (!log_module.next_message(_consumer, msg))
                    return;
                format_message(msg);
            }

            if (!s.send_bytes(_line[]))
                return;
            _line.clear();
            log_module.acknowledge(_consumer);
        }
    }

private:
    ObjectRef!Stream _stream;
    LogConsumerHandle _consumer;
    String _tag;
    Array!(char, 0) _line;
    LogFormat _format;
    LogLineEnding _line_ending;
    Severity _max_severity = Severity.info;
    bool _subscribed;

    LogFilter filter() const
    {
        LogFilter f;
        f.max_severity = _max_severity;
        f.tag_prefix = _tag[];
        return f;
    }

    void update_filter()
    {
        if (_consumer.valid)
            get_module!LogModule.set_consumer_filter(_consumer, filter());
    }

    void format_message(scope ref const LogMessage msg)
    {
        _line.clear();
        final switch (_format)
        {
            case LogFormat.text:
                _line ~= format_log_text(msg);
                break;
            case LogFormat.syslog:
                _line ~= format_syslog(msg);
                break;
        }
        if (_format != LogFormat.syslog)
            _line ~= _line_ending == LogLineEnding.crlf ? "\r\n" : "\n";
    }

    void stream_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    void unsubscribe()
    {
        if (_subscribed)
        {
            _stream.unsubscribe(&stream_state_change);
            _subscribed = false;
        }
    }
}


__gshared LogSinkHandle _bootstrap_log_sink;

void set_bootstrap_log_sink(LogSinkHandle handle)
{
    _bootstrap_log_sink = handle;
}

void retire_bootstrap_log_sink()
{
    if (_bootstrap_log_sink.valid)
    {
        unregister_log_sink(_bootstrap_log_sink);
        _bootstrap_log_sink = LogSinkHandle.init;
    }
}


// a record relayed from another node is stamped with its origin; local records are not
const(char)[] origin_of(scope ref const LogMessage msg)
{
    if (msg.hostname.length == 0 || msg.hostname[] == hostname[])
        return null;
    return msg.hostname;
}

const(char)[] format_log_line(scope ref const LogMessage msg)
{
    auto sev = severity_styles[msg.severity];
    const(char)[] origin = origin_of(msg);
    const(char)[] origin_pad = origin.length ? " " : "";
    enum reset = "\x1b[0m";

    if (msg.tag.length > 0)
    {
        size_t h = 5381;
        foreach (c; msg.tag)
            h = h * 33 + c;
        auto tag_fg = tag_colors[h % tag_colors.length];

        enum tag_width = 12;
        char[tag_width + 1] pad_buf = ' ';
        size_t pad = tag_width > msg.tag.length ? tag_width - msg.tag.length + 1 : 1;

        if (msg.object_name.length > 0)
            return tconcat(sev.badge, ' ', origin, origin_pad, tag_fg, msg.tag, pad_buf[0 .. pad], sev.color, '\'', msg.object_name, "': ", msg.message, reset);
        else
            return tconcat(sev.badge, ' ', origin, origin_pad, tag_fg, msg.tag, sev.color, pad_buf[0 .. pad], msg.message, reset);
    }
    else
        return tconcat(sev.badge, ' ', origin, origin_pad, sev.color, msg.message, reset);
}

const(char)[] format_log_text(scope ref const LogMessage msg)
{
    const(char)[] severity = severity_names[msg.severity];
    const(char)[] origin = origin_of(msg);
    const(char)[] origin_pad = origin.length ? " " : "";
    if (msg.tag.length > 0)
    {
        if (msg.object_name.length > 0)
            return tconcat('[', severity, "] ", origin, origin_pad, msg.tag, " '", msg.object_name, "': ", msg.message);
        return tconcat('[', severity, "] ", origin, origin_pad, msg.tag, ": ", msg.message);
    }
    return tconcat('[', severity, "] ", origin, origin_pad, msg.message);
}

const(char)[] format_log_for_session(scope ref const LogMessage msg, ClientFeatures features)
{
    if (features & ClientFeatures.fullcolour)
        return format_log_line(msg);
    return format_log_text(msg);
}


@TabComplete(&log_print_suggest)
CommandState log_print(Session session, Nullable!Severity level, Nullable!(const(char)[]) tag, Nullable!(const(char)[]) match, Nullable!uint max, const(Variant)[] args)
{
    LogFilter filter;
    filter.max_severity = level ? level.value : Severity.trace;
    if (tag)
        filter.tag_prefix = tag.value;

    bool stream;
    foreach (arg; args)
    {
        const(char)[] option = arg.asString();
        if (option == "--stream")
            stream = true;
        else
        {
            session.write_line("Unknown option '", option, "'");
            return null;
        }
    }

    uint limit = max ? max.value : LogFollowState.default_max_messages;
    if (limit == 0)
        limit = 1;
    if (limit > LogFollowState.max_messages)
        limit = LogFollowState.max_messages;
    return alloc!LogFollowState(session, filter, match ? match.value : null, limit, stream);
}

Array!String log_print_suggest(bool is_value, const(char)[] name, const(char)[])
{
    Array!String result;
    if (!is_value && "--stream".startsWith(name))
        result ~= StringLit!"--stream";
    return result;
}

version (unittest) void test_idle_history_expiry(Application app)
{
    auto session = app.console.createSession!StringSession();
    scope (exit) app.console.destroy_session(session);
    LogModule* logs = get_module!LogModule;
    LogFilter filter = LogFilter(Severity.trace, "expiry");

    static void age_one(LogModule* logs)
    {
        logs.clear_history();
        LogMessage msg = LogMessage(Severity.info, "expiry", null, "aged", null, getSysTime());
        logs.enqueue(msg);
        assert(logs.history_count == 1);
        logs._history_head.message.timestamp = SysTime(0);
    }

    logs._history_max_age = 3600.seconds;
    scope (exit) logs._history_max_age = Duration.zero;

    age_one(logs);
    logs.history_get(session);
    assert(session.getOutput().contains(" retained=0 "));

    age_one(logs);
    auto view = alloc!LogFollowState(session, filter, null, 8, false);
    assert(view._count == 0);
    free(view);

    logs._history_max_age = Duration.zero;
    age_one(logs);
    view = alloc!LogFollowState(session, filter, null, 8, false);
    assert(view._count == 1);
    free(view);

    // copying a line out logs more lines, which follow the snapshot whether or not history keeps them
    static void log_lines(size_t)
    {
        log_info("expiry", "nested 0");
        log_debug("expiry", "nested 1");
        log_info("other", "nested");
        log_info("expiry", "nested 2");
    }

    uint limit = logs._history_limit;
    logs.resize_history(3);
    scope (exit) logs.resize_history(limit);
    char[2000] text = 'x';
    const(char)[][6] lines = [text[], "second", "third", "nested 0", "nested 1", "nested 2"];

    LogFollowState open_view(Session session, bool stream)
    {
        logs.clear_history();
        foreach (line; lines[0 .. 3])
        {
            LogMessage msg = LogMessage(Severity.info, "expiry", null, line, null, getSysTime());
            logs.enqueue(msg);
        }
        // the view's own allocations stay under this, so it fires on the first line copied
        assert(register_memory_threat(&log_lines, memory_in_use() + text.length / 2, 0));
        auto r = alloc!LogFollowState(session, filter, null, 8, stream);
        unregister_memory_threat(&log_lines);
        assert(logs.history_count == 3 && logs._records_tail.message.message().message == "nested 2");
        return r;
    }

    view = open_view(session, false);
    assert(view._count == 3);
    foreach (_; 0 .. 2)
    {
        view.poll();
        assert(view._count == lines.length, "each line once");
        LogMessage msg;
        foreach (i, line; lines)
            assert(view.get_message(cast(uint)i, msg) && msg.message == line);
    }
    foreach (_; 0 .. LogModule.delivery_queue_size + 1)
        log_info("expiry", "burst");
    view.poll();
    assert(view._dropped == 1 + LogModule.delivery_queue_size - 2, "lines the queue dropped count with those the view did");
    free(view);

    // logging from under an allocation can fill the queue behind the line being copied or stored
    static void flood(size_t)
    {
        char[2000] text = 'y';
        foreach (_; 0 .. LogModule.delivery_queue_size + 1)
            log_info("expiry", text[]);
    }

    logs.resize_history(0);
    view = alloc!LogFollowState(session, filter, null, LogModule.delivery_queue_size, false);
    log_info("expiry", text[]);
    assert(register_memory_threat(&flood, memory_in_use() + text.length / 2, 0));
    view.poll();
    unregister_memory_threat(&flood);
    LogMessage first;
    assert(view.get_message(0, first) && first.message == text[], "the line being copied survives");
    assert(logs.lost(view._consumer) == 2 && view._count == LogModule.delivery_queue_size, "only the oldest lines behind it are lost");
    free(view);

    LogConsumerHandle stalled = logs.register_consumer(filter);
    foreach (_; 0 .. LogModule.delivery_queue_size)
        log_info("expiry", "fill");
    assert(register_memory_threat(&flood, memory_in_use() + text.length / 2, 0));
    log_info("expiry", text[]);
    unregister_memory_threat(&flood);
    assert(logs._delivery_count == LogModule.delivery_queue_size, "the queue stays within its limit");
    assert(logs.lost(stalled) == LogModule.delivery_queue_size + 2, "every line dropped is counted");
    logs.unregister_consumer(stalled);
    logs.resize_history(3);

    // a session that holds a page takes no more of the snapshot, and is told so before the lines that follow it
    static final class HeldSession : Session
    {
    nothrow @nogc:
        bool held = true;
        MutableString!0 output;

        ~this() {}

        this(CID id, ObjectFlags flags, ref Console console)
        {
            super(id, flags, console);
        }

        override bool write_output(const(char)[] text, bool)
        {
            output ~= text;
            return true;
        }

        override void pull_output()
        {
            if (!held)
                super.pull_output();
        }
    }

    auto slow = app.console.createSession!HeldSession();
    scope (exit) app.console.destroy_session(slow);
    view = open_view(slow, true);
    view.poll();
    slow.held = false;
    slow.pull_output();
    view.poll();
    view.poll();
    enum tail = "x\n[log: 2 lines lost]\n[Info] expiry: nested 0\n[Debug] expiry: nested 1\n[Info] expiry: nested 2\n";
    assert(slow.output.length == "[Info] expiry: ".length + text.length - 1 + tail.length && slow.output[$ - tail.length .. $] == tail);
    free(view);
}


private:


struct SeverityStyle { string badge, color; }

immutable SeverityStyle[9] severity_styles = [
    SeverityStyle("\x1b[5;1;97;101m ! \x1b[0m", "\x1b[1;91m"),  // emergency
    SeverityStyle("\x1b[1;97;101m A \x1b[0m",   "\x1b[91m"),    // alert
    SeverityStyle("\x1b[1;97;41m C \x1b[0m",    "\x1b[91m"),    // critical
    SeverityStyle("\x1b[97;41m E \x1b[0m",      "\x1b[31m"),    // error
    SeverityStyle("\x1b[30;43m W \x1b[0m",      "\x1b[33m"),    // warning
    SeverityStyle("\x1b[30;46m N \x1b[0m",      "\x1b[36m"),    // notice
    SeverityStyle("\x1b[7m I \x1b[0m",          "\x1b[0m"),     // info
    SeverityStyle("\x1b[97;100m D \x1b[0m",     "\x1b[90m"),    // debug
    SeverityStyle("\x1b[3;37;100m T \x1b[0m",   "\x1b[3;90m"),  // trace
];

immutable string[16] tag_colors = [
    "\x1b[38;2;220;100;100m",  "\x1b[38;2;220;160;100m",
    "\x1b[38;2;200;200;100m",  "\x1b[38;2;130;200;100m",
    "\x1b[38;2;100;200;100m",  "\x1b[38;2;100;200;150m",
    "\x1b[38;2;100;200;200m",  "\x1b[38;2;100;150;220m",
    "\x1b[38;2;100;100;220m",  "\x1b[38;2;150;100;220m",
    "\x1b[38;2;200;100;200m",  "\x1b[38;2;220;100;150m",
    "\x1b[38;2;190;130;80m",   "\x1b[38;2;100;190;190m",
    "\x1b[38;2;190;100;190m",  "\x1b[38;2;170;190;100m",
];

final class LogFollowState : LiveViewState
{
nothrow @nogc:

    version (Tiny)
    {
        enum default_max_messages = 64;
        enum max_messages = 256;
    }
    else
    {
        enum default_max_messages = 256;
        enum max_messages = 1024;
    }

    this(Session session, LogFilter filter, const(char)[] match, uint limit, bool stream)
    {
        super(session, null, LiveViewMode.auto_);
        assert(limit > 0 && limit <= max_messages);
        _log_module = get_module!LogModule;
        _tag = filter.tag_prefix.make_string();
        _match = match.make_string();
        _filter = LogFilter(filter.max_severity, _tag[]);
        _limit = limit;
        _stream = stream;
        _follow = true;

        // nothing logs between here and taking the count, so every later line is delivered live
        _consumer = _log_module.register_consumer(_filter);
        if (_log_module.history_enabled)
        {
            _log_module.trim_history();
            _log_module._history_reading = true;
            StoredLogMessage* cursor;
            LogMessage msg;
            foreach (_; 0 .. _log_module.history_count)
            {
                if (_log_module.next_history(cursor, msg) && matches(msg))
                    push(msg);
            }
            _log_module._history_reading = false;
            _log_module.trim_history();
        }
        if (_stream)
        {
            foreach (i; 0 .. _count)
            {
                LogMessage msg;
                if (get_message(i, msg) && !write_stream_message(msg))
                    _log_module.record_lost(_consumer);
            }
            release_messages();
            _stream_ready = true;
        }
    }

    ~this()
    {
        close_consumer();
        release_messages();
    }

    override CommandCompletionState update()
    {
        if (_stream)
        {
            if (_stream_cancelled)
            {
                close_consumer();
                return CommandCompletionState.cancelled;
            }

            char[64] input = void;
            ptrdiff_t count = session.read_input(input[]);
            if (count > 0)
            {
                foreach (c; input[0 .. count])
                {
                    if (c == 'q' || c == '\x03')
                    {
                        close_consumer();
                        return CommandCompletionState.finished;
                    }
                }
            }

            poll();
            return CommandCompletionState.in_progress;
        }

        CommandCompletionState state = super.update();
        if (state >= CommandCompletionState.finished)
            close_consumer();
        return state;
    }

    override void request_cancel()
    {
        if (_stream)
            _stream_cancelled = true;
        else
            super.request_cancel();
    }

    override uint content_height()
    {
        uint w = session.width();
        if (w == 0)
            w = 80;
        uint total = 0;
        foreach (i; 0 .. _count)
        {
            LogMessage msg;
            if (!get_message(i, msg))
                continue;
            const(char)[] line = format_log_for_session(msg, session.features);
            uint visible = cast(uint)visible_width(line);
            total += visible == 0 ? 1 : (visible + w - 1) / w;
        }
        return total;
    }

    override void render_content(uint offset, uint count, uint width)
    {
        if (width == 0) width = 80;

        // Find which logical entry corresponds to physical row 'offset'
        uint phys = 0;
        uint src = 0;
        uint sub_offset = 0;
        while (src < _count && phys < offset)
        {
            LogMessage msg;
            if (!get_message(src, msg))
            {
                ++src;
                continue;
            }
            const(char)[] line = format_log_for_session(msg, session.features);
            uint visible = cast(uint)visible_width(line);
            uint rows = visible == 0 ? 1 : (visible + width - 1) / width;
            if (phys + rows > offset)
            {
                sub_offset = offset - phys;
                phys = offset;
                break;
            }
            phys += rows;
            ++src;
        }

        uint drawn = 0;
        while (drawn < count && src < _count)
        {
            LogMessage msg;
            if (!get_message(src, msg))
            {
                ++src;
                continue;
            }
            const(char)[] line = format_log_for_session(msg, session.features);

            uint visible = cast(uint)visible_width(line);
            uint rows = visible == 0 ? 1 : (visible + width - 1) / width;

            // For wrapped lines, we need to emit full line and let terminal wrap,
            // but count physical rows used
            if (sub_offset == 0 && drawn + rows <= count)
            {
                session.write_output("\r", false);
                session.write_output(line, false);
                session.write_output("\x1b[K\r\n", false);
                drawn += rows;
            }
            else
            {
                // Partial line (scrolled into middle of a wrapped entry)
                // Emit the visible portion starting from sub_offset
                uint start_col = sub_offset * width;
                uint remaining_rows = rows - sub_offset;
                if (remaining_rows > count - drawn)
                    remaining_rows = count - drawn;

                session.write_output("\r", false);
                import urt.string.ansi : visible_slice;
                char[512] slice_buf = void;
                const(char)[] segment = line.visible_slice(slice_buf, start_col, start_col + width);
                session.write_output(segment, false);
                session.write_output("\x1b[K\r\n", false);
                drawn += remaining_rows;
                sub_offset = 0;
            }
            ++src;
        }

        while (drawn < count)
        {
            session.write_output("\x1b[K\r\n", false);
            ++drawn;
        }
    }

    override const(char)[] status_text()
    {
        if (_dropped)
            return tconcat(_count, " log entries, ", _dropped, " older entries dropped");
        return tconcat(_count, " log entries");
    }

protected:
    override void poll()
    {
        if (uint lost = _log_module.lost(_consumer))
        {
            if (!_stream)
                _dropped += lost;
            else if (!session.offer_output(tconcat("[log: ", lost, " lines lost]"), true))
                return;
            _log_module.clear_lost(_consumer, lost);
        }
        LogMessage msg;
        while (_log_module.next_message(_consumer, msg))
        {
            if (matches(msg) && !push(msg))
                break;
            _log_module.acknowledge(_consumer);
        }
    }

private:
    LogModule* _log_module;
    LogConsumerHandle _consumer;
    Array!(RetainedLogMessage*) _messages;
    String _tag;
    String _match;
    LogFilter _filter;
    uint _head;
    uint _count;
    uint _dropped;
    uint _limit;
    bool _stream;
    bool _stream_ready;
    bool _stream_cancelled;

    bool matches(scope ref const LogMessage msg)
    {
        if (!matches_filter(msg, _filter))
            return false;
        if (_match.length == 0)
            return true;

        import urt.string : contains_i;
        return msg.message.contains_i(_match[]) || msg.tag.contains_i(_match[]) || msg.object_name.contains_i(_match[]) || severity_names[msg.severity].contains_i(_match[]);
    }

    // false leaves the message for the next pass: the session has no room for it
    bool push(scope ref const LogMessage msg)
    {
        if (_stream_ready)
            return write_stream_message(msg);

        auto copy = cast(RetainedLogMessage*)RetainedLogMessage.create(msg).ptr;
        if (!copy)
        {
            ++_dropped;
            return true;
        }
        if (_count == _limit)
        {
            free(_messages[_head].allocation);
            _messages[][_head] = copy;
            _head = (_head + 1) % _limit;
            ++_dropped;
        }
        else
        {
            _messages ~= copy;
            ++_count;
        }
        if (!_stream)
            request_redraw();
        return true;
    }

    bool get_message(uint index, out LogMessage msg)
    {
        if (index >= _count)
            return false;
        msg = _messages[(_head + index) % _limit].message();
        return true;
    }

    bool write_stream_message(scope ref const LogMessage msg)
        => session.offer_output(format_log_for_session(msg, session.features), true);

    void release_messages()
    {
        foreach (m; _messages)
            free(m.allocation);
        _messages.clear();
        _count = 0;
    }

    void close_consumer()
    {
        if (!_consumer.valid)
            return;
        _log_module.unregister_consumer(_consumer);
        _consumer = LogConsumerHandle.init;
    }
}


private:

struct LogCommandDesc
{
    CommandDesc command;
    Severity severity;
}

static assert(LogCommandDesc.command.offsetof == 0);

immutable CommandClass log_command_class = {
    exec: &log_exec,
};

immutable LogCommandDesc[9] log_commands = [
    log_command!("emergency", Severity.emergency),
    log_command!("alert", Severity.alert),
    log_command!("critical", Severity.critical),
    log_command!("error", Severity.error),
    log_command!("warning", Severity.warning),
    log_command!("notice", Severity.notice),
    log_command!("info", Severity.info),
    log_command!("debug", Severity.debug_),
    log_command!("trace", Severity.trace),
];

LogCommandDesc log_command(string name, Severity severity)()
{
    LogCommandDesc desc;
    desc.command.cls = &log_command_class;
    desc.command.name = StringLit!name;
    version (ExcludeHelpText) {} else
        desc.command.help_text = StringLit!("Write a message to the log at this severity.\nUsage: " ~ name ~ " <message>");
    desc.severity = severity;
    return desc;
}

CommandState log_exec(ref Command cmd, Session session, Scope*, const Variant[] args, const NamedArgument[], out Variant)
{
    if (args.length != 1)
    {
        session.write_line("/log command expected string argument");
        return null;
    }

    const auto desc = cast(immutable(LogCommandDesc)*)cmd.desc;
    write_log(desc.severity, "console", null, args[0]);
    return null;
}


unittest
{
    char[5] source = "hello";
    LogMessage input = LogMessage(Severity.warning, "test", "object", source[], "host", SysTime(123));

    auto retained = cast(RetainedLogMessage*)RetainedLogMessage.create(input).ptr;
    scope (exit) free(retained.allocation);
    source[] = "xxxxx";

    LogMessage restored = retained.message();
    assert(restored.severity == Severity.warning);
    assert(restored.tag == "test");
    assert(restored.object_name == "object");
    assert(restored.message == "hello");
    assert(restored.hostname == "host");
    assert(restored.timestamp == SysTime(123));

    const(char)[] plain = format_log_for_session(restored, ClientFeatures.vt100);
    assert(plain == "[Warning] host test 'object': hello");

    // a record this node produced itself carries no origin
    String was = hostname;
    hostname = StringLit!"host";
    assert(format_log_for_session(restored, ClientFeatures.vt100) == "[Warning] test 'object': hello");

    input.hostname = hostname[];
    auto own = cast(RetainedLogMessage*)RetainedLogMessage.create(input).ptr;
    assert(own.allocation.length == retained.allocation.length - "host".length);
    hostname = StringLit!"renamed";
    assert(own.message().hostname == "renamed" && retained.message().hostname == "host");
    free(own.allocation);
    hostname = was;

    const(char)[] decorated = format_log_for_session(restored, ClientFeatures.xterm);
    assert(decorated.contains("\x1b["));

    auto module_ = alloc!LogModule();
    module_.pre_init();
    scope (exit)
    {
        module_.deinit();
        free(module_);
    }
    module_.resize_history(2);

    LogFilter all;
    all.max_severity = Severity.trace;
    LogConsumerHandle first = module_.register_consumer(all);
    LogConsumerHandle second = module_.register_consumer(all);
    assert(first.valid && second.valid);

    char[6] queued_text = "queued";
    LogMessage queued = LogMessage(Severity.info, "queue", null, queued_text[], "host", SysTime(456));
    module_.enqueue(queued);
    queued_text[] = "xxxxxx";
    assert(module_._delivery_count == 1);
    assert(module_.history_count == 1);

    LogMessage delivered;
    assert(module_.next_message(first, delivered));
    assert(delivered.message == "queued");
    module_.acknowledge(first);
    assert(module_._delivery_count == 1);

    assert(module_.next_message(second, delivered));
    assert(delivered.message == "queued");
    module_.acknowledge(second);
    assert(module_._delivery_count == 0);
    module_.record_lost(first);
    assert(module_.lost(first) == 1 && module_.lost(second) == 0);
    uint reported = module_.lost(first);
    module_.record_lost(first);
    module_.clear_lost(first, reported);
    assert(module_.lost(first) == 1, "losses added during reporting must remain pending");
    module_.clear_lost(first);
    assert(module_.lost(first) == 0);

    queued.message = "release";
    module_.enqueue(queued);
    assert(module_.next_message(first, delivered));
    module_.unregister_consumer(second);
    assert(module_._delivery_count == 1);
    module_.acknowledge(first);
    assert(module_._delivery_count == 0);

    module_.resize_history(1);
    assert(module_.history_count == 1);
    StoredLogMessage* cursor;
    assert(module_.next_history(cursor, delivered));
    assert(delivered.message == "release");

    module_.unregister_consumer(first);
    queued.message = "history-only";
    module_.enqueue(queued);
    assert(module_._delivery_count == 0);
    cursor = null;
    assert(module_.next_history(cursor, delivered));
    assert(delivered.message == "history-only");

    module_.resize_history(2);
    queued.severity = Severity.error;
    queued.message = "history-error";
    module_.enqueue(queued);
    assert(module_.history_count == 2);
    module_.history_set(null, Nullable!uint(), Nullable!Duration(), Nullable!Severity(Severity.warning), Nullable!(const(char)[])());
    assert(module_.history_count == 1);
    cursor = null;
    assert(module_.next_history(cursor, delivered));
    assert(delivered.message == "history-error");

    module_._history_reading = true;
    assert(module_.reclaim_history(1) == ReclaimResult.exhausted);
    module_._history_reading = false;
    assert(module_.reclaim_history(1) == ReclaimResult.exhausted);
    assert(module_.history_count == 0);
    assert(module_._records_head is null);

    module_.clear_history();
    assert(module_._records_head is null);

    // expiry works from the oldest end, and leaves a line its reader has yet to take
    module_.resize_history(8);
    module_._history_max_age = 3600.seconds;
    first = module_.register_consumer(all);
    queued.timestamp = getSysTime();
    queued.message = "current";
    module_.enqueue(queued);
    queued.timestamp = SysTime(0);
    queued.message = "slow-clock";
    module_.enqueue(queued);
    assert(module_.history_count == 2, "an older clock waits for the lines ahead of it");
    assert(module_.next_message(first, delivered) && delivered.message == "current");
    module_._history_head.message.timestamp = SysTime(0);
    module_.trim_history();
    assert(module_.history_count == 0 && module_._delivery_count == 2);
    assert(module_.next_message(first, delivered) && delivered.message == "current");
    module_.acknowledge(first);
    assert(module_.next_message(first, delivered) && delivered.message == "slow-clock");
    module_.acknowledge(first);
    assert(module_._records_head is null);
    module_.unregister_consumer(first);

    static bool kept(LogModule* m, SysTime stamp, Duration max_age)
    {
        LogMessage msg = LogMessage(Severity.warning, "age", null, "line", null, stamp);
        m._history_max_age = max_age;
        m.enqueue(msg);
        bool r = m.history_count == 1;
        m.clear_history();
        return r;
    }
    SysTime now = getSysTime();
    assert(kept(module_, now - 3540.seconds, 3600.seconds) && !kept(module_, now - 3601.seconds, 3600.seconds));
    assert(kept(module_, now, Duration.max) && kept(module_, SysTime(1), Duration.max));
    assert(kept(module_, now + 7200.seconds, 3600.seconds) && kept(module_, SysTime(ulong.max), 3600.seconds), "a line from the future waits");
    assert(kept(module_, SysTime(ulong.max), Duration.max));
    module_._history_max_age = Duration.zero;

    // a line logged while history is being read must not free the record under the cursor
    module_.resize_history(1);
    queued.message = "under-cursor";
    module_.enqueue(queued);
    cursor = null;
    module_._history_reading = true;
    assert(module_.next_history(cursor, delivered));
    queued.message = "nested";
    module_.enqueue(queued);
    assert(module_.history_count == 2 && delivered.message == "under-cursor");
    assert(module_.next_history(cursor, delivered) && delivered.message == "nested");
    module_._history_reading = false;
    module_.trim_history();
    assert(module_.history_count == 1 && module_._history_head is cursor);

    module_.resize_history(0);
    queued.severity = Severity.info;
    first = module_.register_consumer(all);
    LogConsumerHandle reader = module_.register_consumer(all);
    LogMessage m;
    uint read;
    foreach (i; 0 .. LogModule.delivery_queue_size + 1)
    {
        queued.timestamp = SysTime(i);
        module_.enqueue(queued);
        for (; module_.next_message(reader, m); ++read)
            module_.acknowledge(reader);
    }
    assert(module_._delivery_count == LogModule.delivery_queue_size);
    assert(module_._delivery_dropped == 1);
    assert(module_.lost(first) == 1 && module_.lost(reader) == 0 && read == LogModule.delivery_queue_size + 1, "the stalled consumer loses its oldest, counted; the reader loses nothing");
    module_.unregister_consumer(reader);
    module_.unregister_consumer(first);
    assert(module_._delivery_count == 0);
    assert(module_._records_head is null);
}
