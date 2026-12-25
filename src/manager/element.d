module manager.element;

// Elements host the typed series (manager.series) and publish changes to subscribers.
//
// Readers take one of two forms. A Cursor is an incremental reader: it holds a stable id into
// the store's CursorSlot array, where its retention hold lives, so a pinned cursor keeps
// buckets alive until it has consumed them. read_records() is the cursor-less form: random
// access by index, no pin, subject to eviction between calls.
//
// TODO: durable cursor holders keep a raw Element* across frames (the recorder is the only
// one). That is safe solely because elements are never destroyed today - teardown() has no
// production caller, Device.~this only clears computations, and ElementLifecycleEvent.destroyed
// is never signalled, so a removed device leaks its elements rather than freeing them. When
// element destruction becomes real (device removal, profile reload, dynamic per-VIN sessions),
// durable holders must key by EID and deref per use, or they dangle. An EID-keyed cursor
// wrapper existed for exactly this, went unused for lack of a lifecycle to defend against,
// and was deleted; rebuild it there rather than inferring the pattern anew.

import urt.array;
import urt.lifetime;
import urt.log : writeWarning;
import urt.mem.alloc;
import urt.mem.reclaim : ReclaimResult;
import urt.si.quantity : Quantity;
import urt.si.unit : ScaledUnit;
import urt.string;
import urt.time;
import urt.traits : Unqual;
import urt.variant;

import manager.base : BaseObject;
import manager.component;
import manager.device;
public import manager.series;
import manager.id : EID;

nothrow @nogc:


alias Subscriber = void delegate(ref const SampleUpdate update) nothrow @nogc;

enum ElementLifecycleEvent : ubyte
{
    created,
    destroyed,
}

alias ElementLifecycleHandler = void delegate(Element* e, ElementLifecycleEvent event) nothrow @nogc;

void register_element_lifecycle_handler(ElementLifecycleHandler handler)
{
    _on_element_lifecycle ~= handler;
}

void sweep_dirty(scope void delegate(ref Element) nothrow @nogc visit)
{
    // writes during a visit re-enlist into a fresh list for the next sweep
    Array!(Element*) list = g_dirty_elements.move;
    foreach (e; list)
    {
        e._status &= ~Element.Flags.dirty_listed;
        visit(*e);
    }
}

struct SampleUpdate
{
nothrow @nogc:

    Element* element;
    const(void)[] records;
    const(SysTime)[] times;
    const(ulong)[] ticks;
    Subscriber who;
    Variant value;
    Variant previous;
    SysTime timestamp;
    SysTime previous_timestamp;
    SeriesEvent event;
    bool value_ready;

    uint count() const pure
        => records.length ? cast(uint)(records.length / element.data_format.stride) : value_ready;

    SysTime time(size_t i) const
        => records.length
            ? (times.length ? times[i] : element.data_format.clock.to_wall(ticks[i]))
            : timestamp;

    Variant box(size_t i) const
        => records.length
            ? box_record(cast(const(ubyte)*)records.ptr + i * element.data_format.stride, *element.data_format)
            : value;
}

// A commit scope defers subscriber delivery: writes between begin_commit and end_commit apply
// to their elements immediately through the normal write paths, and their updates deliver when
// the outermost scope closes, so subscribers only ever run against a fully applied frame.
// Property owners apply their side effects, including cascaded property writes, before
// observers run. Writes made by observers form the next frame.
// Batch record/time slices written inside a scope are borrowed until the scope closes;
// single-sample writes travel as their boxed value.
void begin_commit()
{
    ++g_commit_depth;
}

void end_commit()
{
    assert(g_commit_depth != 0, "unbalanced end_commit");
    if (--g_commit_depth != 0)
        return;
    flush_pending();
}

struct CommitScope
{
nothrow @nogc:

    @disable this();
    @disable this(this);

    ~this()
    {
        end_commit();
    }

private:
    this(int)
    {
        begin_commit();
    }
}

CommitScope open_commit()
    => CommitScope(0);

// records of several elements held apart from their stores until they publish together; add an element's records consecutively
struct RecordStage
{
nothrow @nogc:

    @disable this(this);

    ~this()
    {
        clear();
    }

    size_t bytes() const pure
        => _held ? (_held.used + _held.count) * ulong.sizeof : 0;

    // memory ran short: add dropped all it held, or publish left an element unknown. Add no more until clear()
    bool failed() const pure
        => _failed;

    // a null v is a gap from t; returns why v was refused, null = held or failed
    const(char)[] add(Element* e, ref const Variant v, SysTime t)
    {
        Scalar s;
        const(void)[] record;
        bool gap = v.isNull;
        if (!gap)
        {
            if (const(char)[] error = unbox_record(v, *e.data_format, s, record))
                return error;
        }
        if (!_held)
            _held = alloc!Held();
        Held* h = _held;
        // the most one record takes, checked before anything changes
        if (!h || !reserve(h.times, h.count + 1) || !reserve(h.data, h.used + run_words + words_through(0, record.length, true)))
        {
            clear();
            _failed = true;
            return null;
        }

        EID node = e.ensure_eid();
        Run* run = cast(Run*)(h.data.ptr + h.run);
        if (!h.used || gap || !run.words || run.count == ushort.max || run.node != node || run.format != e.format)
        {
            h.run = h.used;
            run = cast(Run*)(h.data.ptr + h.run);
            run.node.raw = node.raw;
            run.words = 0;
            run.count = 0;
            run.format = e.format;
        }

        bool text = !gap && e.data_format.is_text;
        size_t at = text ? run.words * ulong.sizeof : run.count * record.length;
        ++run.count;
        run.words = words_through(at, record.length, text);
        h.used = cast(uint)(h.run + run_words) + run.words;
        h.times[h.count++] = t.ticks;
        ubyte* p = cast(ubyte*)(run + 1) + at;
        if (text)
        {
            *cast(uint*)p = cast(uint)record.length;
            p += uint.sizeof;
        }
        p[0 .. record.length] = cast(const(ubyte)[])record;
        return null;
    }

    // every record applies before any subscriber runs; those their element does not admit are dropped.
    // a text or wide value that finds no memory leaves its element unknown, never at an older value beside newer ones
    void publish(Subscriber who = null)
    {
        import manager : resolve_element;

        if (!_held)
            return;
        Held* held = _held;
        held.next = g_lent;
        g_lent = held;
        _held = null;

        begin_commit();
        const(SysTime)* time = cast(const(SysTime)*)held.times.ptr;
        Element* advanced;
        for (size_t at = 0; at < held.used; )
        {
            const(Run)* run = cast(const(Run)*)(held.data.ptr + at);
            at += run_words + run.words;
            const(SysTime)[] times = time[0 .. run.count];
            time += run.count;

            Element* e = resolve_element(run.node);
            if (!e || e.format != run.format)
                continue;
            // once one record is newer the rest follow it: times may step back, and the wire's are too coarse to order them
            size_t stale;
            if (e !is advanced)
                while (stale < times.length && !e.admits(times[stale]))
                    ++stale;
            if (stale == times.length)
                continue;
            advanced = e;

            bool stored = true;
            const(void)* records = run + 1;
            if (!run.words)
                e.invalidate(times[0], who);
            else if (e.data_format.is_text)
            {
                for (size_t i = 0; stored && i < times.length; ++i)
                {
                    uint length = *cast(const(uint)*)records;
                    if (i >= stale)
                        stored = e.write_text_sample((cast(const(char)*)records)[uint.sizeof .. uint.sizeof + length], times[i], who);
                    records += words_through(0, length, true) * ulong.sizeof;
                }
            }
            else
            {
                size_t stride = e.data_format.stride;
                stored = e.store_changes(records[stale * stride .. times.length * stride], times[stale .. $], who) || e.data_format.is_scalar;
            }
            if (!stored)
            {
                // from its last update, so the lost value is admitted when it comes again
                e.invalidate(e.last_update, who);
                e._status |= Element.Flags.unrecorded;
                _failed = true;
            }
        }
        end_commit();
    }

    void clear()
    {
        if (_held)
            free(_held);
        _held = null;
        _failed = false;
    }

private:
    // heads its records in Held.data: none for a gap, fixed strides packed, text as a uint length and the characters from an 8-byte boundary
    struct Run
    {
        EID node;
        uint words;
        ushort count;
        FormatId format;
    }

    enum run_words = Run.sizeof / ulong.sizeof;

    struct Held
    {
        ulong[] data;
        ulong[] times;          // SysTime ticks
        uint used;              // of data
        uint count;             // of times
        uint run;               // the last run's place in data
        Held* next;

    nothrow @nogc:
        ~this()
        {
            free(data);
            free(times);
        }
    }

    Held* _held;
    bool _failed;

    // an Array cannot report that it failed to grow
    static bool reserve(ref ulong[] buffer, size_t need)
    {
        if (need <= buffer.length)
            return true;
        version (unittest)
        {
            if (g_fail_stage_alloc)
                return false;
        }
        size_t capacity = buffer.length * 2;
        void[] grown = realloc(buffer, (capacity < need ? need : capacity) * ulong.sizeof);
        if (!grown.ptr)
            return false;
        buffer = cast(ulong[])grown;
        return true;
    }

    static uint words_through(size_t at, size_t length, bool text) pure
        => cast(uint)((at + length + (text ? uint.sizeof : 0) + ulong.sizeof - 1) / ulong.sizeof);
}

struct Subscription
{
    Subscriber callback;
    Subscription* next;
    // TODO: per-subscriber deadband band + anchor live here (see TODO.md element deadband)
}

struct Cursor
{
nothrow @nogc:

    Element* element;
    ulong position;
    ubyte id;

    bool pending() const
        => element._history && element._history.head > position;

    void seek(ulong pos)
    {
        SeriesStore* h = element._history;
        if (pos > h.head)
            pos = h.head;
        position = pos;
        CursorSlot* slot = h.find_cursor(id);
        if (slot.pinned)
            slot.pin_position = pos;
    }

    RecordBlock next(uint max_records)
    {
        SeriesStore* h = element._history;
        CursorSlot* slot = h.find_cursor(id);
        RecordBlock r = h.read(element.format, position, max_records, slot);
        if (r.count)
        {
            r.lost = r.first_index - position;  // records evicted or destroyed below the block
            position = r.first_index + r.count;
        }
        if (slot.pinned)
            slot.pin_position = position;
        return r;
    }
}
enum Access : ubyte
{
    none = 0,
    read = 1,
    write = 2,
    read_write = 3
}

enum SamplingMode : ubyte
{
    manual,
    constant,
    dependent,

    // these signal how bindings intend to interact with the element
    poll,
    report,
    on_demand,
    config
}

struct Element
{
nothrow @nogc:

    enum max_bindings = 4;
    enum binding_index_mask = max_bindings - 1;
    enum binding_access_shift = 2;
    enum binding_destroyed = ubyte.max - 1;
    enum binding_end = ubyte.max;
    static assert(max_bindings == 1 << binding_access_shift);
    static assert(FormatId.invalid == ushort.max);

    String name;
    String desc;
    String display_unit;

    SysTime last_update;

    ref const(String) id() const pure
        => _id;

    package(manager) void id(String value)
    {
        _id = value.move;
    }

    package EID _eid;

    inout(Component) parent() inout pure
        => has_property_owner ? null : cast(inout(Component))_parent;

    void parent(Component component)
    {
        assert(!has_property_owner);
        _parent = cast(void*)component;
    }

    static assert(Access.max <= 3 && SamplingMode.max <= 7 && Flags.min >= 1 << 5,
                  "the status byte is full");

    Access access() const pure
        => cast(Access)(_status & 3);
    void access(Access value)
    {
        _status = cast(ubyte)((_status & ~3) | value);
    }

    SamplingMode sampling_mode() const pure
        => cast(SamplingMode)((_status >> 2) & 7);
    void sampling_mode(SamplingMode value)
    {
        _status = cast(ubyte)((_status & ~0x1C) | (value << 2));
    }

    this(this) @disable;

    double normalised_value() const
    {
        debug assert(has_value);
        return value.asQuantity().normalise().value;
    }

    double scaled_value(ScaledUnit unit)() const
    {
        import urt.si.quantity : Quantity;
        debug assert(has_value);
        return Quantity!(double, unit)(value.asQuantity()).value;
    }

    double scaled_value(ScaledUnit unit) const
    {
        debug assert(has_value);
        return value.asQuantity().adjust_scale(unit).value;
    }

    Variant value() @property const
        => record_value();

    T read(T)() const
    {
        static if (is(T == String))
        {
            debug assert(data_format.is_text, "element does not hold text");
            debug assert(!_history, "text series has no String handle; read const(char)[]");
            return has_value ? text_register : String();
        }
        else static if (is(T : const(char)[]))
        {
            debug assert(data_format.is_text, "element does not hold text");
            return text_value();
        }
        else static if (ValidUserType!(Unqual!T))
        {
            alias U = Unqual!T;
            static assert(U.sizeof <= Scalar.sizeof, "wide user values cannot use the scalar register");
            debug assert(data_format.is_scalar && data_format.type == ValueType.user, "element does not hold a scalar user value");
            debug assert(data_format.user_type.type_id == TypeDetailsFor!U.type_id, "element type mismatch");
            return *cast(const(T)*)_latest.raw.ptr;
        }
        else
        {
            debug assert(data_format.is_scalar, "element record does not fit the scalar register");
            debug assert(scalar_type!T == data_format.type, "element type mismatch");
            static if (is(Unqual!T == Duration))
                return nsecs(*cast(const(long)*)_latest.raw.ptr);
            else
                return *cast(const(T)*)_latest.raw.ptr;
        }
    }

    const(char)[] try_write(T)(auto ref T v, SysTime t = getSysTime(), Subscriber who = null)
    {
        assert(format.valid, "element has no data format");
        static if (is(T == String) || is(T : const(char)[]))
        {
            if (!data_format.is_text)
                return "incompatible value";
            store_sample(v, t, who);
            return null;
        }
        else
        {
            static if (ValidUserType!(Unqual!T))
            {
                alias U = Unqual!T;
                static if (U.sizeof > Scalar.sizeof)
                    return "incompatible value";
                else
                {
                    Scalar s;
                    s.u = 0;
                    s.raw[0 .. U.sizeof] = (cast(const(ubyte)*)&v)[0 .. U.sizeof];
                    return try_write_scalar(s, ValueType.user, TypeDetailsFor!U.type_id, t, who);
                }
            }
            else
            {
                static if (is(T Base == enum))
                    Scalar s = Scalar.of(cast(Base)v);
                else
                    Scalar s = Scalar.of(v);
                return try_write_scalar(s, scalar_type!T, 0, t, who);
            }
        }
    }

    void value(T)(auto ref T v, SysTime timestamp = getSysTime(), Subscriber who = null)
    {
        assert(format.valid, "element has no data format");
        static if (is(immutable T == immutable Variant))
            try_set(v, timestamp, who);
        else
            write_sample(v, timestamp, who);
    }

    // false only when an allocation kept the record out of history, so writing it again may succeed
    pragma(inline, true)
    bool write_sample(T)(T v, SysTime t = getSysTime(), Subscriber who = null)
    {
        static if (is(T == String))
            return store_sample(v.move, t, who);
        else static if (is(T : const(char)[]))
            return store_sample(v, t, who);
        else static if (is(Unqual!T == Quantity!(N, scale), N, ScaledUnit scale))
            return write_scalar(Scalar.of(v), value_type_of!N, v.unit, t, who);
        else static if (__traits(compiles, ValueType(scalar_type!T)))
            return write_scalar(Scalar.of(v), scalar_type!T, ScaledUnit(), t, who);
        else
        {
            Variant boxed = Variant(v);
            const(char)[] error;
            return update_typed_series(boxed, t, who, error);
        }
    }

    private bool write_scalar(Scalar s, ValueType type, ScaledUnit unit, SysTime t, Subscriber who)
    {
        const(DataFormat)* f = data_format;
        bool same_unit = f.desc == DataFormat.Desc.quantity ? f.unit == unit : unit == ScaledUnit();
        if (type == f.type && same_unit)
        {
            debug assert(f.count == 1, "a single typed value must describe one record");
            return store_scalar(s, t, who);
        }
        DataFormat src = DataFormat(type, SeriesKind.held, unit);
        Variant boxed = box_record(s.raw.ptr, src);
        const(char)[] error;
        return update_typed_series(boxed, t, who, error);
    }

    void write_record(const(void)[] record, SysTime t = getSysTime(), Subscriber who = null)
    {
        store_record(record, t, who);
    }

