module manager.cron;

import urt.mem;
import urt.mem.temp : tconcat;
import urt.meta.enuminfo : enum_from_key;
import urt.result : StringResult;
import urt.string;
import urt.time;

import manager : g_app, get_module;
import manager.plugin;
import manager.signal;

nothrow @nogc:


enum Weekday : ubyte
{
    sun, mon, tue, wed, thu, fri, sat
}

enum TimeKind : ubyte
{
    duration,
    tod,
    absolute,
}

// The built-in time signal provider: schemes `every:<dur>`, `at:<hh:mm>?days=...`, `when:<datetime>`.
struct CronModule
{
    mixin DeclareStaticModule!"cron";
    static __gshared CronModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.register_enum!Weekday();

        g_app.register_signal_provider(StringLit!"every", signal_provider(&this));
        g_app.register_signal_provider(StringLit!"at", signal_provider(&this));
        g_app.register_signal_provider(StringLit!"when", signal_provider(&this));
    }

    StringResult validate(ref const SignalUri uri) const
    {
        TimeSpec spec;
        return parse_time(uri, spec);
    }

    StringResult subscribe(ref const SignalUri uri, SignalSink sink, out SignalSub handle)
    {
        TimeSpec spec;
        StringResult e = parse_time(uri, spec);
        if (!e)
            return e;

        TimeSub s = alloc!TimeSub();
        s.sink = sink;
        s.kind = spec.kind;
        s.schedule = spec.schedule;
        s.at = spec.at;
        s.when = spec.when;
        s.days_mask = spec.days_mask;
        s.repeat = spec.repeat;

        s.arm();
        handle = s;
        return StringResult.success;
    }

    void unsubscribe(SignalSub handle)
    {
        TimeSub s = cast(TimeSub)cast(void*)handle;
        s.release();
    }

    SysTime next_run(SignalSub handle) const
    {
        TimeSub s = cast(TimeSub)cast(void*)handle;
        return s.next_run();
    }
}


private:

final class TimeSub : SignalSub
{
nothrow @nogc:

    SignalSink sink;
    TimeKind kind;
    Duration schedule;
    TimeOfDay at;
    SysTime when;
    ubyte days_mask = 0x7F;
    bool repeat = true;

    override ISignalProvider provider()
        => signal_provider(get_module!CronModule);

    void arm()
    {
        SysTime now = getSysTime();
        final switch (kind)
        {
            case TimeKind.duration: _next = now + schedule; break;
            case TimeKind.tod:      _next = next_occurrence(now, at, days_mask); break;
            case TimeKind.absolute: _next = when; break;
        }

        _done = false;
        schedule_fire(getTime());

        if (kind == TimeKind.tod || kind == TimeKind.absolute)
        {
            g_app.subscribe_wallclock_change(&on_wallclock_change);
            _wc_subscribed = true;
        }
    }

    void disarm()
    {
        if (_wc_subscribed)
        {
            g_app.unsubscribe_wallclock_change(&on_wallclock_change);
            _wc_subscribed = false;
        }
        if (_fire_scheduled)
        {
            g_app.cancel(&on_fire);
            _fire_scheduled = false;
        }
    }

    // the sink may unsubscribe us (an automation restarting or removing itself), so a release
    // during on_fire defers the free until the sink returns
    void release()
    {
        disarm();
        if (_firing)
            _released = true;
        else
            free(this);
    }

    SysTime next_run() const
        => _done ? SysTime() : _next;

private:
    SysTime _next;
    bool _fire_scheduled;
    bool _wc_subscribed;
    bool _done;
    bool _firing;
    bool _released;

    void schedule_fire(MonoTime anchor)
    {
        Duration until;
        final switch (kind)
        {
            case TimeKind.duration:
                g_app.schedule(anchor + schedule, &on_fire);
                _fire_scheduled = true;
                return;
            case TimeKind.tod:
            case TimeKind.absolute:
                until = _next - getSysTime();
                if (until < Duration.zero)
                    until = Duration.zero;   // missed deadline -> fire immediately
                break;
        }
        g_app.schedule(getTime() + until, &on_fire);
        _fire_scheduled = true;
    }

