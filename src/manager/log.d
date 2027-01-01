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

import router.stream;


struct RetainedLogMessage
{
    SysTime timestamp;
    uint tag_length;
    uint object_name_length;
    uint message_length;
    uint hostname_length;
    Severity severity;
nothrow @nogc:

    ~this()
    {
        if (_data)
            free(_data[0 .. _data_capacity]);
    }

    void assign(scope ref const LogMessage msg)
    {
        tag_length = cast(uint)msg.tag.length;
        object_name_length = cast(uint)msg.object_name.length;
        message_length = cast(uint)msg.message.length;
        hostname_length = cast(uint)msg.hostname.length;
        severity = msg.severity;
        timestamp = msg.timestamp;

        uint total = tag_length + object_name_length + message_length + hostname_length;
        if (total > _data_capacity)
        {
            if (_data)
                free(_data[0 .. _data_capacity]);
            _data = cast(char*)alloc(total, MemFlags.slow).ptr;
            _data_capacity = total;
        }
        size_t o = 0;
        _data[o .. o + tag_length] = msg.tag[];            o += tag_length;
        _data[o .. o + object_name_length] = msg.object_name[]; o += object_name_length;
        _data[o .. o + message_length] = msg.message[];    o += message_length;
        _data[o .. o + hostname_length] = msg.hostname[];
    }

    void clear()
    {
        if (_data)
            free(_data[0 .. _data_capacity]);
        _data = null;
        _data_capacity = 0;
        tag_length = object_name_length = message_length = hostname_length = 0;
    }

    LogMessage message()
    {
        size_t tag_end = tag_length;
        size_t object_end = tag_end + object_name_length;
        size_t message_end = object_end + message_length;
        size_t hostname_end = message_end + hostname_length;
        assert(hostname_end <= _data_capacity);

        return LogMessage(severity, _data[0 .. tag_end], _data[tag_end .. object_end], _data[object_end .. message_end], _data[message_end .. hostname_end], timestamp);
    }

private:
    uint _data_capacity;
    char* _data;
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
    RetainedLogMessage message;
    StoredLogMessage* previous;
    StoredLogMessage* next;
    void* source;
    uint pending;
    bool historical;
}

private struct LogHistoryCursor
{
private:
    void* record;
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

        resize_history(_history_limit);
        _ingress_sink = register_log_sink(&ingress, cast(void*)&this, LogFilter(Severity.trace));
        recalc_ingress_filter();