    // TB selects the timebase: SysTime wall timestamps, or ulong ticks in the format's clock domain.
    // Returns how many records were dealt with, always a prefix: do not send those again. A record the element can never hold
    // (a text too large, a value that does not convert) is dropped and counts. Fewer than given means an allocation failed, and
    // the rest may be written again. The value, last_update and the subscribers' update cover what was stored, except that a
    // scalar write history took none of is still published whole: the live value outranks its history.
    // Text and converted samples are each a write of their own.
    size_t write_samples(T, TB)(const(T)[] samples, const(TB)[] times, Subscriber who = null)
        if (is(immutable TB == immutable SysTime) || is(immutable TB == immutable ulong))
    {
        enum wall = is(immutable TB == immutable SysTime);
        static if (is(T == String) || is(T : const(char)[]))
        {
            static assert(wall, "text samples cannot use device ticks");
            return store_samples(samples, times, who);
        }
        else
        {
            static assert(is(typeof(value_type_of!T)));
            if (value_type_of!T == data_format.type)
                return store_samples(samples, times, who);
            debug assert(samples.length == times.length);
            foreach (i, sample; samples)
            {
                static if (wall)
                    SysTime t = times[i];
                else
                    SysTime t = data_format.clock.to_wall(times[i]);
                if (!write_sample(sample, t, who))
                    return i;
            }
            return samples.length;
        }
    }

    // Whether a remote's record from t supersedes what is held. Only a lost value may come again at last_update itself, as it
    // may share that time with the last record stored. A gap the source reported refuses it: accepting there would let
    // peers that relay in a ring pass one value and gap around for ever.
    bool admits(SysTime t) const pure
        => t > last_update || (t == last_update && !has_value && (_status & Flags.unrecorded));

    // The value stops being known at `t`: history ends there, and the element reads as unset until its next sample.
    void invalidate(SysTime t = getSysTime(), Subscriber who = null)
    {
        _status &= ~Flags.unrecorded;
        if (!has_value && _last_update != SysTime())
            return;     // already unknown, since _last_update
        if (has_value && !_history && _sync_peers)
            create_sync_store();    // before _last_update moves: it seeds record 0 with the value's own time
        if (t > last_update)
            last_update = t;
        _last_update = last_update;
        if (!has_value)
            return;     // never had a value: now unknown since t
        if (_history)
            _history.end_tail(data_format.clock ? data_format.clock.from_wall(_last_update) : unix_time_ns(_last_update) / 1000);
        release_register();
        _latest.u = 0;
        _status |= Flags.unset;
        mark_dirty();

        SampleUpdate update;
        update.element = &this;
        update.who = who;
        update.event = SeriesEvent.gap;
        update.timestamp = _last_update;
        submit(update, false);
    }

    EID eid() const pure
        => _eid;

    EID ensure_eid()
    {
        if (_eid)
            return _eid;
        Component c = parent;
        while (c && !c.is_device)
            c = c.parent;
        if (!c)
            return EID.invalid;
        Device d = cast(Device)cast(void*)c;    // extern(C++) has no dynamic cast; is_device checked above
        if (!d.cid)
            return EID.invalid;
        _eid = d.cid.element(d.element_ids.allocate(&this));
        return _eid;
    }

    // checked write for external writers (console, sync set, property setters); null = stored
    const(char)[] try_set(ref const Variant v, SysTime timestamp = getSysTime(), Subscriber who = null)
    {
        assert(format.valid, "element has no data format");
        const(char)[] error;
        update_typed_series(v, timestamp, who, error);
        return error;
    }

    void force_update(SysTime timestamp)
    {
        if (!has_value || timestamp <= last_update)
            return;
        SysTime previous_timestamp = last_update;
        last_update = timestamp;
        if (!has_subscribers)
            return;

        Variant current = record_value();
        SampleUpdate update;
        update.element = &this;
        update.value = current;
        update.previous = current.move;
        update.timestamp = timestamp;
        update.previous_timestamp = previous_timestamp;
        update.value_ready = true;
        submit(update, false);
    }

    ptrdiff_t full_path(char[] buf) const nothrow @nogc
    {
        size_t pos;
        if (parent)
        {
            pos = parent.full_path(buf);
            if (pos < buf.length)
                buf[pos] = '.';
            ++pos;
        }
        if (pos + id.length <= buf.length)
            buf[pos .. pos + id.length] = id[];
        return pos + id.length;
    }

public:

    FormatId format() const pure
        => _format ? cast(FormatId)(_format - 1) : FormatId.invalid;

    // the format decides how _latest is read, so a change has to hand the register over:
    // a text register holds an owned String, and releasing scalar bytes as one corrupts the heap
    void format(FormatId value)
    {
        if (value == format)
            return;
        release_register();
        _latest.u = 0;
        _status = cast(ubyte)((_status & ~Flags.unrecorded) | Flags.unset);
        _last_update = SysTime();
        _format = value.valid ? cast(ushort)(value + 1) : 0;
    }

    const(DataFormat)* data_format() const pure
        => format_info(format);


    ref const(Scalar) latest_record() const pure
        => _latest;

    SysTime record_update() const pure
        => _last_update;

    bool has_value() const pure
        => !(_status & Flags.unset);

    Variant record_value() const
    {
        if (format.valid && has_value)
        {
            if (data_format.is_scalar)
                return box_record(_latest.raw.ptr, *data_format);
            if (data_format.is_text)
                return Variant(text_value());
            if (data_format.is_wide)
            {
                const(void)[] tail = tail_record();
                if (tail)
                    return box_record(tail.ptr, *data_format);
            }
        }
        return Variant();
    }

    // Without a store the value is a String held in the record register, and the slice is stable
    // until the next write to this element. Once the store holds a value it borrows the open
    // bucket's heap, which the next write may reallocate.
    const(char)[] text_value() const pure
    {
        if (!format.valid || !data_format.is_text || !has_value)
            return null;
        if (_history && _history.buckets.length)
        {
            const(Bucket)* b = _history.buckets[$-1];
            if (b.count && b.samples)
                return cast(const(char)[])heap_view(b.heap, (cast(const(ushort)*)b.samples)[b.count - 1]);
        }
        return text_register[];
    }

    // Wide records don't fit the Scalar register. Without a store the register points at one
    // owned stride-sized buffer, overwritten in place; once the store holds a record latest is
    // the open bucket's tail record.
    const(void)[] tail_record() const pure
    {
        if (!format.valid || !data_format.is_wide)
            return null;
        if (_history && _history.buckets.length)
        {
            const(Bucket)* b = _history.buckets[$-1];
            if (b.count && b.samples)
            {
                ubyte stride = format_info(b.format).stride;
                return (cast(const(ubyte)*)b.samples)[(b.count - 1) * stride .. b.count * stride];
            }
        }
        const(void)* held = wide_register();
        return held ? held[0 .. data_format.stride] : null;
    }

    bool store_sample(T)(T v, SysTime t = getSysTime(), Subscriber who = null)
    {
        static if (is(T == String))
            return write_text_sample(v[], t, who, v);
        else static if (is(T : const(char)[]))
            return write_text_sample(v, t, who);
        else
        {
            debug assert(scalar_type!T == data_format.type);
            debug assert(data_format.count == 1, "a single typed value must describe one record");
            Scalar s = Scalar.of(v);
            return store_record(s.raw[0 .. data_format.stride], t, who);
        }
    }

    // untyped path for callers holding a record in a runtime-known DataFormat
    bool store_scalar(ref const Scalar s, SysTime t = getSysTime(), Subscriber who = null)
    {
        debug assert(data_format.is_scalar);
        if (held_repeat(s.raw == _latest.raw, t))
            return true;
        SysTime[1] time = t;
        SampleUpdate update = SampleUpdate(&this, s.raw[0 .. data_format.stride], time[], null, who);
        return commit_update(update, false) != 0;
    }

    bool store_record(const(void)[] record, SysTime t = getSysTime(), Subscriber who = null)
    {
        debug assert(record.length == data_format.stride);
        SysTime[1] time = t;
        return store_changes(record, time[], who);
    }

    size_t store_samples(T, TB)(const(T)[] samples, const(TB)[] times, Subscriber who = null)
        if (is(immutable TB == immutable SysTime) || is(immutable TB == immutable ulong))
    {
        static if (is(T == String) || is(T : const(char)[]))
        {
            static assert(is(immutable TB == immutable SysTime), "text samples cannot use device ticks");
            debug assert(samples.length == times.length);
            foreach (i, ref sample; samples)
                if (!write_text_sample(sample[], times[i], who))
                    return i;
            return samples.length;
        }
        else
        {
            check_sample_type!T(samples.length, times.length);
            return store_records((cast(const(void)*)samples.ptr)[0 .. samples.length * T.sizeof], times, who);
        }
    }

    // write_samples for untyped records, under the same contract
    size_t store_records(TB)(const(void)[] records, const(TB)[] times, Subscriber who = null)
        if (is(immutable TB == immutable SysTime) || is(immutable TB == immutable ulong))
    {
        enum wall = is(immutable TB == immutable SysTime);
        static if (wall)
        {
            debug assert(!data_format.regular);
        }
        else
        {
            debug assert(data_format.uses_device_ticks);
        }
        if (times.length == 0)
            return 0;
        debug assert(records.length == times.length * data_format.stride);
        static if (wall)
            SampleUpdate update = SampleUpdate(&this, records, times, null, who);
        else
            SampleUpdate update = SampleUpdate(&this, records, null, times, who);
        return commit_update(update, true);
    }

    // TODO: rethink regular writes: data might follow the last record, or a gap may need synthesising.

    void subscribe(Subscriber callback)
    {
        for (Subscription* s = _subs; s; s = s.next)
            if (s.callback == callback)
                return;
        Subscription* n = alloc!Subscription();
        n.callback = callback;
        n.next = _subs;
        _subs = n;
    }

    // a write enlists in the dirty sweep while any sync peer has the element armed, and its
    // first real change creates a store for them if the element has none
    package(manager) uint sync_peers() const pure
        => _sync_peers;

    package(manager) void sync_arm()
    {
        assert(_sync_peers < ubyte.max, "too many sync peers on one element");
        ++_sync_peers;
    }

    package(manager) void sync_disarm()
    {
        debug assert(_sync_peers, "unbalanced sync_disarm");
        --_sync_peers;
    }

    // whether the value stopped holding before record index (at head: whether the tail ended), and when
    package(manager) bool gap_before(ulong index, out SysTime start)
    {
        if (!_history || !index)
            return false;
        Bucket* b = _history.find_by_index(index - 1);
        if (!b || !b.ended || index != b.first_index + b.count)
            return false;
        start = b.last_time;
        return true;
    }


    void unsubscribe(Subscriber callback)
    {
        Subscription** p = &_subs;
        while (*p)
        {
            if ((*p).callback == callback)
            {
                Subscription* dead = *p;
                *p = dead.next;
                if (g_delivery && g_delivery.next == dead)
                    g_delivery.next = dead.next;
                free(dead);
                return;
            }
            p = &(*p).next;
        }
    }

    SeriesStore* ensure_history()
    {
        if (!_history)
        {
            _history = alloc!SeriesStore();
            g_historical_elements ~= &this;

            // a held register value becomes record 0; a text or wide register releases once the
            // store holds it, while a scalar register stays the read path. An event is not state,
            // so an event register is released, never recorded.
            if (format.valid && has_value)
            {
                SysTime[1] held_time = _last_update;
                if (data_format.kind != SeriesKind.held)
                    release_register();
                else if (data_format.is_text)
                    append_text(text_register()[], unix_time_ns(_last_update) / 1000);
                else if (data_format.is_wide)
                {
                    if (wide_register())
                        append(wide_register()[0 .. data_format.stride], held_time[]);
                }
                else
                    append(_latest.raw[0 .. data_format.stride], held_time[]);
            }
        }
        return _history;
    }

    void retention(uint min_records, uint max_records = 0)
    {
        SeriesStore* h = ensure_history();
        h.min_records = min_records;
        h.max_records = max_records;
    }

    void retention(Duration min_age, Duration max_age = Duration())
    {
        SeriesStore* h = ensure_history();
        h.min_age = cast(ulong)min_age.as!"usecs";
        h.max_age = cast(ulong)max_age.as!"usecs";
    }

    // cursor-less block read of retained records; count 0 at/after head
    RecordBlock read_records(ulong from_index, uint max_records)
    {
        if (!_history)
        {
            RecordBlock r;
            r.format = format;
            return r;
        }
        return _history.read(format, from_index, max_records);
    }

    // Where a reader of t onwards starts, though times may step back: at the first record at or after t. A held series
    // instead answers the record before it, unless that one is at t: then the last of the run at t, the value that held.
    // ulong.max = nothing retained
    ulong index_for_time(SysTime t)
    {
        if (!_history || !_history.buckets.length)
            return ulong.max;
        ulong at = _history.head;
        foreach (b; _history.buckets[])
        {
            if (b.last_time >= t)
            {
                at = b.first_index;
                break;
            }
        }
        bool held = data_format.kind != SeriesKind.point;
        bool reached;
        Cursor c = open_series_cursor(at);
        scan: for (RecordBlock blk = c.next(256); blk.count; blk = c.next(256))
        {
            at = blk.first_index;
            foreach (i; 0 .. blk.count)
            {
                SysTime time = blk.time(i);
                if (time < t ? reached : time > t || !held)
                    break scan;
                reached = time == t;
                ++at;
            }
        }
        close_series_cursor(c);
        return held && at > _history.first_index ? at - 1 : at;
    }

    Cursor open_series_cursor(ulong from_index = ulong.max, bool pin = false)
    {
        SeriesStore* s = ensure_history();
        ulong position = from_index > s.head ? s.head : from_index;
        return Cursor(&this, position, s.open_cursor(position, pin));
    }

    void close_series_cursor(ref Cursor c)
    {
        if (_history)
        {
            _history.release_cursor(c.id);
            _history.drop_loose_raws();
        }
        c.element = null;
    }

    bool has_history() const pure
        => _history !is null;

    ulong record_count() const pure
        => _history ? _history.head : 0;

    uint bucket_count() const pure
        => _history ? cast(uint)_history.buckets.length : 0;

    void teardown()
    {
        // deferred machinery holds raw Element pointers; a dying element must vanish from both
        if (_status & Flags.dirty_listed)
        {
            g_dirty_elements.removeFirstSwapLast(&this);
            _status &= ~Flags.dirty_listed;
        }
        foreach (ref update; g_pending_updates[])
            if (update.element is &this)
                update.element = null;
        if (g_delivery)
        {
            if (g_delivery.immediate && g_delivery.immediate.element is &this)
                g_delivery.immediate.element = null;
            foreach (ref update; g_delivery.observers)
                if (update.element is &this)
                    update.element = null;
        }

        release_register();
        if (_history)
        {
            g_historical_elements.removeFirstSwapLast(&this);
            foreach (b; _history.buckets)
                _history.free_bucket(b);
            destroy!false(*_history);
            free((cast(void*)_history)[0 .. SeriesStore.sizeof]);
            _history = null;
        }
        if (has_property_owner)
            _parent = null;
        while (_subs)
        {
            Subscription* dead = _subs;
            _subs = dead.next;
            free((cast(void*)dead)[0 .. Subscription.sizeof]);
        }
    }

package:
    void attach_binding(ubyte index, Access binding_access)
    {
        assert(index < max_bindings && binding_access <= Access.max);
        foreach (ref binding; _bindings)
        {
            if (binding < binding_destroyed && binding_index(binding) == index)
            {
                binding |= cast(ubyte)(binding_access << binding_access_shift);
                access = cast(Access)(access | binding_access);
                return;
            }
        }
        foreach (ref binding; _bindings)
        {
            if (binding >= binding_destroyed)
            {
                binding = binding_entry(index, binding_access);
                access = cast(Access)(access | binding_access);
                return;
            }
        }
        assert(false, "element has too many bindings");
    }

    void detach_binding(ubyte index)
    {
        bool detached;
        foreach (ref binding; _bindings)
            if (binding < binding_destroyed && binding_index(binding) == index)
            {
                binding = binding_destroyed;
                detached = true;
            }
        if (!detached)
            return;
        refresh_access();
    }

    void set_binding_access(ubyte index, Access value)
    {
        foreach (ref binding; _bindings)
            if (binding < binding_destroyed && binding_index(binding) == index)
            {
                binding = binding_entry(index, value);
                refresh_access();
                return;
            }
    }

    void refresh_access()
    {
        Access combined;
        foreach (binding; _bindings)
        {
            if (binding == binding_end)
                break;
            if (binding < binding_destroyed)
                combined = cast(Access)(combined | binding_access(binding));
        }
        access = combined;
    }