    void on_fire(MonoTime scheduled)
    {
        _fire_scheduled = false;

        SignalEvent ev = { source: "time" };
        _firing = true;
        sink(scheduled, ev);
        _firing = false;
        if (_released)
        {
            free(this);
            return;
        }

        bool one_shot = false;
        final switch (kind)
        {
            case TimeKind.absolute:
                one_shot = true;
                break;
            case TimeKind.duration:
                one_shot = !repeat;
                if (!one_shot)
                    _next = _next + schedule;
                break;
            case TimeKind.tod:
                one_shot = !repeat;
                if (!one_shot)
                    _next = next_occurrence(getSysTime(), at, days_mask);
                break;
        }

        if (one_shot)
            _done = true;
        else
            schedule_fire(scheduled);
    }

    void on_wallclock_change(Duration)
    {
        if (_done)
            return;
        if (_fire_scheduled)
        {
            g_app.cancel(&on_fire);
            _fire_scheduled = false;
        }
        if (kind == TimeKind.tod)
            _next = next_occurrence(getSysTime(), at, days_mask);
        schedule_fire(getTime());
    }
}

struct TimeSpec
{
    TimeKind kind;
    Duration schedule;
    TimeOfDay at;
    SysTime when;
    ubyte days_mask = 0x7F;
    bool repeat = true;
}

// Parse a time URI's body and query into `spec`; error message on malformed input. Shared by
// validate() (discards the spec) and subscribe() (copies it into the allocated TimeSub).
StringResult parse_time(ref const SignalUri uri, out TimeSpec spec)
{
    if (const(char)[] r = uri_param(uri.query, "repeat"))
        spec.repeat = !(r == "false" || r == "0" || r == "no");

    switch (uri.scheme)
    {
        case "every":
            // A negative delay shorter than one platform tick parses as zero.
            if (!uri.body.length || uri.body[0] == '-' ||
                spec.schedule.fromString(uri.body) != cast(ptrdiff_t)uri.body.length ||
                (spec.repeat && spec.schedule == Duration.zero))
                return StringResult(tconcat("bad duration: ", uri.body));
            spec.kind = TimeKind.duration;
            break;
        case "at":
            if (spec.at.fromString(uri.body) != cast(ptrdiff_t)uri.body.length)
                return StringResult(tconcat("bad time of day: ", uri.body));
            spec.kind = TimeKind.tod;
            if (const(char)[] d = uri_param(uri.query, "days"))
                spec.days_mask = parse_days(d);
            break;
        case "when":
            if (spec.when.fromString(uri.body) != cast(ptrdiff_t)uri.body.length)
                return StringResult(tconcat("bad date/time: ", uri.body));
            spec.kind = TimeKind.absolute;
            break;
        default:
            return StringResult(tconcat("unsupported time signal: ", uri.scheme));
    }

    return StringResult.success;
}

ubyte parse_days(const(char)[] s)
{
    ubyte mask = 0;
    while (s.length)
    {
        size_t c = 0;
        while (c < s.length && s[c] != ',')
            ++c;
        const(char)[] d = s[0 .. c];
        s = (c < s.length) ? s[c + 1 .. $] : null;
        if (const(Weekday)* day = enum_from_key!Weekday(d))
            mask |= cast(ubyte)(1 << *day);
    }
    return mask ? mask : 0x7F;
}

unittest
{
    SignalUri uri;
    TimeSpec spec;
    foreach (input; ["every:-1s", "every:0s", "every:0s?repeat=true", "every:-1s?repeat=false", "every:-1ns?repeat=false"])
    {
        assert(parse_signal_uri(input, uri));
        assert(!CronModule.module_state.validate(uri));
    }

    foreach (input; ["every:0s?repeat=false", "every:0s?repeat=0", "every:0s?repeat=no"])
    {
        assert(parse_signal_uri(input, uri));
        assert(parse_time(uri, spec));
        assert(!spec.repeat && spec.schedule == Duration.zero);
    }

    assert(parse_signal_uri("every:1ms", uri));
    assert(parse_time(uri, spec));
    assert(spec.repeat && spec.schedule == 1.msecs);
}