        bool registered = register_reclaimer(&reclaim_history, history_reclaim_willingness, false);
        debug assert(registered, "log history reclaimer registration failed");
    }

    void update()
    {
        Collection!LogSink().update_all();
        trim_history();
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
            free(_records_head);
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

    private bool next_history(ref LogHistoryCursor cursor, out LogMessage msg)
    {
        StoredLogMessage* record = cursor.record ? (cast(StoredLogMessage*)cursor.record).next : _history_head;
        while (record && !record.historical)
            record = record.next;
        if (!record)
            return false;
        cursor.record = record;
        msg = record.message.message();
        return true;
    }

    void history_get(Session session)
    {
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
        if (pending && _delivery_count == delivery_queue_size)
            evict_oldest_delivery();

        bool historical = _history_limit && matches_history(msg);
        if (!pending && !historical)
            return;

        StoredLogMessage* record = alloc!StoredLogMessage(MemFlags.slow);
        if (!record)
        {
            // Can't report the failure: reporting logs, and logging allocates down this path.
            ++_delivery_dropped;
            return;
        }
        record.message.assign(msg);
        record.source = pending ? _source : null;
        record.pending = pending;
        record.historical = historical;
        record.previous = _records_tail;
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
    // that stops reading loses its own backlog rather than stopping delivery to the rest.
    void evict_oldest_delivery()
    {
        StoredLogMessage* record = _records_head;
        while (record && !record.pending)
            record = record.next;
        if (!record)
            return;
        foreach (i, ref consumer; _consumers)
        {
            if (!(record.pending & (uint(1) << i)))
                continue;
            ++consumer.lost;
            if (consumer.current is record)
                consumer.current = null;
            if (consumer.cursor is record)
                consumer.cursor = record.next;
        }
        record.pending = 0;
        record.source = null;
        --_delivery_count;
        ++_delivery_dropped;
        release(record);
    }

    void release(StoredLogMessage* record)
    {
        if (record.pending || record.historical)
            return;

        foreach (ref consumer; _consumers)
        {
            if (consumer.cursor is record)
                consumer.cursor = record.next;
            if (consumer.current is record)
                consumer.current = null;
        }
        if (record.previous)
            record.previous.next = record.next;
        else
            _records_head = record.next;
        if (record.next)
            record.next.previous = record.previous;
        else
            _records_tail = record.previous;
        free(record);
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
        while (_history_count > _history_limit)
            drop_oldest_history();

        bool expire = _history_max_age > Duration.zero;
        SysTime cutoff;
        if (expire)
            cutoff = getSysTime() - _history_max_age;

        StoredLogMessage* record = _history_head;
        while (record)
        {
            StoredLogMessage* next = next_historical(record.next);
            LogMessage msg = record.message.message();
            if (!matches_history(msg) || (expire && msg.timestamp < cutoff))
                drop_history(record);
            record = next;
        }
    }

    void drop_oldest_history()
    {
        assert(_history_head && _history_head.historical);
        drop_history(_history_head);
    }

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
    import manager.system : hostname;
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
    static const(char)[] format(scope ref const LogMessage msg, ClientFeatures features)
        => features & ClientFeatures.fullcolour ? format_log_line(msg) : format_log_text(msg);

    // a line past half the temp arena may not format at all, so a longer one is cut and says by how much
    if (msg.message.length <= 2000)
    {
        if (const(char)[] line = format(msg, features))
            return line;
    }
    size_t keep = msg.message.length < 1024 ? msg.message.length : 1024;
    while (keep && keep < msg.message.length && (msg.message[keep] & 0xC0) == 0x80)
        --keep;
    LogMessage part = msg;
    part.message = tconcat(msg.message[0 .. keep], " [+", msg.message.length - keep, " bytes]");
    return format(part, features);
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

version (unittest) void test_log_view_redraw(Application app)
{
    import urt.mem.pagepool : Page, page_free;
    import urt.string.ansi : ANSI_ARROW_UP;

    LogModule* logs = get_module!LogModule;
    uint limit = logs._history_limit;
    logs.resize_history(64);
    logs.clear_history();
    scope (exit) logs.resize_history(limit);

    static void log_line(LogModule* logs, uint n)
    {
        LogMessage msg = LogMessage(Severity.info, "redraw", null, tconcat("line-", n, ';'), null, getSysTime());
        logs.enqueue(msg);
    }

    static size_t count(const(char)[] text, const(char)[] what)
    {
        size_t n;
        foreach (i; 0 .. text.length)
            n += text[i .. $].startsWith(what);
        return n;
    }

    // an idle view writes nothing; a line, a loss, a key and a resize each draw one frame
    {
        static size_t frames(StringSession session)
        {
            session.clearOutput();
            foreach (_; 0 .. 5)
                session.update();
            size_t n = count(session.getOutput(), "\x1b[?2026h");
            assert(n || session.getOutput().length == 0);
            return n;
        }

        StringSession session = app.console.createSession!StringSession();
        scope (exit) app.console.destroy_session(session);
        ClientFeatures vt100 = terminal_features(TerminalProfile.vt100);
        session.set_features(vt100, 80, 10);
        session.feed_input("/log/print tag=redraw\n");
        session.update();
        assert(!session.is_idle && count(session.getOutput(), "\x1b[?2026h") == 1);
        assert(frames(session) == 0, "an idle view writes nothing");
        log_line(logs, 1);
        assert(frames(session) == 1 && session.getOutput().contains("line-1;"));
        foreach (i, ref consumer; logs._consumers)
            if (consumer.active && consumer.filter.tag_prefix == "redraw")
                logs.record_lost(LogConsumerHandle(cast(int)i));
        assert(frames(session) == 1);
        session.feed_input(ANSI_ARROW_UP);
        assert(frames(session) == 1);
        session.set_features(vt100, 60, 12);
        assert(frames(session) == 1);
        assert(frames(session) == 0);

        // an inline frame that shrinks leaves the cursor where the next one expects it
        session.set_features(vt100, 20, 12);
        assert(frames(session) == 1);
        size_t rows = count(session.getOutput(), "\r\n");
        session.set_features(vt100, 80, 12);
        assert(frames(session) == 1 && session.getOutput().contains(tconcat("\x1b[", rows, 'A')));
        assert(rows > 1 && count(session.getOutput(), "\n") == 1 && count(session.getOutput(), "\x1b[J") == 1);
        session.feed_input("q");
        session.update();
        assert(session.is_idle);
    }

    static void drain(ProducerSession session, ref Array!char output)
    {
        TxStatus status;
        while (Page* page = session.produce(TxRequest(max_tx_page), status))
        {
            output ~= cast(const(char)[])page.data;
            page_free(page);
        }
    }

    // a frame waits while the line holds the last one, then shows what arrived meanwhile
    {
        ProducerSession session = app.console.createSession!ProducerSession();
        scope (exit) app.console.destroy_session(session);
        session.set_features(terminal_features(TerminalProfile.vt100), 80, 10);
        session.feed_input("/log/print tag=redraw\n");
        Array!char output;
        drain(session, output);
        session.update();
        log_line(logs, 2);
        session.update();
        drain(session, output);
        assert(count(output[], "line-1;") == 1 && count(output[], "line-2;") == 0);
        output.clear();
        session.update();
        drain(session, output);
        assert(count(output[], "line-2;") == 1);
        session.close_session();
    }

    // a frame longer than the session holds goes out whole, over as many updates as the line needs
    {
        logs.clear_history();
        foreach (i; 0 .. 60)
        {
            char[300] text = '.';
            const(char)[] id = tconcat("line-", i, ';');
            text[0 .. id.length] = id[];
            text[$ - 4 .. $] = "end;";
            LogMessage msg = LogMessage(Severity.info, "redraw", null, text[], null, getSysTime());
            logs.enqueue(msg);
        }
        ProducerSession session = app.console.createSession!ProducerSession();
        scope (exit) app.console.destroy_session(session);
        session.set_features(terminal_features(TerminalProfile.vt100), 100, 250);
        session.feed_input("/log/print tag=redraw\n");
        Array!char output;
        drain(session, output);
        foreach (i; 0 .. 40)
        {
            session.update();
            if (i == 2)
                log_line(logs, 60);
            if (i < 5)
                continue;
            drain(session, output);
            if (count(output[], "\x1b[?2026l"))
                break;
        }
        assert(count(output[], "\x1b[?2026h") == 1 && count(output[], "\x1b[?2026l") == 1, "the frame closes");
        assert(count(output[], "line-") == 60 && count(output[], "end;") == 60 && count(output[], "lost]") == 0, "every row is drawn");
        assert(output.length > 16 * 1024 && count(output[], "\r\x1b[K") == 60 * 4);
        output.clear();
        foreach (_; 0 .. 40)
        {
            session.update();
            drain(session, output);
        }
        assert(count(output[], "\x1b[?2026l") == 1 && count(output[], "line-60;") == 1, "what arrived meanwhile is the next frame");

        // a resize part way starts the frame again, and quitting part way closes it
        log_line(logs, 61);
        session.update();
        session.set_features(terminal_features(TerminalProfile.vt100), 90, 250);
        output.clear();
        drain(session, output);
        foreach (_; 0 .. 2)
        {
            session.update();
            drain(session, output);
        }
        assert(count(output[], "\x1b[?2026h") == 2 && count(output[], "\x1b[?2026l") == 1);
        output.clear();
        session.close_session();
        drain(session, output);
        assert(count(output[], "\x1b[?2026l") == 1);
    }

    // a tall screen the content does not fill, then one too small to draw on
    {
        ProducerSession session = app.console.createSession!ProducerSession();
        scope (exit) app.console.destroy_session(session);
        ClientFeatures vt100 = terminal_features(TerminalProfile.vt100);
        session.set_features(vt100, 100, 100);
        session.feed_input("/log/print tag=redraw\n");
        Array!char output;

        static void run(ProducerSession session, ref Array!char output)
        {
            output.clear();
            foreach (_; 0 .. 40)
            {
                session.update();
                drain(session, output);
            }
        }

        run(session, output);
        assert(output[].contains("\x1b[?1049h"), "the view is fullscreen");
        session.set_features(vt100, 250, 3000);
        run(session, output);
        assert(count(output[], "\x1b[?2026h") == 1 && count(output[], "\x1b[?2026l") == 1, "a mostly empty frame goes once");
        assert(count(output[], "q=quit") == 1 && count(output[], "lost]") == 0);
        run(session, output);
        assert(output.length == 0, "then the view is idle");

        log_line(logs, 62);
        session.update();
        session.set_features(vt100, 100, 2);
        run(session, output);
        assert(count(output[], "\x1b[?2026h") == 1 && count(output[], "\x1b[?2026l") == 1, "a frame that is dropped is closed");
        session.feed_input("q");
        run(session, output);
        assert(session.is_idle && output[].contains("\x1b[?1049l"));
        assert(count(output[], "\x1b[?2026h") == 0 && count(output[], "\x1b[?2026l") == 0);
        session.close_session();
    }

    // a line too long to send whole is cut, says so, and does not hold up the next
    {
        static void log_long(LogModule* logs)
        {
            char[9000] text = '\n';
            LogMessage msg = LogMessage(Severity.info, "redraw", null, text[], null, getSysTime());
            logs.enqueue(msg);
        }

        logs.clear_history();
        log_long(logs);
        log_line(logs, 1);
        ProducerSession session = app.console.createSession!ProducerSession();
        scope (exit) app.console.destroy_session(session);
        session.set_features(terminal_features(TerminalProfile.dumb));
        session.feed_input("/log/print tag=redraw\n");
        Array!char output;
        foreach (i; 1 .. 3)
        {
            foreach (_; 0 .. 4)
            {
                session.update();
                drain(session, output);
            }
            size_t cut = output[].findFirst(" [+7976 bytes]\r\n");
            assert(cut < output.length, "the cut shows");
            assert(output[][cut .. $].contains(tconcat("line-", i, ';')), "the next line follows");
            output.clear();
            log_long(logs);
            log_line(logs, i + 1);
        }
        session.close_session();
    }

    // a terminal without cursor control is sent each line once, however long its output was blocked
    {
        logs.clear_history();
        foreach (i; 0 .. 60)
            log_line(logs, i);
        ProducerSession session = app.console.createSession!ProducerSession();
        scope (exit) app.console.destroy_session(session);
        session.set_features(terminal_features(TerminalProfile.dumb));
        session.feed_input("/log/print tag=redraw\n");
        foreach (i; 60 .. 160)
        {
            log_line(logs, i);
            session.update();
        }
        Array!char output;
        foreach (_; 0 .. 20)
        {
            drain(session, output);
            session.update();
        }
        assert(count(output[], "line-") == 160);
        size_t at;
        foreach (uint i; 0 .. 160)
        {
            size_t next = output[][at .. $].findFirst(tconcat("line-", i, ';'));
            assert(next < output.length - at, "each line goes once, in order");
            at += next + 1;
        }
        log_line(logs, 160);
        session.update();
        output.clear();
        drain(session, output);
        assert(count(output[], "line-") == 1 && count(output[], "line-160;") == 1);
        session.close_session();
    }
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
        filter.tag_prefix = _tag[];
        _filter = filter;
        _limit = limit;
        _stream = stream || !(session.features & ClientFeatures.cursor);
        _follow = true;

        if (_log_module.history_enabled)
        {
            _log_module._history_reading = true;
            scope (exit) _log_module._history_reading = false;
            LogHistoryCursor cursor;
            LogMessage msg;
            while (_log_module.next_history(cursor, msg))
            {
                if (matches(msg))
                    push(msg);
            }
        }
        _consumer = _log_module.register_consumer(filter);
    }

    ~this()
    {
        close_consumer();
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
            total += wrapped_rows(format_log_for_session(msg, session.features), w);
        }
        _walk = _walk_row = 0;
        return total;
    }

    override void render_content(uint offset, uint count, uint width)
    {
        import urt.string.ansi : visible_slice;

        if (width == 0)
            width = 80;
        foreach (row; offset .. offset + count)
        {
            char[512] slice = void;
            const(char)[] text;
            LogMessage msg;
            // the rows of a frame come in order, so the walk resumes where the last row left it
            for (; get_message(_walk, msg); ++_walk)
            {
                const(char)[] line = format_log_for_session(msg, session.features);
                uint rows = wrapped_rows(line, width);
                if (row < _walk_row + rows)
                {
                    uint start = (row - _walk_row) * width;
                    text = rows == 1 ? line : line.visible_slice(slice, start, start + width);
                    break;
                }
                _walk_row += rows;
            }
            session.write_output("\r\x1b[K", false);
            session.write_output(text, false);
            session.write_output("\r\n", false);
        }
    }

    override const(char)[] status_text()
    {
        if (_dropped)
            return tconcat(_count, " log entries, ", _dropped, " older entries dropped");
        return tconcat(_count, " log entries");
    }

protected:
    override bool continuous_redraw()
        => false;

    override void poll()
    {
        LogMessage msg;
        if (_stream && !_stream_ready)
        {
            for (; get_message(0, msg); --_count)
            {
                if (!write_stream_message(msg))
                    return;
                _head = (_head + 1) % _limit;
            }
            _messages.clear();
            _stream_ready = true;
        }
        if (uint lost = _log_module.lost(_consumer))
        {
            if (!_stream)
            {
                _dropped += lost;
                request_redraw();
            }
            else if (!session.offer_output(tconcat("[log: ", lost, " lines lost]"), true))
                return;
            _log_module.clear_lost(_consumer);
        }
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
    Array!RetainedLogMessage _messages;
    String _tag;
    String _match;
    LogFilter _filter;
    uint _head;
    uint _count;
    uint _dropped;
    uint _limit;
    uint _walk;         // the message a frame has drawn to, and the row it starts at
    uint _walk_row;
    bool _stream;
    bool _stream_ready;
    bool _stream_cancelled;

    static uint wrapped_rows(const(char)[] line, uint width)
    {
        uint visible = cast(uint)visible_width(line);
        return visible == 0 ? 1 : (visible + width - 1) / width;
    }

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

        uint slot;
        if (_count == _limit)
        {
            slot = _head;
            _messages[slot].clear();
            _head = (_head + 1) % _limit;
            ++_dropped;
        }
        else
        {
            _messages ~= RetainedLogMessage.init;
            slot = _count;
            ++_count;
        }
        _messages[slot].assign(msg);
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

    RetainedLogMessage retained;
    retained.assign(input);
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
    import manager.system : hostname;
    String was = hostname;
    hostname = StringLit!"host";
    assert(format_log_for_session(restored, ClientFeatures.vt100) == "[Warning] test 'object': hello");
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
    LogHistoryCursor cursor;
    assert(module_.next_history(cursor, delivered));
    assert(delivered.message == "release");

    module_.unregister_consumer(first);
    queued.message = "history-only";
    module_.enqueue(queued);
    assert(module_._delivery_count == 0);
    cursor = LogHistoryCursor.init;
    assert(module_.next_history(cursor, delivered));
    assert(delivered.message == "history-only");

    module_.resize_history(2);
    queued.severity = Severity.error;
    queued.message = "history-error";
    module_.enqueue(queued);
    assert(module_.history_count == 2);
    module_._history_max_severity = Severity.warning;
    module_.trim_history();
    assert(module_.history_count == 1);
    cursor = LogHistoryCursor.init;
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