    static ubyte binding_entry(ubyte index, Access access) pure
        => cast(ubyte)(index | (access << binding_access_shift));

    static ubyte binding_index(ubyte binding) pure
        => binding & binding_index_mask;

    static Access binding_access(ubyte binding) pure
        => cast(Access)((binding >> binding_access_shift) & Access.max);

    const(ubyte)[] binding_entries() const pure
        => _bindings[];

    void initialize_bindings()
    {
        _bindings[] = binding_end;
    }

package(manager):
    void bind_property_owner(BaseObject owner)
    {
        debug assert(owner && (cast(size_t)cast(void*)owner & 1) == 0 && !_parent && !_subs);
        _parent = cast(void*)(cast(size_t)cast(void*)owner | 1);
    }

private:
    // Component elements and property elements have mutually exclusive parents.
    // A tagged parent is the BaseObject whose change handler precedes all subscribers.
    void* _parent;

    bool has_property_owner() const pure
        => (cast(size_t)_parent & 1) != 0;

    bool has_subscribers() const pure
        => _subs !is null || has_property_owner;

    String _id;
    enum Flags : ubyte
    {
        unset        = 1 << 5,  // no value: never had one if _last_update is unset, else unknown since then
        dirty_listed = 1 << 6,
        unrecorded   = 1 << 7,  // history could not record the latest value: a scalar register holds it, or with unset it is lost
    }

    ubyte[max_bindings] _bindings;

    // DMD drops bitfield compound assignments, so pack these into Element's alignment hole.
    ubyte _status = Flags.unset;
    ubyte _sync_peers;
    ushort _format;

    Scalar _latest;
    SysTime _last_update;
    Subscription* _subs;
    SeriesStore* _history;

    enum min_bucket_bytes = 32;
    version (Tiny) enum sync_store_max_records = 128; else enum sync_store_max_records = 1024;
    enum bucket_capacity = 256; // TODO: scale with rate (target a time span, not a record count)
    enum text_bucket_capacity = 64;     // text series are low-rate; keep resident buckets small
    // u16 record offsets cap the bucket heap at 64k; a small target cannot serve that much contiguous
    version (Tiny) enum text_heap_limit = 0x2000; else enum text_heap_limit = 0x1_0000;

    const(char)[] try_write_scalar(Scalar value, ValueType expected, uint user_type_id, SysTime t, Subscriber who)
    {
        const(DataFormat)* f = data_format;
        if (!f.is_scalar || f.type != expected || (expected == ValueType.user && f.user_type.type_id != user_type_id))
            return "incompatible value";
        if (const(char)[] error = f.constraint ? f.constraint.check(value, *f) : null)
            return error;
        store_record(value.raw[0 .. f.stride], t, who);
        return null;
    }

    // returns as write_sample does; a value the element cannot hold sets `error`, and trying it again would not help
    pragma(inline, false)
    bool update_typed_series(ref const Variant v, SysTime timestamp, Subscriber who, out const(char)[] error)
    {
        Scalar s;
        const(void)[] record;
        error = unbox_record(v, *data_format, s, record);
        if (error)
            return true;
        if (data_format.is_text)
            return store_sample(cast(const(char)[])record, timestamp, who);
        return store_record(record, timestamp, who);
    }

    // Boxed values only serve subscriber payloads; unwatched elements never box.
    void prepare_before(ref SampleUpdate update)
    {
        if (!has_subscribers)
            return;
        update.previous = record_value();
        update.previous_timestamp = last_update;
    }

    void prepare_after(ref SampleUpdate update)
    {
        SysTime t = record_update;
        if (t > last_update)
            last_update = t;
        update.timestamp = t;
        if (!has_subscribers)
            return;
        update.value = record_value();
        update.value_ready = true;
    }

    void check_sample_type(T)(size_t value_count, size_t record_count) const
    {
        static assert(is(typeof(value_type_of!T)));
        debug assert(value_type_of!T == data_format.type);
        debug assert(data_format.count != 0, "dynamic records need type-specific sample handling");
        debug assert(value_count * T.sizeof == record_count * data_format.stride);
    }

    // held series: an equal observation only advances the timestamps
    bool held_repeat(bool equal, SysTime t)
    {
        if (data_format.kind != SeriesKind.held || !has_value || !equal || (_status & Flags.unrecorded))
            return false;
        if (t > _last_update)
            _last_update = t;
        if (t > last_update)
            last_update = t;
        return true;
    }

    bool is_latest(const(void)[] record) const pure
    {
        const(void)[] latest = data_format.is_scalar ? _latest.raw[0 .. record.length] : tail_record();
        return cast(const(ubyte)[])latest == cast(const(ubyte)[])record;
    }

    // records after the first are changes already; false when an allocation kept some out of history
    bool store_changes(const(void)[] records, const(SysTime)[] times, Subscriber who)
    {
        size_t stride = data_format.stride;
        if (held_repeat(is_latest(records[0 .. stride]), times[0]))
        {
            records = records[stride .. $];
            times = times[1 .. $];
            if (times.empty)
                return true;
        }
        // when history cuts them short the rest is offered again, so a scalar still ends at the newest value
        size_t stored;
        do
        {
            SampleUpdate update = SampleUpdate(&this, records, times, null, who);
            stored = commit_update(update, times.length > 1);
            records = records[stored * stride .. $];
            times = times[stored .. $];
        }
        while (stored && !times.empty);
        return times.empty;
    }

    size_t commit_update(ref SampleUpdate update, bool batch)
    {
        debug assert(update.element is &this);
        debug assert(update.count != 0);
        debug assert(data_format.is_scalar || data_format.is_wide, "managed records require typed sample handling");
        prepare_before(update);
        size_t stored = apply(update);
        if (!stored && data_format.is_wide)    // the store holds the only copy of a wide value
            return 0;
        prepare_after(update);
        submit(update, batch);
        return stored;
    }

    // cuts the update to the records history took
    size_t apply(ref SampleUpdate update)
    {
        if (!_history && _sync_peers)
            create_sync_store();

        size_t stored = update.times.length ? append(update.records, update.times) : append(update.records, update.ticks);
        if (stored < update.count)
        {
            writeWarning("series records dropped (allocation failed): element '", id, "'");
            if (stored)
            {
                update.records = update.records[0 .. stored * data_format.stride];
                if (update.times.length)
                    update.times = update.times[0 .. stored];
                else
                    update.ticks = update.ticks[0 .. stored];
            }
            else if (data_format.is_wide)
                return 0;
            else
            {
                _status |= Flags.unrecorded;
                mark_dirty();
            }
        }

        const(ubyte)[] newest = (cast(const(ubyte)[])update.records)[$ - data_format.stride .. $];
        if (data_format.is_scalar)
        {
            _latest.u = 0;
            _latest.raw[0 .. data_format.stride] = newest;
        }
        else if (!_history)
        {
            // no history: the newest record overwrites the register buffer in place, so a value
            // rewritten forever (a display buffer, a key) neither appends nor reallocates
            set_wide_register(newest);
        }
        _status &= ~Flags.unset;
        _last_update = update.times.length ? update.times[$-1] : data_format.clock.to_wall(update.ticks[$-1]);
        return stored;
    }

    // `handle` is the caller's String when it has one: with no store the register keeps it
    // rather than copying, which is what makes a profile literal cost nothing at all
    // returns as write_sample does: a text too large for any bucket is refused for good, so true
    bool write_text_sample(const(char)[] v, SysTime t, Subscriber who, String handle = String())
    {
        debug assert(data_format.is_text);
        if (v.length > MaxStringLen || heap_entry_bytes(v.length) > text_heap_limit)
        {
            writeWarning("text sample refused (exceeds the bucket heap): element '", id, "'");
            return true;
        }
        if (held_repeat(text_value() == v, t))
            return true;
        Variant previous;
        if (has_subscribers)
            previous = record_value();
        SysTime previous_timestamp = last_update;

        if (!_history && _sync_peers)
            create_sync_store();
        if (_history)
        {
            if (!append_text(v, unix_time_ns(t) / 1000))
            {
                writeWarning("text sample dropped (allocation failed): element '", id, "'");
                return false;
            }
        }
        else
        {
            set_text_register(handle ? handle.move : v.make_string());
            mark_dirty();
        }
        _status &= ~(Flags.unset | Flags.unrecorded);
        _last_update = t;

        SampleUpdate update;
        update.element = &this;
        update.who = who;
        update.previous = previous.move;
        update.previous_timestamp = previous_timestamp;
        prepare_after(update);
        submit(update, false);
        return true;
    }

    // A non-scalar element with no store keeps its latest value in the record register instead:
    // text as an owned String handle, wide as one stride-sized buffer. The register and the store
    // are never both live, so there is one value and one write path at any moment.
    ref inout(String) text_register() inout pure
        => *cast(inout(String)*)_latest.raw.ptr;

    void set_text_register(String v)
    {
        String* p = &text_register();
        *p = null;
        moveEmplace(v, *p);
    }

    ref inout(void)* wide_register() inout pure
        => *cast(inout(void)**)_latest.raw.ptr;

    void set_wide_register(const(void)[] record)
    {
        void** p = cast(void**)_latest.raw.ptr;
        if (!*p)
            *p = alloc(record.length, MemFlags.slow).ptr;      // stride is fixed per format; allocated once
        (cast(ubyte*)*p)[0 .. record.length] = cast(const(ubyte)[])record;
    }

    void release_register()
    {
        if (!format.valid)
            return;
        if (data_format.is_text)
            text_register() = null;
        else if (data_format.is_wide)
        {
            if (void* held = wide_register())
                free(held[0 .. data_format.stride]);
            wide_register() = null;
        }
    }

    bool append_text(const(char)[] v, ulong tick)
    {
        SeriesStore* h = _history;
        Bucket* tail = h.buckets.length ? h.buckets[$-1] : null;

        bool format_changed = tail && tail.format != format;
        bool roll = !tail || tail.ended || format_changed || (tail.count && tick - tail.first_tick > uint.max);
        uint entry = uint.max;
        if (!roll)
        {
            entry = find_heap_entry(*tail, v);
            if (entry == uint.max && tail.heap_used + heap_entry_bytes(v.length) > text_heap_limit)
                roll = true;
        }
        if (!roll && tail.count == tail.capacity)
            roll = tail.sealed || tail.count >= text_bucket_capacity || !grow_bucket(tail, tail.count + 1, text_bucket_capacity);
        if (roll)
            entry = uint.max;

        Bucket* b = roll ? alloc_bucket(start_capacity(1, tail && tail.count >= text_bucket_capacity, text_bucket_capacity)) : tail;
        if (!b)
            return false;
        if (entry == uint.max)
            entry = add_heap_entry(*b, v);
        if (entry == uint.max || (roll && !publish_bucket(b, tail, tick, format_changed)))
        {
            if (roll)
                h.free_bucket(b);
            return false;
        }

        if (b.count == 0)
            b.first_tick = tick;
        (cast(ushort*)b.samples)[b.count] = cast(ushort)entry;
        b.offsets[b.count] = cast(uint)(tick - b.first_tick);
        ++b.count;
        b.end_at(tick);

        ++h.head;
        if (text_register().length)
            release_register();
        evict_over_budget();
        mark_dirty();
        return true;
    }

    // the bucket heap: 2-aligned len-prefixed values, content-matched so repeated values
    // share one entry; the record plane stays fixed-stride u16 offsets
    static uint find_heap_entry(ref const Bucket b, const(void)[] v) pure
    {
        uint pos = 0;
        while (pos < b.heap_used)
        {
            const(void)[] e = heap_view(b.heap, pos);
            if (e == v)
                return pos;
            pos += heap_entry_bytes(e.length);
        }
        return uint.max;
    }

    static uint add_heap_entry(ref Bucket b, const(void)[] v)
    {
        uint need = heap_entry_bytes(v.length);
        if (b.heap_used + need > b.heap_capacity)
        {
            uint cap = b.heap_capacity ? b.heap_capacity : 64;
            while (cap < b.heap_used + need)
                cap *= 2;
            version (unittest)
            {
                if (g_fail_heap_grow)
                    return uint.max;
            }
            void* grown = b.heap ? realloc(b.heap[0 .. b.heap_capacity], cap, 2, MemFlags.slow).ptr : alloc(cap, 2, MemFlags.slow).ptr;
            if (!grown)
                return uint.max;
            b.heap = grown;
            b.heap_capacity = cap;
        }
        ushort* p = cast(ushort*)(cast(ubyte*)b.heap + b.heap_used);
        *p = cast(ushort)v.length;
        (cast(ubyte*)(p + 1))[0 .. v.length] = cast(const(ubyte)[])v[];
        if (v.length & 1)
            (cast(ubyte*)(p + 1))[v.length] = 0;
        uint offset = b.heap_used;
        b.heap_used += need;
        return offset;
    }

    // TB selects the timebase: SysTime wall timestamps, or ulong ticks in the format's clock domain;
    // returns how many records landed, always a prefix
    size_t append(TB)(const(void)[] samples, const(TB)[] times)
        if (is(immutable TB == immutable SysTime) || is(immutable TB == immutable ulong))
    {
        import urt.mem : alloca;

        enum wall = is(immutable TB == immutable SysTime);
        enum max_block = 512;
        size_t limit = times.length < max_block ? times.length : max_block;
        uint[] ts = (cast(uint*)alloca(limit * uint.sizeof))[0 .. limit];

        static ulong tick(TB t)
        {
            static if (wall)
                return unix_time_ns(t) / 1000;
            else
                return t;
        }

        // a block ends where a time precedes its first or outruns the uint offsets
        size_t stride = data_format.stride;
        size_t stored;
        while (stored < times.length)
        {
            const(TB)[] rest = times[stored .. $];
            ulong t0 = tick(rest[0]);
            uint span;
            ts[0] = 0;
            size_t n = 1;
            for (; n < rest.length && n < max_block; ++n)
            {
                ulong offset = tick(rest[n]) - t0;
                if (offset > uint.max)
                    break;
                ts[n] = cast(uint)offset;
                if (ts[n] > span)
                    span = ts[n];
            }
            if (!append_block(samples[stored * stride .. (stored + n) * stride], t0, span, ts[0 .. n]))
                break;
            stored += n;
        }
        return stored;
    }

    // t0 is the block's base and earliest tick, ts the offsets from it, span the largest of them; empty ts = regular series,
    // where the record index is the offset
    bool append_block(const(void)[] samples, ulong t0, uint span, const(uint)[] ts)
    {
        ubyte stride = data_format.stride;
        uint n = cast(uint)(samples.length / stride);
        assert(ts.length == 0 || ts.length == n, "times array must match sample count");

        if (_history)
        {
            Bucket* b = writable_bucket(n, t0, t0 + span);
            if (!b)
                return false;
            (cast(ubyte*)b.samples)[b.count*stride .. (b.count + n)*stride] = cast(const(ubyte)[])samples[];
            if (b.count == 0)
                b.first_tick = t0;
            if (b.offsets)
            {
                uint base = cast(uint)(t0 - b.first_tick);
                foreach (i; 0 .. n)
                    b.offsets[b.count + i] = base + (ts.length ? ts[i] : i);
            }
            b.count += n;
            b.end_at(t0 + span);

            _history.head += n;
            if (data_format.is_wide && wide_register())
                release_register();
            evict_over_budget();
        }
        _status &= ~Flags.unrecorded;

        mark_dirty();
        return true;

        // TODO: reactor-thread producers must defer observer dispatch and dirty marking to the main loop
    }

    Bucket* writable_bucket(uint n, ulong next_tick, ulong max_tick)
    {
        Bucket* tail = _history.buckets.length ? _history.buckets[$-1] : null;
        // roll when the new block's offset from this bucket's base would exceed the uint offset field:
        // a slow stream spanning >~71 min at 1 MHz, or a base discontinuity that would underflow it
        bool overflow = tail && tail.offsets && tail.count && (next_tick < tail.first_tick || max_tick - tail.first_tick > uint.max);
        bool format_changed = tail && tail.format != format;
        if (tail && !(tail.ended || overflow || format_changed))
        {
            if (tail.count + n <= tail.capacity)
                return tail;
            if (!tail.sealed && tail.count + n <= bucket_capacity && grow_bucket(tail, tail.count + n, bucket_capacity))
                return tail;
        }
        Bucket* b = alloc_bucket(start_capacity(n, tail && tail.count >= bucket_capacity, bucket_capacity));
        if (b && !publish_bucket(b, tail, next_tick, format_changed))
        {
            _history.free_bucket(b);
            b = null;
        }
        return b;
    }

    // every bucket behind the tail is sealed, so the new one must be ready before the tail
    // retires; on false the tail is untouched and the caller still owns b. A tail that did not
    // end holds its final value until the new bucket's first record.
    bool publish_bucket(Bucket* b, Bucket* tail, ulong next_tick, bool format_changed)
    {
        if (tail)
        {
            bool continues = tail.count && !tail.ended;
            if (!retire_tail(tail))
                return false;
            if (continues)
                _history.end_bucket(tail, next_tick, false);
            if (format_changed)
                fire_format_change();
        }
        b.first_index = _history.head;
        _history.buckets ~= b;
        return true;
    }

    // roll the tail out of the write path: a non-empty tail seals, an empty one is recycled
    // so sealed buckets always carry records
    bool retire_tail(Bucket* b)
    {
        debug assert(_history.buckets.length && _history.buckets[$-1] is b);
        if (b.count || b.sealed)
            return _history.seal(b);
        _history.free_bucket(b);
        _history.buckets.popBack();
        return true;
    }

    void fire_format_change()
    {
        SampleUpdate update;
        update.element = &this;
        update.event = SeriesEvent.format_change;
        update.timestamp = _last_update;
        submit(update, false);
    }

    // Retention splits by residency: a flushed bucket's eviction drops its bytes and keeps
    // the descriptor (recoverable through the container), so the policy governs what stays
    // decoded in RAM. Where there is no backing copy, eviction destroys, exactly as before;
    // under a container, unflushed sealed buckets are held for the recorder.
    void evict_over_budget()
    {
        SeriesStore* h = _history;
        if (!h.min_records && !h.min_age && !h.max_records && !h.max_age)
            return;
        ulong to_ticks(ulong usecs)
            => data_format.clock ? usecs * data_format.clock.nominal_rate / 1_000_000 : usecs;
        ulong min_age_ticks = h.min_age ? to_ticks(h.min_age) : 0;
        ulong max_age_ticks = h.max_age ? to_ticks(h.max_age) : 0;
        ulong floor = h.pin_floor;
        for (size_t i = 0; i + 1 < h.buckets.length; )
        {
            Bucket* front = h.buckets[i];
            bool flushed = front.file_offset != 0;
            if (flushed && !front.resident)
            {
                ++i;
                continue;
            }
            if (!front.sealed)
                break;
            ulong newest = h.buckets[$-1].last_tick;
            bool forced = (h.max_records && h.head - front.first_index > h.max_records)
                       || (max_age_ticks && newest - front.last_tick > max_age_ticks);
            if (!forced)
            {
                // with no floor a bucket goes once every pin is past the record after it, keeping a pin's unsent gap
                if (!h.min_records && !h.min_age && (floor == ulong.max || front.first_index + front.count >= floor))
                    break;
                if (!flushed && front.first_index + front.count >= floor)
                    break;
                if (h.min_records && h.head - front.first_index - front.count < h.min_records)
                    break;
                if (min_age_ticks && newest - front.last_tick <= min_age_ticks)
                    break;
            }
            if (flushed)
            {
                if (front.refs)
                {
                    ++i;    // borrowed; the release drops it
                    continue;
                }
                if (front.packed)
                {
                    free(front.packed[0 .. front.packed_bytes]);
                    front.packed = null;
                }
                h.drop_raw(front);
                ++i;
            }
            else if (h.container)
                break;      // the only copy; the recorder flushes it shortly
            else
            {
                h.free_bucket(front);
                h.buckets.remove(i);
            }
        }
    }

    bool reclaim_oldest_history_bucket()
    {
        if (!_history || _history.buckets.length < 2)
            return false;
        Bucket* front = _history.buckets[0];
        if (!front.sealed || front.refs)
            return false;
        _history.free_bucket(front);
        _history.buckets.remove(0);
        return true;
    }

    bool can_reclaim_oldest_history_bucket() const pure
        => _history && _history.buckets.length >= 2
            && _history.buckets[0].sealed && !_history.buckets[0].refs;

    Bucket* alloc_bucket(uint capacity)
    {
        version (unittest)
        {
            if (g_fail_bucket_alloc)
                return null;
        }
        Bucket* b = cast(Bucket*)alloc(Bucket.sizeof).ptr;
        if (!b)
            return null;
        *b = Bucket.init;
        b.format = format;
        b.capacity = capacity;
        b.samples = alloc(capacity * data_format.stride, MemFlags.slow).ptr;
        if (!data_format.regular)
            b.offsets = cast(uint*)alloc(capacity * uint.sizeof, MemFlags.slow).ptr;
        if (b.samples && (b.offsets || data_format.regular))
            return b;
        // not free_bucket: its drop_raw treats a null samples plane as already dropped
        if (b.samples)
            free(b.samples[0 .. capacity * data_format.stride]);
        if (b.offsets)
            free((cast(void*)b.offsets)[0 .. capacity * uint.sizeof]);
        free((cast(void*)b)[0 .. Bucket.sizeof]);
        return null;
    }

    void create_sync_store()
    {
        ensure_history().max_records = sync_store_max_records;
    }

    uint start_capacity(uint n, bool follows_full, uint limit) const
    {
        uint cap = follows_full ? limit : min_bucket_bytes / data_format.stride;
        if (cap < n)
            cap = n;
        return cap ? cap : 1;
    }

    bool grow_bucket(Bucket* b, uint need, uint limit)
    {
        uint cap = b.capacity * 2;
        if (cap < need)
            cap = need;
        if (cap > limit)
            cap = limit;
        uint stride = data_format.stride;
        void* samples = alloc(cap * stride, MemFlags.slow).ptr;
        if (!samples)
            return false;
        uint* offsets = null;
        if (b.offsets)
        {
            offsets = cast(uint*)alloc(cap * uint.sizeof, MemFlags.slow).ptr;
            if (!offsets)
            {
                free(samples[0 .. cap * stride]);
                return false;
            }
            offsets[0 .. b.count] = b.offsets[0 .. b.count];
            free((cast(void*)b.offsets)[0 .. b.capacity * uint.sizeof]);
        }
        (cast(ubyte*)samples)[0 .. b.count * stride] = (cast(const(ubyte)*)b.samples)[0 .. b.count * stride];
        free(b.samples[0 .. b.capacity * stride]);
        b.samples = samples;
        b.offsets = offsets;
        b.capacity = cap;
        return true;
    }

    void mark_dirty()
    {
        if (!(_history && _history.cursors.length) && !_sync_peers)
            return;
        if (!(_status & Flags.dirty_listed))
        {
            g_dirty_elements ~= &this;
            _status |= Flags.dirty_listed;
        }
    }
}

// v as the record f describes, or a text's characters; it borrows v, or s for a scalar. Null = accepted
pragma(inline, false)
private const(char)[] unbox_record(ref const Variant v, ref const DataFormat f, ref Scalar s, out const(void)[] record)
{
    if (f.is_scalar)
    {
        const(char)[] error = unbox_scalar_checked(v, f, s);
        record = s.raw[0 .. f.stride];
        return error;
    }
    if (f.is_text && v.isString)
        record = v.asString;
    else if (f.is_wide && v.isBuffer && v.asBuffer.length == f.stride)
        record = v.asBuffer;
    else
        return "incompatible value";
    return null;
}

bool sample_to_double(ref const Variant v, out double value)
{
    if (v.isBool)
        value = v.asBool ? 1 : 0;
    else if (v.isQuantity)
        value = v.asQuantity!double().normalise().value;
    else if (v.isNumber)
        value = v.asDouble;
    else
        return false;
    return value == value; // reject NaN
}

// a value of sample_to_double's scale back in f's own unit, as a quantity element's sample carries it
Variant sample_from_double(ref const DataFormat f, double value)
{
    if (f.desc != DataFormat.Desc.quantity)
        return Variant(value);
    return Variant(Quantity!double(value, ScaledUnit(f.unit.unit)).adjust_scale(f.unit));
}

unittest
{
    import urt.si.unit : Ampere, Celsius;

    static immutable DataFormat milliamps = DataFormat(ValueType.f64, SeriesKind.held, ScaledUnit(Ampere, -3));
    static immutable DataFormat celsius = DataFormat(ValueType.f64, SeriesKind.held, Celsius);
    double si;
    Variant current = Variant(Quantity!double(1000, ScaledUnit(Ampere, -3)));
    assert(sample_to_double(current, si) && si == 1);
    Variant back = sample_from_double(milliamps, si);
    assert(back.isQuantity && back.asQuantity!double().unit == ScaledUnit(Ampere, -3) && back.asQuantity!double().value == 1000);
    Variant warm = Variant(Quantity!double(20, Celsius));
    assert(sample_to_double(warm, si) && si > 293 && si < 294);
    double c = sample_from_double(celsius, si).asQuantity!double().value;
    assert(c > 19.999999 && c < 20.000001);
}

Element* alloc_element()
{
    Element* element = alloc!Element();
    element.initialize_bindings();
    return element;
}


package:

__gshared Array!(Element*) g_dirty_elements;

ReclaimResult reclaim_element_history(size_t)
{
    foreach (e; g_historical_elements[])
    {
        if (!e.reclaim_oldest_history_bucket())
            continue;
        foreach (remaining; g_historical_elements[])
            if (remaining.can_reclaim_oldest_history_bucket())
                return ReclaimResult.more;
        return ReclaimResult.exhausted;
    }
    return ReclaimResult.exhausted;
}

void signal_element_lifecycle(Element* e, ElementLifecycleEvent event)
{
    foreach (h; _on_element_lifecycle[])
        h(e, event);
}



private:

__gshared Array!ElementLifecycleHandler _on_element_lifecycle;
__gshared Array!(Element*) g_historical_elements;
__gshared uint g_commit_depth;
__gshared Array!SampleUpdate g_pending_updates;
__gshared RecordStage.Held* g_lent;         // published stages, borrowed by pending updates until they deliver
__gshared Delivery* g_delivery;

struct Delivery
{
    SampleUpdate* immediate;
    SampleUpdate[] observers;
    Subscription* next;
}

// batch updates keep their record/time slices (borrowed until the scope closes); single
// updates reference write-path temporaries, so deferred they travel as their boxed value
void submit(ref SampleUpdate update, bool batch)
{
    if (!update.element.has_subscribers)
        return;
    if (g_commit_depth)
    {
        if (!batch)
        {
            update.records = null;
            update.times = null;
            update.ticks = null;
        }
        g_pending_updates ~= update;
        return;
    }
    flush_pending(&update);
}

void flush_pending(SampleUpdate* immediate = null)
{
    Delivery frame = Delivery(immediate);
    g_delivery = &frame;
    ++g_commit_depth;
    while (frame.immediate || !g_pending_updates.empty)
    {
        if (frame.immediate)
            notify_owner(*frame.immediate);

        // Owners can append writes and reallocate the queue. Keep their callback
        // argument stable and drain those writes before exposing the frame.
        for (size_t i = 0; i < g_pending_updates.length; ++i)
        {
            Element* e = g_pending_updates[i].element;
            if (e && e.has_property_owner)
            {
                SampleUpdate update = g_pending_updates[i];
                notify_owner(update);
            }
        }

        Array!SampleUpdate ready = g_pending_updates.move;
        frame.observers = ready[];
        if (frame.immediate && frame.immediate.element)
            notify_observers(*frame.immediate, frame);
        frame.immediate = null;
        foreach (ref update; frame.observers)
            if (update.element)
                notify_observers(update, frame);
        frame.observers = null;
    }
    --g_commit_depth;
    g_delivery = null;
    while (RecordStage.Held* held = g_lent)
    {
        g_lent = held.next;
        free(held);
    }
}

void notify_owner(ref SampleUpdate update)
{
    Element* e = update.element;
    if (e.has_property_owner)
    {
        BaseObject owner = cast(BaseObject)cast(void*)(cast(size_t)e._parent & ~size_t(1));
        if (update.who != &owner.prop_element_changed)
            owner.prop_element_changed(update);
    }
}

void notify_observers(ref SampleUpdate update, ref Delivery frame)
{
    for (Subscription* s = update.element._subs; s && update.element; s = frame.next)
    {
        // unsubscribe can advance this cursor while the callback is running.
        frame.next = s.next;
        if (s.callback != update.who)
            s.callback(update);
    }
    frame.next = null;
}

unittest
{
    import urt.time : from_unix_time_ns;

    // Element observations always feed their typed series.
    static immutable DataFormat bool_held = DataFormat(ValueType.bool_, SeriesKind.held);
    Element n;
    n.format = register_format(bool_held);
    n.ensure_history();
    bool[2] lv = [true, false];
    SysTime[2] tm = [from_unix_time_ns(1_000_000_000), from_unix_time_ns(2_000_000_000)];
    n.write_samples(lv[], tm[]);
    assert(n.record_count == 2);
    assert(n.value.isBool && !n.value.asBool);
    assert(n.last_update == from_unix_time_ns(2_000_000_000));

    // a boxed write to an Element with a typed series lands in the series too
    n.value(Variant(true), from_unix_time_ns(3_000_000_000));
    assert(n.record_count == 3);
    assert(n.latest_record.b);
    assert(n.value.asBool);

    // quantity writes to a typed series use the format's unit scale (the
    // profile-binding write format: sample_value produces unit-carrying Variants)
    import urt.si.quantity : Quantity;
    import urt.si.unit : Volt;
    static immutable DataFormat volts_held = DataFormat(ValueType.f64, SeriesKind.held, ScaledUnit(Volt));
    Element q;
    q.format = register_format(volts_held);
    q.value(Variant(Quantity!double(23.05, ScaledUnit(Volt))), from_unix_time_ns(1_000_000_000));
    assert(q.latest_record.f64_ == 23.05);
    assert(q.value.isQuantity);

    static immutable DataFormat u32_held = DataFormat(ValueType.u32, SeriesKind.held);
    Element widened;
    widened.format = register_format(u32_held);
    widened.write_sample(ushort(42), from_unix_time_ns(1_000_000_000));
    assert(widened.latest_record.u == 42);
    widened.value(ulong.max, from_unix_time_ns(2_000_000_000));
    assert(widened.latest_record.u == 42);

    // try_set reports refusals and stores nothing; in-range values store
    __gshared Constraint volt_range;
    volt_range.min = Scalar.of(1.0);
    volt_range.max = Scalar.of(5.0);
    volt_range.has = Constraint.Has.min | Constraint.Has.max;
    DataFormat constrained_fmt = DataFormat(ValueType.f64, SeriesKind.held);
    constrained_fmt.constraint = &volt_range;
    Element ce;
    ce.format = register_format(constrained_fmt);
    Variant too_big = Variant(9.0);
    assert(ce.try_set(too_big) == "above maximum");
    assert(ce.last_update == SysTime());
    Variant in_range = Variant(3.0);
    assert(ce.try_set(in_range) is null);
    assert(ce.latest_record.f64_ == 3.0);
    Variant wrong_type = Variant("volts");
    assert(ce.try_set(wrong_type) == "incompatible value");
    assert(ce.latest_record.f64_ == 3.0);

    // invalidation leaves the element unset, with history closed by a gap, until the next sample
    n.invalidate(from_unix_time_ns(3_500_000_000));
    assert(n.value.isNull && n.record_count == 3 && n.last_update == from_unix_time_ns(3_500_000_000));
    n.value(Variant(true), from_unix_time_ns(4_000_000_000));
    assert(n.value.asBool && n.record_count == 4);
    q.invalidate();
    assert(q.value.isNull);

    // an element with nothing to clear still keeps the moment its value became unknown
    Element fresh;
    fresh.format = register_format(volts_held);
    fresh.invalidate(from_unix_time_ns(5_000_000_000));
    assert(fresh.value.isNull && fresh.last_update == from_unix_time_ns(5_000_000_000));
    n.teardown();
}


version (unittest)
{
    package(manager) __gshared bool g_fail_heap_grow;
    package(manager) __gshared bool g_fail_bucket_alloc;
    package(manager) __gshared bool g_fail_stage_alloc;

    // byte-level RLE test codec: [run u8][value u8]*; enough to exercise pack/reconstitute
    private __gshared bool g_rle_codec_on;

    private bool rle_match(ref const DataFormat, ref const RecordBlock) nothrow @nogc
        => g_rle_codec_on;

    private ptrdiff_t rle_pack(ref const RecordBlock, const(void)[] raw, void[] dst) nothrow @nogc
    {
        const(ubyte)[] s = cast(const(ubyte)[])raw;
        ubyte[] d = cast(ubyte[])dst;
        size_t o;
        for (size_t i = 0; i < s.length; )
        {
            size_t run = 1;
            while (i + run < s.length && s[i + run] == s[i] && run < 255)
                ++run;
            if (o + 2 > d.length)
                return -1;
            d[o++] = cast(ubyte)run;
            d[o++] = s[i];
            i += run;
        }
        return o;
    }

    private bool rle_unpack(const(void)[] src, ref const DataFormat, uint, bool, uint, void[] dst) nothrow @nogc
    {
        const(ubyte)[] s = cast(const(ubyte)[])src;
        ubyte[] d = cast(ubyte[])dst;
        size_t o;
        for (size_t i = 0; i + 2 <= s.length; i += 2)
        {
            size_t run = s[i];
            if (o + run > d.length)
                return false;
            d[o .. o + run] = s[i + 1];
            o += run;
        }
        return o == d.length;
    }
}

version (unittest)
private final class UpdateCounter
{
nothrow @nogc:

    uint calls, records;

    void receive(ref const SampleUpdate update)
    {
        ++calls;
        records = update.count;
    }
}

version (unittest)
private final class WriteBack
{
nothrow @nogc:

    Element* element;
    double trigger;
    double reply;
    SysTime reply_time;
    bool stored;

    void receive(ref const SampleUpdate update)
    {
        if (element.latest_record.f64_ == trigger)
            stored = element.write_sample(reply, reply_time, &receive);
    }
}

version (unittest)
private final class CommitReceiver
{
nothrow @nogc:

    Element* a;
    Element* b;
    uint calls;
    uint events;
    SeriesEvent last_event;
    bool coherent = true;

    this(ref Element a, ref Element b)
    {
        this.a = &a;
        this.b = &b;
    }

    void receive(ref const SampleUpdate update)
    {
        ++calls;
        if (update.event != SeriesEvent.none)
        {
            ++events;
            last_event = update.event;
            return;
        }
        // every delivery must see the whole frame already applied
        coherent = coherent && a.latest_record.f64_ == 3.0 && b.latest_record.f64_ == 30.0
                && a.value.asDouble == 3.0 && b.value.asDouble == 30.0;
    }
}


unittest
{
    import urt.time : from_unix_time_ns;

    static immutable DataFormat f64_held = DataFormat(ValueType.f64, SeriesKind.held);

    // one protocol frame can publish several element batches without exposing partial state
    Element tx_a;
    Element tx_b;
    tx_a.format = register_format(f64_held);
    tx_b.format = register_format(f64_held);
    CommitReceiver receiver = alloc!CommitReceiver(tx_a, tx_b);
    tx_a.subscribe(&receiver.receive);
    tx_b.subscribe(&receiver.receive);

    double[3] tx_a_values = [1.0, 2.0, 3.0];
    double[3] tx_b_values = [10.0, 20.0, 30.0];
    SysTime[3] tx_times = [from_unix_time_ns(100_000), from_unix_time_ns(200_000),
                           from_unix_time_ns(300_000)];
    {
        CommitScope frame = open_commit();
        tx_a.write_samples(tx_a_values[], tx_times[]);
        tx_b.write_samples(tx_b_values[], tx_times[]);
        assert(receiver.calls == 0);
        assert(tx_a.latest_record.f64_ == 3.0);   // applied eagerly, delivered lazily
    }
    assert(receiver.calls == 2 && receiver.coherent);   // one delivery per update, all post-frame

    // the bare pair is the same machinery; held dedup and event deferral apply inside a scope
    begin_commit();
    tx_a.write_sample(3.0, from_unix_time_ns(400_000));   // equal held value publishes nothing
    tx_b.write_sample(40.0, from_unix_time_ns(400_000));
    tx_b.invalidate(tx_b.last_update);
    assert(receiver.calls == 2);
    end_commit();
    assert(receiver.calls == 4);
    assert(receiver.events == 1 && receiver.last_event == SeriesEvent.gap);

    tx_a.write_sample(4.0, from_unix_time_ns(500_000), &receiver.receive);
    assert(receiver.calls == 4);

    tx_a.unsubscribe(&receiver.receive);
    tx_b.unsubscribe(&receiver.receive);
    tx_a.teardown();
    tx_b.teardown();
    free(receiver);

    // retention=none: latest and last_update track, nothing is stored
    Element n;
    n.format = register_format(f64_held);
    n.write_sample(9.0, from_unix_time_ns(500_000));
    assert(n.record_count == 0 && n.bucket_count == 0);
    assert(n.latest_record.f64_ == 9.0);
    assert(n.last_update == from_unix_time_ns(500_000));

    // buckets start at min_bucket_bytes and double in place; a full bucket's successor starts full
    Element g;
    g.format = register_format(f64_held);
    g.ensure_history();
    g.write_sample(0.0, from_unix_time_ns(1_000));
    assert(g._history.buckets[0].capacity == Element.min_bucket_bytes / double.sizeof);
    foreach (i; 1 .. Element.bucket_capacity + 1)
        g.write_sample(cast(double)i, from_unix_time_ns(1_000 * (i + 1)));
    assert(g.bucket_count == 2 && g._history.buckets[0].count == Element.bucket_capacity);
    assert(g._history.buckets[1].capacity == Element.bucket_capacity);
    // a full bucket's final value holds until the next record: no gap between them
    assert(!g._history.buckets[0].ended && g._history.buckets[0].last_time == g._history.buckets[1].first_time);
    Cursor gc = g.open_series_cursor(0);
    RecordBlock gb = gc.next(Element.bucket_capacity);
    assert(gb.count == Element.bucket_capacity && gb.get!double(5) == 5.0);
    assert(gb.time(5) == from_unix_time_ns(6_000));
    g.close_series_cursor(gc);
    // a tail sealed with no successor (the recorder flushing it) still carries on into the next record
    g._history.seal(g._history.buckets[$-1]);
    g.write_sample(-1.0, from_unix_time_ns(9_000_000));
    assert(g.bucket_count == 3 && !g._history.buckets[1].ended);
    assert(g._history.buckets[1].last_time == from_unix_time_ns(9_000_000));
    g.teardown();

    // an invalidation older than the latest observation starts the gap there: the value was known until then
    Element stale;
    stale.format = register_format(f64_held);
    stale.write_sample(1.0, from_unix_time_ns(2_000_000));
    stale.invalidate(from_unix_time_ns(1_000_000));
    assert(!stale.has_value && stale.last_update == from_unix_time_ns(2_000_000));
    stale.teardown();

    DataFormat text_held = DataFormat(ValueType.char_, SeriesKind.held);
    text_held.count = 0;

    // an irregular bucket whose raw side was dropped still ends at the invalidation, not as if regular
    Element dropped;
    dropped.format = register_format(f64_held);
    dropped.ensure_history();
    dropped.write_sample(1.0, from_unix_time_ns(1_000_000));
    dropped._history.seal(dropped._history.buckets[0]);
    dropped._history.drop_raw(dropped._history.buckets[0]);
    assert(dropped._history.buckets[0].offsets is null);
    dropped.invalidate(from_unix_time_ns(4_000_000));
    assert(dropped._history.buckets[0].ended && dropped._history.buckets[0].last_time == from_unix_time_ns(4_000_000));
    dropped.teardown();

    // a format change discards the value: the element has had none in its new format
    Element reformed;
    reformed.format = register_format(f64_held);
    reformed.ensure_history();
    reformed.write_sample(1.0, from_unix_time_ns(1_000_000));
    reformed.format = register_format(text_held);
    assert(!reformed.has_value && reformed.record_update == SysTime());
    assert(reformed.text_value is null && reformed.value.isNull);
    reformed.write_sample("on", from_unix_time_ns(2_000_000));
    assert(reformed.bucket_count == 2 && reformed.text_value == "on");
    reformed.teardown();

    // an empty string is a value: a store created over it starts with it as record 0
    Element empty_text;
    empty_text.format = register_format(text_held);
    empty_text.write_sample("", from_unix_time_ns(1_000));
    assert(empty_text.has_value && !empty_text.has_history);
    empty_text.ensure_history();
    assert(empty_text.record_count == 1 && empty_text.text_value == "" && empty_text.has_value);
    empty_text.teardown();

    // held series: equal observations advance last_update but record nothing
    Element e;
    e.format = register_format(f64_held);
    e.ensure_history();
    e.write_sample(1.0, from_unix_time_ns(1_000_000));
    e.write_sample(1.0, from_unix_time_ns(2_000_000));
    e.write_sample(2.0, from_unix_time_ns(3_000_000));
    assert(e.record_count == 2);
    assert(e.last_update == from_unix_time_ns(3_000_000));

    // invalidation ends the tail where the value stopped holding; the next record opens a bucket after the gap
    e.invalidate(from_unix_time_ns(5_000_000));
    assert(e.value.isNull && e.last_update == from_unix_time_ns(5_000_000));
    e.invalidate(from_unix_time_ns(7_000_000));   // the gap already began; a later invalidation does not move it
    assert(e.last_update == from_unix_time_ns(5_000_000));
    assert(e._history.buckets[0].ended && e._history.buckets[0].sealed);
    assert(e._history.buckets[0].last_time == from_unix_time_ns(5_000_000));
    assert(e.index_for_time(from_unix_time_ns(4_000_000)) == 1);
    e.write_sample(3.0, from_unix_time_ns(10_000_000));
    assert(e.bucket_count == 2 && e.latest_record.f64_ == 3.0);
    assert(e.index_for_time(from_unix_time_ns(10_000_000)) == 2);

    // cursor: backfill from zero, then tail; blocks never span buckets
    Cursor c = e.open_series_cursor(0);
    RecordBlock b = c.next(16);
    assert(b.count == 2 && b.get!double(0) == 1.0 && b.get!double(1) == 2.0);
    assert(b.time(1) == from_unix_time_ns(3_000_000));
    b = c.next(16);
    assert(b.count == 1 && b.get!double(0) == 3.0);
    assert(!c.pending);

    // irregular block append feeds the tail and updates latest
    double[3] vals = [4.0, 5.0, 6.0];
    SysTime[3] times = [from_unix_time_ns(11_000_000), from_unix_time_ns(12_000_000), from_unix_time_ns(13_000_000)];
    e.write_samples(vals[], times[]);
    assert(e.record_count == 6);
    assert(e.latest_record.f64_ == 6.0);
    b = c.next(16);
    assert(b.count == 3 && b.ts !is null && b.time(2) == from_unix_time_ns(13_000_000));
    e.close_series_cursor(c);

    // one batch whose times outrun a bucket's offsets rolls between them, and still arrives as one update
    Element sparse;
    sparse.format = register_format(f64_held);
    sparse.ensure_history();
    SysTime[4] far = [from_unix_time_ns(1_000_000), from_unix_time_ns(7_200_000_000_000), from_unix_time_ns(7_201_000_000_000), from_unix_time_ns(90_000_000_000_000)];
    double[4] far_vals = [1.0, 2.0, 3.0, 4.0];
    UpdateCounter arrivals = alloc!UpdateCounter();
    sparse.subscribe(&arrivals.receive);
    sparse.write_samples(far_vals[], far[]);
    assert(arrivals.calls == 1 && sparse.record_count == 4 && sparse.latest_record.f64_ == 4.0);
    foreach (i; 0 .. 4)
    {
        RecordBlock far_block = sparse.read_records(i, 1);
        assert(far_block.time(0) == far[i] && far_block.get!double(0) == far_vals[i]);
    }
    sparse.teardown();

    static SysTime us(ulong t)
        => from_unix_time_ns(t * 1000);

    // every record of a batch must fit the open bucket's offsets, not only the last
    static immutable ulong[3][2] strays = [[11, 4_294_967_306, 12], [90, 110, 95]];
    static immutable ulong[2] bases = [10, 100];
    foreach (i, ref stray; strays)
    {
        Element joined;
        joined.format = register_format(f64_held);
        joined.ensure_history();
        joined.write_sample(0.0, us(bases[i]));
        SysTime[3] stray_times = [us(stray[0]), us(stray[1]), us(stray[2])];
        joined.write_samples(far_vals[0 .. 3], stray_times[]);
        assert(joined.record_count == 4 && joined.bucket_count == 2);
        foreach (j; 0 .. 3)
            assert(joined.read_records(j + 1, 1).time(0) == stray_times[j]);
        joined.teardown();
    }

    // finding a time where times step back, in one bucket or across them, written singly or as one batch
    static immutable ulong[4][3] walks = [[100, 90, 110, 120], [90, 110, 95, 80], [100, 100, 100, 130]];
    static immutable ulong[7] sought = [80, 90, 95, 100, 105, 110, 200];
    static immutable ulong[7][3] held_at = [[0, 0, 0, 0, 1, 2, 3], [0, 0, 0, 0, 0, 1, 3], [0, 0, 0, 2, 2, 2, 3]];
    static immutable ulong[7][3] point_at = [[0, 0, 0, 0, 2, 2, 4], [0, 0, 1, 1, 1, 1, 4], [0, 0, 0, 0, 3, 3, 4]];
    static immutable DataFormat f64_point = DataFormat(ValueType.f64, SeriesKind.point);
    foreach (w, ref walk; walks)
    {
        foreach (way; 0 .. 4)
        {
            Element back;
            back.format = register_format(way & 1 ? f64_point : f64_held);
            back.ensure_history();
            SysTime[4] walk_times = [us(walk[0]), us(walk[1]), us(walk[2]), us(walk[3])];
            if (way & 2)
                back.write_samples(far_vals[], walk_times[]);
            else foreach (i; 0 .. 4)
                back.write_sample(far_vals[i], walk_times[i]);
            foreach (i, t; sought)
                assert(back.index_for_time(us(t)) == (way & 1 ? point_at : held_at)[w][i]);
            back.teardown();
        }
    }

    // a device clock's ticks are not wall time, so its buckets are sought by where the clock puts them
    ClockDomain* sought_clock = alloc!ClockDomain();
    sought_clock.nominal_rate = 1_000_000;
    sought_clock.add_anchor(0, us(1_000_000_000));
    DataFormat clocked_fmt = DataFormat(ValueType.f64, SeriesKind.sampled);
    clocked_fmt.clock = sought_clock;
    Element clocked;
    clocked.format = register_format(clocked_fmt);
    clocked.ensure_history();
    foreach (i; 0 .. 3)
    {
        ulong[1] tick = i;
        clocked.write_samples(far_vals[i .. i + 1], tick[]);
        clocked._history.seal(clocked._history.buckets[$-1]);
    }
    assert(clocked.bucket_count == 3);
    foreach (i; 0 .. 3)
        assert(clocked.index_for_time(us(1_000_000_000 + i)) == i);
    clocked.teardown();

    // a batch longer than one block
    Element lengthy;
    lengthy.format = register_format(f64_held);
    lengthy.ensure_history();
    double[1100] long_vals = void;
    SysTime[1100] long_times = void;
    foreach (i; 0 .. 1100)
    {
        long_vals[i] = i;
        long_times[i] = us(i + 1);
    }
    arrivals.calls = 0;
    lengthy.subscribe(&arrivals.receive);
    lengthy.write_samples(long_vals[], long_times[]);
    assert(arrivals.calls == 1 && lengthy.record_count == 1100);
    foreach (i; 0 .. 1100)
    {
        RecordBlock at = lengthy.read_records(i, 1);
        assert(at.get!double(0) == i && at.time(0) == long_times[i]);
    }
    lengthy.teardown();
    free(arrivals);

    // untyped record write: same flow as write_sample(), format known only at runtime
    double rv = 7.0;
    e.write_record((cast(const(void)*)&rv)[0 .. 8], from_unix_time_ns(14_000_000));
    assert(e.record_count == 7);
    assert(e.latest_record.f64_ == 7.0);

    Cursor protected_cursor = e.open_series_cursor(0);
    assert(protected_cursor.next(1).count == 1);
    assert(!e.reclaim_oldest_history_bucket());
    e.close_series_cursor(protected_cursor);
    assert(e.reclaim_oldest_history_bucket());
    assert(e.bucket_count == 1);
    assert(e.latest_record.f64_ == 7.0);
    e.teardown();

    // text: records are u16 heap offsets; repeated values share one dedup'd heap entry
    enum long_str = "a string much too long for any embedding tricks";
    DataFormat text_fmt = DataFormat(ValueType.char_, SeriesKind.held);
    text_fmt.count = 0;
    Element te;
    te.format = register_format(text_fmt);
    te.ensure_history();
    te.write_sample("run", from_unix_time_ns(500_000));
    assert(te.record_count == 1);
    assert(te.text_value == "run");
    assert(te.value().asString == "run");

    te.write_sample(long_str, from_unix_time_ns(1_000_000));
    assert(te.record_count == 2);
    assert(te.value().asString == long_str);
    te.write_sample(long_str, from_unix_time_ns(2_000_000));
    assert(te.record_count == 2);   // held repeat records nothing
    assert(te.last_update == from_unix_time_ns(2_000_000));

    // a bouncing value reuses its heap entry: 3 records, 2 entries
    te.write_sample("run", from_unix_time_ns(3_000_000));
    assert(te.record_count == 3);
    const(Bucket)* tb = te._history.buckets[$-1];
    assert(tb.heap_used == heap_entry_bytes(3) + heap_entry_bytes(long_str.length));
    assert((cast(const(ushort)*)tb.samples)[0] == (cast(const(ushort)*)tb.samples)[2]);

    // String ingress stores content; the series retains no handles
    String src = "second value arriving as a shared handle".make_string();
    static ushort rc(ref const String s) => (cast(const(ushort)*)s.ptr)[-2] & 0x3FFF;
    assert(rc(src) == 0);
    te.write_sample(src, from_unix_time_ns(4_000_000));
    assert(te.record_count == 4);
    assert(rc(src) == 0);
    assert(te.value().asString == src[]);

    Cursor tcur = te.open_series_cursor(0);
    RecordBlock tblk = tcur.next(16);
    assert(tblk.count == 4);
    assert(tblk.box(0).asString == "run");
    assert(tblk.text(1) == long_str);
    assert(tblk.box(2).asString == "run");
    assert(tblk.box(3).asString == src[]);
    te.close_series_cursor(tcur);

    te.teardown();

    Element text_batch;
    text_batch.format = register_format(text_fmt);
    text_batch.ensure_history();
    const(char)[][2] words = ["one", "two"];
    SysTime[2] word_times = [from_unix_time_ns(4_000_000), from_unix_time_ns(5_000_000)];
    text_batch.write_samples(words[], word_times[]);
    assert(text_batch.record_count == 2);
    assert(text_batch.value().asString == "two");
    text_batch.teardown();

    // retention: sealed buckets shrink to fit, the budget evicts from the front, lapped cursors report loss
    Element r;
    r.format = register_format(f64_held);
    r.retention(4);
    Cursor lap = r.open_series_cursor(0);
    foreach (i; 0 .. 6)
    {
        r.write_sample(double(i), from_unix_time_ns(1_000 * (i + 1)));
        r.invalidate(r.last_update);   // force one-record buckets
    }
    assert(r.record_count == 6);
    assert(r._history.first_index == 2);
    assert(r._history.buckets[0].sealed && r._history.buckets[0].capacity == 1);
    RecordBlock rb = lap.next(16);
    assert(rb.lost == 2 && rb.count == 1 && rb.get!double(0) == 2.0);
    r.close_series_cursor(lap);
    r.teardown();

    // pinned cursor: holds retention past the floor until consumed; consumption releases
    Element p;
    p.format = register_format(f64_held);
    p.retention(2);
    Cursor pinc = p.open_series_cursor(0, true);
    foreach (i; 0 .. 6)
    {
        p.write_sample(double(i), from_unix_time_ns(1_000 * (i + 1)));
        p.invalidate(p.last_update);
    }
    assert(p._history.first_index == 0);
    foreach (_; 0 .. 4)
        pinc.next(1);
    p.write_sample(6.0, from_unix_time_ns(7_000_000));
    assert(p._history.first_index == 3);    // the bucket before the pin keeps the gap it ended in
    p.close_series_cursor(pinc);
    p.teardown();

    // concurrent cursors: a reader's id stays bound to it as other slots come and go
    Element m;
    m.format = register_format(f64_held);
    m.retention(1);
    Cursor pinned = m.open_series_cursor(0, true);
    Cursor tail = m.open_series_cursor(0);
    assert(pinned.id != tail.id);
    foreach (i; 0 .. 4)
    {
        m.write_sample(double(i), from_unix_time_ns(1_000 * (i + 1)));
        m.invalidate(m.last_update);
    }
    assert(m._history.first_index == 0);
    assert(tail.next(16).get!double(0) == 0.0);
    assert(tail.next(16).get!double(0) == 1.0);
    assert(m._history.first_index == 0);     // an unpinned reader moves no floor

    // closing the front slot shifts the survivor down; its id must still find it
    m.close_series_cursor(pinned);
    assert(tail.next(16).get!double(0) == 2.0);
    m.write_sample(9.0, from_unix_time_ns(9_000_000));
    assert(m._history.first_index == 4);     // the pin left with its cursor, and the lapped
                                             // reader's borrow died with its bucket
    Cursor reused = m.open_series_cursor(0);
    assert(reused.id == pinned.id);
    m.close_series_cursor(reused);
    m.close_series_cursor(tail);
    m.teardown();

    // two pins: the floor follows the laggard, not the leader
    Element mp;
    mp.format = register_format(f64_held);
    mp.retention(1);
    Cursor lead = mp.open_series_cursor(0, true);
    Cursor lag = mp.open_series_cursor(0, true);
    foreach (i; 0 .. 4)
    {
        mp.write_sample(double(i), from_unix_time_ns(1_000 * (i + 1)));
        mp.invalidate(mp.last_update);
    }
    foreach (_; 0 .. 3)
        lead.next(1);
    mp.write_sample(4.0, from_unix_time_ns(5_000_000));
    assert(mp._history.first_index == 0);
    mp.close_series_cursor(lag);
    mp.write_sample(5.0, from_unix_time_ns(6_000_000));
    assert(mp._history.first_index == 2);
    mp.close_series_cursor(lead);
    mp.teardown();

    // ceiling: max_records evicts past a stalled pin; the lapped cursor reports the loss
    Element x;
    x.format = register_format(f64_held);
    x.retention(0, 3);
    Cursor stall = x.open_series_cursor(0, true);
    foreach (i; 0 .. 6)
    {
        x.write_sample(double(i), from_unix_time_ns(1_000 * (i + 1)));
        x.invalidate(x.last_update);
    }
    assert(x._history.first_index == 3);
    RecordBlock xb = stall.next(16);
    assert(xb.lost == 3 && xb.count == 1 && xb.get!double(0) == 3.0);
    x.close_series_cursor(stall);
    x.teardown();

    // age floor: consumed-or-unpinned records older than the window evict
    Element a;
    a.format = register_format(f64_held);
    a.retention(1.seconds);
    foreach (i; 0 .. 3)
    {
        a.write_sample(double(i), from_unix_time_ns(1_000_000L * (i + 1)));
        a.invalidate(a.last_update);
    }
    assert(a._history.first_index == 0);
    a.write_sample(9.0, from_unix_time_ns(3_000_000_000L));
    assert(a._history.first_index == 3);
    a.teardown();

    // wide records: fixed vectors don't fit the Scalar register. With no history the register
    // owns one buffer that every write overwrites in place, so a value rewritten forever
    // (a display buffer, a key) never appends and never reallocates.
    DataFormat key_fmt = DataFormat(ValueType.u8, SeriesKind.held);
    key_fmt.count = 32;
    assert(!key_fmt.is_scalar && !key_fmt.is_text && key_fmt.is_wide && key_fmt.stride == 32);
    Element k;
    k.format = register_format(key_fmt);
    ubyte[32] key1;
    foreach (i, ref byt; key1)
        byt = cast(ubyte)i;
    k.write_record(key1[], from_unix_time_ns(1_000_000));
    assert(!k.has_history && k.record_count == 0);
    assert(cast(const(ubyte)[])k.value().asBuffer == key1[]);
    k.write_record(key1[], from_unix_time_ns(2_000_000));
    assert(k.last_update == from_unix_time_ns(2_000_000));   // held dedup vs the register
    ubyte[32] key2 = key1;
    key2[0] = 0xFF;
    const(void)* key_buffer = k.wide_register;
    foreach (i; 0 .. 64)
        k.write_record(i & 1 ? key2[] : key1[], from_unix_time_ns(3_000 + i));
    assert(!k.has_history && k.record_count == 0);       // rewritten 64 times, still no store
    assert(k.wide_register is key_buffer);               // and still the same buffer
    assert(cast(const(ubyte)[])k.value().asBuffer == key2[]);
    assert(cast(const(ubyte)[])k.tail_record() == key2[]);

    // expressing history interest migrates the held record into record 0, and the store owns
    // it from there: the register releases its buffer
    k.retention(4);
    assert(k.record_count == 1 && k.wide_register is null);
    assert(cast(const(ubyte)[])k.tail_record() == key2[]);
    k.write_record(key1[], from_unix_time_ns(4_000_000));
    assert(k.record_count == 2);
    Cursor kc = k.open_series_cursor(0);
    RecordBlock kb = kc.next(16);
    assert(kb.count == 2);
    assert(cast(const(ubyte)[])kb.box(0).asBuffer == key2[]);
    assert(cast(const(ubyte)[])kb.box(1).asBuffer == key1[]);
    k.close_series_cursor(kc);
    k.teardown();

    // text without requested history: the value lives in the record register, no store at all
    Element tv;
    tv.format = register_format(text_fmt);
    tv.write_sample("first", from_unix_time_ns(1_000_000));
    assert(!tv.has_history && tv.record_count == 0);
    assert(tv.text_value == "first");
    assert(tv.value().asString == "first");
    tv.write_sample("a rather longer second value", from_unix_time_ns(2_000_000));
    assert(!tv.has_history);
    assert(tv.text_value == "a rather longer second value");
    assert(tv.last_update == from_unix_time_ns(2_000_000));

    // held dedup still applies against the register
    tv.write_sample("a rather longer second value", from_unix_time_ns(2_500_000));
    assert(tv.last_update == from_unix_time_ns(2_500_000));

    // expressing history interest migrates the held value into record 0, and the store owns
    // it from there: the register drops its reference
    tv.retention(4);
    assert(tv.record_count == 1 && tv.bucket_count == 1);
    assert(tv.text_register[].length == 0);
    assert(tv.text_value == "a rather longer second value");
    tv.write_sample("third", from_unix_time_ns(3_000_000));
    assert(tv.record_count == 2);
    Cursor tvc = tv.open_series_cursor(0);
    RecordBlock tvb = tvc.next(16);
    assert(tvb.count == 2 && tvb.text(0) == "a rather longer second value" && tvb.text(1) == "third");
    tv.close_series_cursor(tvc);
    tv.teardown();

    // a String handle is kept, not copied: the element takes a reference and releases it
    Element th_lit;
    th_lit.format = register_format(text_fmt);
    String shared_value = "a shared handle".make_string();
    assert(rc(shared_value) == 0);
    th_lit.write_sample(shared_value, from_unix_time_ns(1_000_000));
    assert(!th_lit.has_history);
    assert(rc(shared_value) == 1);                      // stored by reference, no copy
    assert(th_lit.text_value.ptr is shared_value.ptr);
    th_lit.teardown();
    assert(rc(shared_value) == 0);                      // teardown released it

    // a literal costs no allocation and touches no refcount
    Element lit;
    lit.format = register_format(text_fmt);
    String brand = StringLit!"Fronius";
    assert(!brand.has_rc);
    lit.write_sample(brand, from_unix_time_ns(1_000_000));
    assert(lit.text_value == "Fronius" && lit.text_value.ptr is brand.ptr);
    lit.teardown();

    // an armed element's first change creates a sync store and enlists in the dirty sweep
    Element text_feed;
    Element wide_feed;
    text_feed.format = register_format(text_fmt);
    wide_feed.format = register_format(key_fmt);
    uint swept;
    void count_swept(ref Element) nothrow @nogc { ++swept; }
    sweep_dirty(&count_swept);      // drain anything earlier tests enlisted
    swept = 0;
    text_feed.sync_arm();
    wide_feed.sync_arm();
    text_feed.write_sample("online", from_unix_time_ns(1_000_000));
    wide_feed.write_record(key1[], from_unix_time_ns(1_000_000));
    text_feed.sync_disarm();
    wide_feed.sync_disarm();
    sweep_dirty(&count_swept);
    assert(swept == 2);
    assert(text_feed.has_history && text_feed.record_count == 1);
    assert(wide_feed.has_history && wide_feed.record_count == 1);
    assert(text_feed._history.max_records == Element.sync_store_max_records);
    text_feed.teardown();
    wide_feed.teardown();

    // a store created over a held value starts with that value as record 0, a scalar's too
    Element held_scalar;
    held_scalar.format = register_format(f64_held);
    held_scalar.write_sample(5.0, from_unix_time_ns(1_000_000));
    assert(!held_scalar.has_history);
    held_scalar.sync_arm();
    held_scalar.write_sample(6.0, from_unix_time_ns(2_000_000));
    assert(held_scalar.record_count == 2 && held_scalar.latest_record.f64_ == 6.0);
    RecordBlock hb = held_scalar.read_records(0, 4);
    assert(hb.count == 2 && hb.get!double(0) == 5.0 && hb.time(0) == from_unix_time_ns(1_000_000));
    held_scalar.sync_disarm();
    held_scalar.teardown();

    // an invalidation that creates the store keeps the value at its own time and starts the gap at its own
    Element lapsed;
    lapsed.format = register_format(f64_held);
    lapsed.write_sample(5.0, from_unix_time_ns(1_000_000));
    lapsed.sync_arm();
    lapsed.invalidate(from_unix_time_ns(3_000_000));
    RecordBlock db = lapsed.read_records(0, 4);
    SysTime gap_start;
    assert(db.count == 1 && db.time(0) == from_unix_time_ns(1_000_000));
    assert(lapsed.gap_before(1, gap_start) && gap_start == from_unix_time_ns(3_000_000));

    // a pin's unsent gap outlives eviction: the ended bucket before it stays while the next value lands
    Cursor sent = lapsed.open_series_cursor(1, true);
    lapsed.write_sample(7.0, from_unix_time_ns(4_000_000));
    assert(lapsed.gap_before(1, gap_start) && gap_start == from_unix_time_ns(3_000_000));
    lapsed.close_series_cursor(sent);
    lapsed.sync_disarm();
    lapsed.teardown();

    // heap exhaustion seals the bucket and rolls to a fresh one
    Element th;
    th.format = register_format(text_fmt);
    th.ensure_history();
    char[1200] big = 'x';
    enum per_bucket = Element.text_heap_limit / heap_entry_bytes(big.length);
    enum text_records = per_bucket + 6;   // a few past what one bucket heap holds
    foreach (i; 0 .. text_records)
    {
        big[0] = cast(char)('a' + i);
        th.write_sample(big[], from_unix_time_ns(1_000 * (i + 1)));
    }
    assert(th.record_count == text_records);
    assert(th.bucket_count == (text_records + per_bucket - 1) / per_bucket);
    assert(th._history.buckets[0].sealed);
    assert(th._history.buckets[0].count == per_bucket);
    assert(th.text_value[0] == cast(char)('a' + text_records - 1));

    // oversize samples are refused at the gateway
    char[] huge = cast(char[])alloc(Element.text_heap_limit + 8);
    assert(huge.ptr, "no buffer to build an oversize sample from");
    huge[] = 'x';
    th.write_sample(cast(const(char)[])huge, from_unix_time_ns(100_000_000));
    assert(th.record_count == text_records);
    free(huge);
    th.teardown();

    // a sample that cannot allocate leaves value, freshness, gap state and subscribers alone
    {
        Element ft;
        ft.format = register_format(text_fmt);
        ft.ensure_history();
        UpdateCounter counter = alloc!UpdateCounter();
        ft.subscribe(&counter.receive);

        ft.write_sample("a", from_unix_time_ns(1_000));
        assert(ft.record_count == 1 && counter.calls == 1);

        char[100] outgrow = 'g';    // past the first 64-byte heap, so the open bucket must grow
        g_fail_heap_grow = true;
        ft.write_sample(outgrow[], from_unix_time_ns(2_000));
        assert(ft.record_count == 1 && ft.bucket_count == 1);
        assert(ft.text_value == "a" && ft.last_update == from_unix_time_ns(1_000));
        assert(counter.calls == 1);

        // a gap ends and seals the tail; failing to fill the next bucket leaves the element unset
        ft.invalidate(ft.last_update);
        assert(ft._history.buckets[0].sealed && ft._history.buckets[0].ended);
        uint after_gap = counter.calls;
        ft.write_sample("b", from_unix_time_ns(3_000));
        assert(ft.record_count == 1 && ft.bucket_count == 1);
        assert(ft.text_value is null && ft.last_update == from_unix_time_ns(1_000));
        assert(counter.calls == after_gap);

        g_fail_heap_grow = false;
        ft.write_sample("b", from_unix_time_ns(4_000));
        assert(ft.record_count == 2 && ft.bucket_count == 2);
        assert(ft._history.buckets[0].sealed && ft._history.buckets[0].ended);
        assert(ft.text_value == "b" && counter.calls == after_gap + 1);

        // a tail that cannot seal stays open but ended; nothing is published behind it
        g_fail_seal = true;
        ft.invalidate(ft.last_update);
        uint before_seal = counter.calls;
        ft.write_sample("c", from_unix_time_ns(5_000));
        g_fail_seal = false;
        assert(ft.record_count == 2 && ft.bucket_count == 2);
        assert(!ft._history.buckets[1].sealed && ft._history.buckets[1].ended);
        assert(ft.text_value is null && ft.last_update == from_unix_time_ns(4_000));
        assert(counter.calls == before_seal);

        ft.unsubscribe(&counter.receive);
        ft.teardown();
        free(counter);
    }

    // a numeric write after a gap that cannot allocate or seal loses only its history record; a
    // scalar's value still lands in the register
    {
        static immutable DataFormat f64_sampled_ft = DataFormat(ValueType.f64, SeriesKind.sampled);
        Element fn;
        fn.format = register_format(f64_sampled_ft);
        fn.ensure_history();
        UpdateCounter counter = alloc!UpdateCounter();
        fn.subscribe(&counter.receive);

        fn.write_sample(1.0, from_unix_time_ns(1_000));
        fn.invalidate(fn.last_update);
        uint before = counter.calls;
        g_fail_bucket_alloc = true;
        fn.write_sample(2.0, from_unix_time_ns(2_000));
        g_fail_bucket_alloc = false;
        assert(fn.record_count == 1 && fn.bucket_count == 1);
        assert(fn._history.buckets[0].sealed && fn._history.buckets[0].ended);
        assert(fn.has_value && fn.latest_record.f64_ == 2.0 && fn.last_update == from_unix_time_ns(2_000));
        assert(counter.calls == before + 1);

        fn.write_sample(3.0, from_unix_time_ns(3_000));
        assert(fn.record_count == 2 && fn.bucket_count == 2);
        assert(fn._history.buckets[0].sealed && fn._history.buckets[0].ended);

        g_fail_seal = true;
        fn.invalidate(fn.last_update);
        fn.write_sample(4.0, from_unix_time_ns(4_000));
        g_fail_seal = false;
        assert(fn.record_count == 2 && fn.bucket_count == 2 && !fn._history.buckets[1].sealed);
        assert(fn.latest_record.f64_ == 4.0);

        fn.unsubscribe(&counter.receive);
        fn.teardown();
        free(counter);
    }

    // a held scalar the register shows but history missed is retried by the next equal
    // observation, and the accepted value still reaches the live feed
    {
        static immutable DataFormat f64_held_ft = DataFormat(ValueType.f64, SeriesKind.held);
        Element fs;
        fs.format = register_format(f64_held_ft);
        fs.ensure_history();
        fs.write_sample(1.0, from_unix_time_ns(1_000));
        fs.invalidate(fs.last_update);

        uint dirty_visits;
        void count_dirty(ref Element) nothrow @nogc { ++dirty_visits; }
        sweep_dirty(&count_dirty);
        dirty_visits = 0;
        fs.sync_arm();
        g_fail_bucket_alloc = true;
        fs.write_sample(2.0, from_unix_time_ns(2_000));
        g_fail_bucket_alloc = false;
        fs.sync_disarm();
        sweep_dirty(&count_dirty);
        assert(dirty_visits == 1);
        assert(fs.record_count == 1 && fs.latest_record.f64_ == 2.0);

        fs.write_sample(2.0, from_unix_time_ns(3_000));
        assert(fs.record_count == 2 && fs.bucket_count == 2 && fs._history.buckets[0].ended);

        fs.write_sample(2.0, from_unix_time_ns(4_000));   // recorded now, so the repeat is held again
        assert(fs.record_count == 2 && fs.last_update == from_unix_time_ns(4_000));
        fs.teardown();

        // a scalar batch cut short is an update of the records that landed, and writing the rest stores each once
        Element fb;
        fb.format = register_format(f64_held_ft);
        fb.ensure_history();
        fb.write_sample(0.0, from_unix_time_ns(1_000));
        UpdateCounter cut_counter = alloc!UpdateCounter();
        fb.subscribe(&cut_counter.receive);
        double[3] cut_vals = [1.0, 2.0, 3.0];
        SysTime[3] cut_at = [from_unix_time_ns(2_000), from_unix_time_ns(3_000), from_unix_time_ns(7_200_000_000_000)];
        g_fail_bucket_alloc = true;
        assert(fb.write_samples(cut_vals[], cut_at[]) == 2);
        assert(cut_counter.calls == 1 && cut_counter.records == 2);
        assert(fb.latest_record.f64_ == 2.0 && fb.last_update == cut_at[1] && fb.record_count == 3);
        assert(fb.write_samples(cut_vals[2 .. 3], cut_at[2 .. 3]) == 0);
        assert(fb.latest_record.f64_ == 3.0 && fb.last_update == cut_at[2] && fb.record_count == 3);
        g_fail_bucket_alloc = false;
        assert(fb.write_samples(cut_vals[2 .. 3], cut_at[2 .. 3]) == 1 && fb.record_count == 4);
        foreach (i; 0 .. 3)
            assert(fb.read_records(i + 1, 1).get!double(0) == cut_vals[i] && fb.read_records(i + 1, 1).time(0) == cut_at[i]);

        // likewise where each sample converts
        int[2] whole = [4, 5];
        SysTime[2] whole_at = [from_unix_time_ns(7_201_000_000_000), from_unix_time_ns(90_000_000_000_000)];
        g_fail_bucket_alloc = true;
        assert(fb.write_samples(whole[], whole_at[]) == 1);
        g_fail_bucket_alloc = false;
        assert(fb.write_samples(whole[1 .. 2], whole_at[1 .. 2]) == 1 && fb.record_count == 6);
        assert(fb.read_records(4, 1).get!double(0) == 4.0 && fb.read_records(5, 1).get!double(0) == 5.0);
        fb.teardown();
        free(cut_counter);

        // a subscriber's own write, landing while the sample it answers did not, leaves that sample to be retried
        Element fr;
        fr.format = register_format(f64_held_ft);
        fr.ensure_history();
        WriteBack echo = alloc!WriteBack();
        echo.element = &fr;
        echo.trigger = 5.0;
        echo.reply = 50.0;
        echo.reply_time = from_unix_time_ns(3_000);
        fr.subscribe(&echo.receive);
        int[3] ints = [4, 5, 6];
        SysTime[3] ints_at = [from_unix_time_ns(2_000), from_unix_time_ns(7_200_000_000_000), from_unix_time_ns(7_201_000_000_000)];
        fr.write_sample(0.0, from_unix_time_ns(1_000));
        g_fail_bucket_alloc = true;
        assert(fr.write_samples(ints[], ints_at[]) == 1);
        g_fail_bucket_alloc = false;
        assert(echo.stored && fr.record_count == 3 && fr.latest_record.f64_ == 50.0);
        echo.trigger = double.nan;
        assert(fr.write_samples(ints[1 .. 3], ints_at[1 .. 3]) == 2 && fr.record_count == 5);
        static immutable double[5] kept = [0.0, 4.0, 50.0, 5.0, 6.0];
        foreach (i, v; kept)
            assert(fr.read_records(i, 1).get!double(0) == v);
        assert(fr.read_records(3, 1).time(0) == ints_at[1] && fr.read_records(4, 1).time(0) == ints_at[2]);
        fr.unsubscribe(&echo.receive);
        fr.teardown();
        free(echo);

        // a value that can never convert is dropped and counted, so it cannot hold up the rest
        int[3] mixed = [1, 1000, 2];
        SysTime[3] mixed_at = [from_unix_time_ns(1_000), from_unix_time_ns(2_000), from_unix_time_ns(3_000)];
        static immutable DataFormat u8_held_ft = DataFormat(ValueType.u8, SeriesKind.held);
        Element fv;
        fv.format = register_format(u8_held_ft);
        fv.ensure_history();
        assert(fv.write_samples(mixed[], mixed_at[]) == 3 && fv.record_count == 2);
        assert(fv.read_records(0, 1).get!ubyte(0) == 1 && fv.read_records(1, 1).get!ubyte(0) == 2);
        fv.teardown();

        // and for text
        Element ft;
        ft.format = register_format(text_fmt);
        ft.ensure_history();
        const(char)[][2] cut_words = ["one", "two"];
        SysTime[2] words_at = [from_unix_time_ns(1_000), from_unix_time_ns(7_200_000_000_000)];
        ft.write_sample("zero", from_unix_time_ns(0));
        g_fail_bucket_alloc = true;
        assert(ft.write_samples(cut_words[], words_at[]) == 1);
        g_fail_bucket_alloc = false;
        assert(ft.write_samples(cut_words[1 .. 2], words_at[1 .. 2]) == 1 && ft.record_count == 3 && ft.text_value == "two");

        // a text too large ever to store is dropped and counted, while one an allocation kept out is not
        char[] vast = cast(char[])alloc(Element.text_heap_limit + 8);
        assert(vast.ptr, "no buffer to build an oversize sample from");
        vast[] = 'x';
        const(char)[][3] around = ["three", vast, "four"];
        SysTime[3] around_at = [from_unix_time_ns(7_201_000_000_000), from_unix_time_ns(7_202_000_000_000), from_unix_time_ns(7_203_000_000_000)];
        assert(ft.write_samples(around[], around_at[]) == 3 && ft.record_count == 5);
        assert(ft.read_records(3, 1).text(0) == "three" && ft.read_records(4, 1).text(0) == "four");
        assert(ft.read_records(4, 1).time(0) == around_at[2] && ft.last_update == around_at[2]);
        around_at[2] = from_unix_time_ns(90_000_000_000_000);
        around[2] = "five";
        g_fail_bucket_alloc = true;
        assert(ft.write_samples(around[1 .. 3], around_at[1 .. 3]) == 1);
        g_fail_bucket_alloc = false;
        assert(ft.write_samples(around[2 .. 3], around_at[2 .. 3]) == 1 && ft.record_count == 6 && ft.text_value == "five");
        free(vast);
        ft.teardown();

        // the retry belongs to the scalar register, so a new format that discards it drops it too
        Element fc;
        fc.format = register_format(f64_held_ft);
        fc.ensure_history();
        g_fail_bucket_alloc = true;
        fc.write_sample(2.0, from_unix_time_ns(1_000));
        g_fail_bucket_alloc = false;
        assert(fc.record_count == 0);
        fc.format = register_format(text_fmt);
        fc.write_sample("a", from_unix_time_ns(2_000));
        fc.write_sample("a", from_unix_time_ns(3_000));
        assert(fc.record_count == 1 && fc.text_value == "a");
        fc.teardown();
    }

    // a wide value kept in a store has no other copy, so a record that cannot land is no update
    {
        DataFormat wide_ft = DataFormat(ValueType.u8, SeriesKind.held);
        wide_ft.count = 32;
        ubyte[32] w1, w2;
        foreach (i, ref byt; w1)
            byt = cast(ubyte)i;
        w2[] = 0xAA;

        Element fw;
        fw.format = register_format(wide_ft);
        fw.ensure_history();
        UpdateCounter counter = alloc!UpdateCounter();
        fw.subscribe(&counter.receive);

        fw.write_record(w1[], from_unix_time_ns(1_000));
        fw.invalidate(fw.last_update);
        uint before = counter.calls;
        g_fail_bucket_alloc = true;
        fw.write_record(w2[], from_unix_time_ns(2_000));
        g_fail_bucket_alloc = false;
        assert(fw.record_count == 1 && cast(const(ubyte)[])fw.tail_record == w1[]);
        assert(fw.last_update == from_unix_time_ns(1_000) && counter.calls == before);

        // a batch cut short is an update of the records that landed, so a repeat of the last adds nothing
        fw.write_record(w1[], from_unix_time_ns(3_000));
        ulong landed = fw.record_count;
        before = counter.calls;
        ubyte[32][3] cut = [w2, w1, w2];
        SysTime[3] cut_times = [from_unix_time_ns(4_000), from_unix_time_ns(5_000), from_unix_time_ns(7_200_000_000_000)];
        g_fail_bucket_alloc = true;
        assert(fw.store_records(cut[], cut_times[]) == 2);
        g_fail_bucket_alloc = false;
        assert(fw.record_count == landed + 2 && cast(const(ubyte)[])fw.tail_record == w1[]);
        assert(fw.last_update == cut_times[1] && counter.calls == before + 1 && counter.records == 2);
        fw.write_record(cut[1][], cut_times[1]);
        assert(fw.record_count == landed + 2);
        g_fail_bucket_alloc = true;
        assert(fw.store_records(cut[2 .. 3], cut_times[2 .. 3]) == 0 && counter.calls == before + 1);
        g_fail_bucket_alloc = false;
        assert(fw.store_records(cut[2 .. 3], cut_times[2 .. 3]) == 1 && fw.record_count == landed + 3);
        foreach (i; 0 .. 3)
            assert(cast(const(ubyte)[])fw.read_records(landed + i, 1).records == cut[i][] && fw.read_records(landed + i, 1).time(0) == cut_times[i]);

        fw.unsubscribe(&counter.receive);
        fw.teardown();
        free(counter);

        // a held wide value the store could not take stays the value until a write supersedes it
        Element fk;
        fk.format = register_format(wide_ft);
        fk.write_record(w1[], from_unix_time_ns(1_000));
        g_fail_bucket_alloc = true;
        fk.ensure_history();
        g_fail_bucket_alloc = false;
        assert(fk.record_count == 0 && cast(const(ubyte)[])fk.tail_record == w1[]);

        fk.write_record(w2[], from_unix_time_ns(2_000));
        assert(fk.record_count == 1 && cast(const(ubyte)[])fk.tail_record == w2[]);
        assert(fk.wide_register() is null);
        fk.teardown();
    }

    // a held value the store could not take stays the value until a later write supersedes it
    {
        Element fh;
        fh.format = register_format(text_fmt);
        fh.write_sample("held", from_unix_time_ns(1_000));
        g_fail_heap_grow = true;
        fh.ensure_history();
        g_fail_heap_grow = false;
        assert(fh.record_count == 0 && fh.text_value == "held");
        assert(fh.last_update == from_unix_time_ns(1_000));

        fh.write_sample("next", from_unix_time_ns(2_000));
        assert(fh.record_count == 1 && fh.text_value == "next");
        assert(fh.text_register[].length == 0);
        fh.teardown();
    }

    // {raw,packed} entries: a sealed bucket packs when its last reader releases (immediately,
    // when nothing was reading); late cursors reconstitute a shared raw side and drop it again
    {
        static bool codec_registered;
        if (!codec_registered)
        {
            codec_registered = true;
            SeriesCodec rle = SeriesCodec("test-rle", &rle_match, &rle_pack, &rle_unpack);
            register_series_codec(rle);
        }
        g_rle_codec_on = true;
        scope(exit) g_rle_codec_on = false;

        static immutable DataFormat f64_sampled = DataFormat(ValueType.f64, SeriesKind.sampled);
        Element z;
        z.format = register_format(f64_sampled);
        z.ensure_history();
        z.write_sample(1.0, from_unix_time_ns(1_000_000));
        z.write_sample(1.0, from_unix_time_ns(2_000_000));
        z.invalidate(z.last_update);
        z.write_sample(1.0, from_unix_time_ns(3_000_000));
        assert(z.bucket_count == 2);
        Bucket* pb = z._history.buckets[0];
        assert(pb.sealed && pb.packed !is null && pb.samples is null);   // packed at seal, raw dropped

        Cursor zc = z.open_series_cursor(0);
        RecordBlock zb = zc.next(16);
        assert(zb.count == 2 && zb.get!double(0) == 1.0 && zb.time(1) == from_unix_time_ns(2_000_000));
        assert(pb.samples !is null && pb.refs == 1);  // reconstituted, borrowed
        zb = zc.next(16);
        assert(zb.count == 1);
        assert(pb.samples is null && pb.refs == 0 && pb.packed !is null); // ref moved on, raw dropped
        z.close_series_cursor(zc);
        z.teardown();

        // the heap plane rides the same image: text buckets pack and reconstitute identically
        Element zt;
        zt.format = register_format(text_fmt);
        zt.ensure_history();
        zt.write_sample("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", from_unix_time_ns(1_000_000));
        zt.invalidate(zt.last_update);
        zt.write_sample("bbbb", from_unix_time_ns(2_000_000));
        Bucket* tb0 = zt._history.buckets[0];
        assert(tb0.packed !is null && tb0.samples is null);
        Cursor ztc = zt.open_series_cursor(0);
        RecordBlock ztb = ztc.next(16);
        assert(ztb.count == 1 && ztb.text(0) == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        zt.close_series_cursor(ztc);
        zt.teardown();

        // bit-less reads (queries) reconstitute without a borrow; cursor close sweeps the loose raw
        Element q;
        q.format = register_format(f64_sampled);
        q.ensure_history();
        q.write_sample(2.0, from_unix_time_ns(1_000_000));
        q.invalidate(q.last_update);
        q.write_sample(2.0, from_unix_time_ns(2_000_000));
        Bucket* qb = q._history.buckets[0];
        assert(qb.packed !is null && qb.samples is null);
        RecordBlock qr = q.read_records(0, 16);
        assert(qr.count == 1 && qr.get!double(0) == 2.0);
        assert(qb.samples !is null && qb.refs == 0);
        Cursor qc = q.open_series_cursor(ulong.max);
        q.close_series_cursor(qc);
        assert(qb.samples is null && qb.packed !is null);
        q.teardown();

        // packing only reads raw: a bucket sealed under a live borrow packs immediately
        // (e.g. for the disk writer) and the raw side drops when the reader moves on
        Element w;
        w.format = register_format(f64_sampled);
        w.ensure_history();
        w.write_sample(3.0, from_unix_time_ns(1_000_000));
        Cursor wc = w.open_series_cursor(0);
        RecordBlock wb = wc.next(16);
        assert(wb.count == 1);
        Bucket* wb0 = w._history.buckets[0];
        assert(wb0.refs == 1);
        w.invalidate(w.last_update);
        w.write_sample(3.0, from_unix_time_ns(2_000_000));
        assert(wb0.sealed && wb0.packed !is null && wb0.samples !is null);
        wb = wc.next(16);
        assert(wb.count == 1 && wb0.samples is null && wb0.packed !is null);
        w.close_series_cursor(wc);
        w.teardown();
    }

    // teardown mid-commit: the dying element's pending updates and dirty listing must vanish
    Element dying;
    dying.format = register_format(f64_held);
    static struct RemovedObserver
    {
        void receive(ref const SampleUpdate) nothrow @nogc { assert(false); }
    }
    RemovedObserver removed;
    dying.subscribe(&removed.receive);
    dying.sync_arm();
    begin_commit();
    dying.write_sample(1.0, from_unix_time_ns(1_000_000));
    assert(g_pending_updates.length == 1);
    assert(g_dirty_elements[].contains(&dying));
    dying.teardown();
    assert(g_pending_updates[0].element is null);
    assert(!g_dirty_elements[].contains(&dying));
    end_commit();

    static struct RetiringObserver
    {
        Element* victim;
        uint calls;
        void receive(ref const SampleUpdate) nothrow @nogc
        {
            ++calls;
            victim.teardown();
            victim.subscribe(&receive);
        }
    }
    Element first, later, survivor;
    first.format = register_format(f64_held);
    later.format = first.format;
    survivor.format = first.format;
    RetiringObserver retiring = RetiringObserver(&later);
    RetiringObserver surviving = RetiringObserver(&survivor);
    first.subscribe(&retiring.receive);
    later.subscribe(&removed.receive);
    survivor.subscribe(&removed.receive);
    survivor.subscribe(&surviving.receive);
    begin_commit();
    first.write_sample(1.0, from_unix_time_ns(1_000_000));
    later.write_sample(2.0, from_unix_time_ns(1_000_000));
    survivor.write_sample(3.0, from_unix_time_ns(1_000_000));
    end_commit();
    assert(retiring.calls == 1 && surviving.calls == 1);
    first.teardown();
    later.teardown();
    survivor.teardown();

    static struct RemovingObserver
    {
        Element* element;
        uint visits;
        uint writes;
        void remove_next(ref const SampleUpdate) nothrow @nogc
        {
            if (++writes == 1)
            {
                element.unsubscribe(&skip);
                element.write_sample(2.0, from_unix_time_ns(2_000_000));
                assert(visits == 0);
            }
        }
        void skip(ref const SampleUpdate) nothrow @nogc { assert(false); }
        void visit(ref const SampleUpdate) nothrow @nogc { ++visits; }
    }
    Element changing;
    RemovingObserver removing = RemovingObserver(&changing);
    changing.format = register_format(f64_held);
    changing.subscribe(&removing.visit);
    changing.subscribe(&removing.skip);
    changing.subscribe(&removing.remove_next);
    changing.write_sample(1.0, from_unix_time_ns(1_000_000));
    assert(removing.visits == 2 && removing.writes == 2);
    changing.teardown();

    // TODO: regular-series test returns once regular write_records() and rate-aware tick() are built
}

version (unittest)
package void test_record_stage(ref DeviceTable devices)
{
    import urt.time : from_unix_time_ns;

    static immutable DataFormat f64_held = DataFormat(ValueType.f64, SeriesKind.held);
    DataFormat text_held = DataFormat(ValueType.char_, SeriesKind.held);
    text_held.count = 0;
    DataFormat key_held = DataFormat(ValueType.u8, SeriesKind.held);
    key_held.count = 32;

    static SysTime ms(long t)
        => from_unix_time_ns(t * 1_000_000);

    Element* power, energy, label, key;
    {
        DeviceBuilder builder = devices.create("stage-test");
        power = builder.element("power", register_format(f64_held));
        energy = builder.element("energy", register_format(f64_held));
        label = builder.element("label", register_format(text_held));
        key = builder.element("key", register_format(key_held));
    }

    static struct Observer
    {
    nothrow @nogc:
        Element* power, energy;
        RecordStage* stage;
        double expect_power, expect_energy;
        double[8] seen;
        double previous;
        uint updates, records, gaps;

        void receive(ref const SampleUpdate update)
        {
            ++updates;
            if (update.event == SeriesEvent.gap)
            {
                ++gaps;
                return;
            }
            assert(power.latest_record.f64_ == expect_power && energy.latest_record.f64_ == expect_energy);
            previous = update.previous.isNull ? -1 : update.previous.asDouble;
            foreach (i; 0 .. update.count)
                seen[records++] = update.box(i).asDouble;
            if (stage)
                stage.clear();
        }

        void expect(double p, double e)
        {
            expect_power = p;
            expect_energy = e;
            updates = records = gaps = 0;
        }
    }
    Observer observer = Observer(power, energy);
    power.subscribe(&observer.receive);
    energy.subscribe(&observer.receive);

    RecordStage stage;
    static void hold(T)(ref RecordStage stage, Element* e, T v, long t)
    {
        Variant boxed = Variant(v);
        const(char)[] error = stage.add(e, boxed, ms(t));
        assert(error is null);
    }

    observer.expect(1, 10);
    begin_commit();
    power.write_sample(1.0, ms(1));
    energy.write_sample(10.0, ms(1));
    end_commit();

    // held records are visible nowhere, and dropping them leaves nothing behind
    uint swept;
    void count_swept(ref Element) nothrow @nogc { ++swept; }
    sweep_dirty(&count_swept);
    swept = 0;
    power.ensure_history();
    Cursor feed = power.open_series_cursor(1);
    observer.expect(1, 10);
    hold(stage, power, 2.0, 2);
    hold(stage, energy, 20.0, 2);
    assert(power.latest_record.f64_ == 1 && power.last_update == ms(1) && power.record_count == 1 && !feed.pending);
    assert(energy.latest_record.f64_ == 10 && !energy.has_history && observer.updates == 0);
    stage.clear();
    stage.publish();
    sweep_dirty(&count_swept);
    assert(observer.updates == 0 && swept == 0 && power.record_count == 1);

    // every element advances before any subscriber runs, each with one update carrying its slice;
    // a repeat of the current value records nothing, and an element without a store gains none
    Variant refused = Variant("volts");
    assert(stage.add(power, refused, ms(2)) == "incompatible value");
    hold(stage, power, 1.0, 2);
    hold(stage, power, 2.0, 3);
    hold(stage, power, 3.0, 3);
    hold(stage, label, "a label longer than a Variant embeds", 3);
    hold(stage, label, "b", 3);
    ubyte[32] bytes = 7;
    hold(stage, key, cast(const(void)[])bytes[], 3);
    hold(stage, energy, 30.0, 3);
    observer.expect(3, 30);
    observer.stage = &stage;    // a session may die under delivery; what it published is still lent
    stage.publish();
    observer.stage = null;
    assert(observer.updates == 2 && observer.records == 3);
    assert(power.record_count == 3 && power.last_update == ms(3) && !energy.has_history);
    assert(label.text_value == "b" && cast(const(ubyte)[])key.tail_record() == bytes[]);
    RecordBlock fed = feed.next(8);
    assert(fed.count == 2 && fed.get!double(0) == 2.0 && fed.get!double(1) == 3.0);
    power.close_series_cursor(feed);

    // inside a caller's scope the slices stay lent until that scope closes
    begin_commit();
    hold(stage, power, 4.0, 4);
    hold(stage, power, 5.0, 5);
    observer.expect(5, 30);
    stage.publish();
    hold(stage, power, 99.0, 99);
    stage.clear();
    assert(observer.updates == 0 && power.latest_record.f64_ == 5);
    assert(g_pending_updates[0].records.ptr is &g_lent.data[2]);
    end_commit();
    assert(observer.updates == 1 && observer.records == 2 && observer.seen[0] == 4 && observer.seen[1] == 5);
    assert(observer.previous == 3);

    // a gap keeps its place, and a value in the same millisecond still follows it
    Variant unknown;
    hold(stage, power, 6.0, 6);
    stage.add(power, unknown, ms(7));
    hold(stage, power, 7.0, 7);
    observer.expect(7, 30);
    stage.publish();
    assert(observer.updates == 3 && observer.gaps == 1 && power.latest_record.f64_ == 7);
    SysTime gap_start;
    assert(power.record_count == 7 && power.gap_before(6, gap_start) && gap_start == ms(7));

    // a local write made meanwhile lands at once; what the stage holds from before it is dropped
    hold(stage, power, 8.0, 8);
    hold(stage, power, 9.0, 10);
    observer.expect(50, 30);
    power.write_sample(50.0, ms(9));
    assert(observer.updates == 1);
    observer.expect(9, 30);
    stage.publish();
    assert(observer.updates == 1 && observer.records == 1 && observer.seen[0] == 9 && observer.previous == 50);
    assert(power.record_count == 9);

    // an armed element takes its store and enlists on publish; a slice past the bucket and the
    // ceiling evicts as any write does, and a lapped cursor says so
    power.retention(0, 300);
    Cursor lapped = power.open_series_cursor(ulong.max, true);
    ulong before = power.record_count;
    energy.sync_arm();
    foreach (i; 0 .. 200)
        hold(stage, power, 100.0 + i, 100 + i);
    hold(stage, energy, 31.0, 100);
    power.unsubscribe(&observer.receive);
    sweep_dirty(&count_swept);
    swept = 0;
    observer.expect(299, 31);
    stage.publish();
    foreach (i; 200 .. 600)
        hold(stage, power, 100.0 + i, 100 + i);
    sweep_dirty(&count_swept);
    assert(swept == 2 && energy.has_history && energy.record_count == 2);
    stage.publish();
    assert(power.record_count == before + 600 && power.latest_record.f64_ == 699);
    RecordBlock late = lapped.next(1);
    assert(late.lost && late.get!double(0) == 100.0 + late.lost);
    power.close_series_cursor(lapped);
    energy.sync_disarm();

    // a run past what its count holds goes on in another
    before = power.record_count;
    foreach (i; 0 .. 70_000)
        hold(stage, power, 700.0 + i, 700 + i);
    hold(stage, label, "stale", 2);
    hold(stage, label, "after a stale one", 700);
    stage.publish();
    assert(power.record_count == before + 70_000 && power.latest_record.f64_ == 70_699 && label.text_value == "after a stale one");

    // times that step back inside a stage all land, across a gap too, and a record from before it began does not
    before = power.record_count;
    hold(stage, power, 1.0, 100_000);
    stage.publish();
    static immutable long[6] walk = [99_000, 100_100, 100_050, 100_020, 100_010, 100_200];
    foreach (i, t; walk)
    {
        if (i == 4)
            stage.add(power, unknown, ms(100_100));
        hold(stage, power, 2.0 + i, t);
    }
    stage.publish();
    assert(power.record_count == before + 6 && power.latest_record.f64_ == 7 && power.last_update == ms(100_200));
    foreach (i, t; walk[1 .. $])
    {
        RecordBlock landed = power.read_records(before + 1 + i, 1);
        assert(landed.get!double(0) == 3.0 + i && landed.time(0) == ms(t));
    }
    assert(power.gap_before(before + 4, gap_start) && gap_start == ms(100_100));

    // cut short by a failed allocation: history keeps a prefix, a scalar ends at its newest value, and text and wide values at none
    static immutable long[4] apart = [200_000, 200_001, 9_000_000, 200_002];
    label.ensure_history();
    before = power.record_count;
    ulong labels = label.record_count;
    static immutable string[4] words = ["one", "two", "three", "four"];
    power.subscribe(&observer.receive);
    observer.expect(4, 31);
    foreach (i, t; apart)
        hold(stage, power, 1.0 + i, t);
    foreach (i, t; apart)
        hold(stage, label, words[i], t);
    key.ensure_history();
    ubyte[32] other = 8;
    hold(stage, key, cast(const(void)[])other[], apart[2]);
    g_fail_bucket_alloc = true;
    stage.publish();
    g_fail_bucket_alloc = false;
    assert(power.record_count == before + 2 && power.latest_record.f64_ == 4 && power.last_update == ms(200_002));
    assert(observer.records == 4 && observer.seen[0 .. 4] == [1.0, 2.0, 3.0, 4.0]);
    assert(label.record_count == labels + 2 && !label.has_value && label.last_update == ms(200_001));
    assert(stage.failed && !key.has_value && key.last_update == ms(3));
    // only a lost value is admitted at the last update, until something lands or the source reports a gap
    assert(label.admits(ms(200_001)) && !label.admits(ms(200_000)) && key.admits(ms(3)) && !power.admits(ms(200_002)));
    label.invalidate(ms(200_001));
    assert(!label.admits(ms(200_001)) && label.admits(ms(200_002)));
    // sent again, what was lost lands
    stage.clear();
    hold(stage, label, words[3], 200_002);
    hold(stage, key, cast(const(void)[])other[], apart[2]);
    stage.publish();
    assert(!stage.failed && label.text_value == "four" && cast(const(ubyte)[])key.tail_record() == other[]);
    hold(stage, power, 4.0, 200_003);
    stage.publish();
    assert(power.record_count == before + 3 && observer.records == 5);

    // out of memory while holding: all of it goes, whichever element met the shortage
    hold(stage, energy, 40.0, 300_000);
    g_fail_stage_alloc = true;
    for (uint i; !stage.failed; ++i)
    {
        assert(i < 100);
        hold(stage, power, 41.0 + i, 300_000 + i);
    }
    g_fail_stage_alloc = false;
    stage.publish();
    assert(stage.failed && observer.records == 5 && energy.latest_record.f64_ == 31 && power.latest_record.f64_ == 4);
    stage.clear();
    power.unsubscribe(&observer.receive);

    // an element that dies or changes format loses its own records and nobody else's
    hold(stage, label, "stale", 10_000_000);
    hold(stage, power, 1.0, 10_000_000);
    hold(stage, energy, 32.0, 10_000_000);
    label.format = register_format(f64_held);
    EID dead = power.eid;
    power.teardown();
    devices.container(dead.container).element_ids.release(dead.index);
    observer.expect(0, 32);
    energy.unsubscribe(&observer.receive);
    stage.publish();
    assert(!label.has_value && energy.latest_record.f64_ == 32);
    assert(!g_lent);
    sweep_dirty(&count_swept);
}

unittest
{
    static struct Watcher
    {
        Element* seen;
        ElementLifecycleEvent seen_event;
        void handler(Element* el, ElementLifecycleEvent event) nothrow @nogc
        {
            seen = el;
            seen_event = event;
        }
    }
    Element e;
    Watcher w;
    register_element_lifecycle_handler(&w.handler);
    signal_element_lifecycle(&e, ElementLifecycleEvent.created);
    assert(w.seen is &e && w.seen_event == ElementLifecycleEvent.created);
    signal_element_lifecycle(&e, ElementLifecycleEvent.destroyed);
    assert(w.seen_event == ElementLifecycleEvent.destroyed);
    _on_element_lifecycle.popBack();
}
