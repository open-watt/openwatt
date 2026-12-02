module manager.record;

// Element history recording. A Recorder walks the device tree and attaches a
// RecordStream to every element whose data-model path matches its filter. The
// Element's typed SeriesStore is the live source and an ows container extends
// that history on disk.
// Graph queries convert numeric records to doubles and normalise quantities to
// base SI scale. The container itself retains the element's typed records.

import urt.array;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.base;
import manager.collection;
import manager.component;
import manager.console;
version (cli) import manager.console.bitmap;
import manager.console.command : CommandState, CommandCompletionState;
version (cli) import manager.console.graph;
version (cli) import manager.console.live_view;
import manager.device;
import manager.element;
import manager.features : has;
import manager.ows;
import manager.plugin;

nothrow @nogc:


alias log = Log!"record";

// The query boundary: history is typed, but graphs and reduced sync ranges consume
// numbers, so queries normalise to (unix ns, double) and quantities to base SI scale.
struct Sample
{
    ulong time;   // unix ns
    double value = 0;
}

enum QueryMode : ubyte
{
    raw,    // mean per time bucket, stamped with the bucket's last real time
    graph,  // time-weighted sample-and-hold per bucket, with the value held at
            // the left edge seeded as the first point (for line/area charts)
}

struct RecordStream
{
nothrow @nogc:

    Recorder owner;
    Element* element;       // TODO: key by EID when element destruction lands (see manager.element header)
    SeriesContainer container;
    String path;            // data-model path: "device.component.element"
    size_t flush_pos;       // buckets below this are on disk

    this(this) @disable;

    // the open tail seals once it ages past this, so slow series still reach disk in
    // bounded time; fast series roll by capacity well before it
    enum tail_flush_age = 5 * 60_000_000UL;  // usecs

    void flush()
    {
        Element* e = element;

        const(DataFormat)* f = e.data_format;
        if (!container_serialisable(*f))
            return; // stays in RAM; user/domain series wait on name binding and clock anchors

        SeriesStore* h = e.ensure_history();
        if (!container.is_open)
        {
            if (!container.open_(owner.make_filename(path[], ".ows")[], *h))
                return; // disk trouble; sealed buckets stay resident, retry next flush
            flush_pos = 0;  // adopted buckets carry their offsets; the loop walks past them
        }
        container.flush_end();  // a held end with no successor to carry it retries here

        ulong now = unixTimeNs(getSysTime()) / 1000;
        while (flush_pos < h.buckets.length)
        {
            Bucket* b = h.buckets[flush_pos];
            if (!b.sealed)
            {
                // sealing the tail makes the element roll a fresh bucket on its next write
                if (!b.count || now - b.first_tick < tail_flush_age || !h.seal(b))
                    break;
            }
            if (b.count && !b.file_offset && !container.append(b))
                break; // disk trouble; retry next flush
            ++flush_pos;
        }
    }

    // ship what is pending, then release the store's backing reference and close the file
    void reset_container()
    {
        if (!container.is_open)
            return;
        flush();
        if (element.has_history)
            element.ensure_history().detach_container();
        container.close_();
        flush_pos = 0;
    }

    void close()
    {
        if (container.is_open)
        {
            // seal the tail so its records reach disk with the container
            SeriesStore* h = element.ensure_history();
            if (h.buckets.length && !h.buckets[$-1].sealed && h.buckets[$-1].count)
                h.seal(h.buckets[$-1]);
        }
        reset_container();
    }
}

// Sample-and-hold interval downsampler for graphs. Each emitted point is the
// time-weighted mean value over one visible time bucket, which avoids the
// aliasing/jitter caused by picking or averaging only change events.
struct GraphIntervalSampler
{
nothrow @nogc:

    Array!Sample* sink;
    ulong from;
    ulong to;
    ulong bucket_width;

    void seed(ref const Sample s)
    {
        _last_time = from;
        _last_value = s.value;
        _has_value = true;
        _seeded = true;
    }

    void put(ref const Sample s)
    {
        if (!bucket_width)
        {
            *sink ~= s;
            return;
        }

        ulong t = s.time;
        if (t < from)
            return;
        if (t > to)
            t = to;

        if (_has_value)
            accumulate(_last_time, t, _last_value);

        _last_time = t;
        _last_value = s.value;
        _has_value = true;
    }

    void finish()
    {
        if (!bucket_width)
            return;
        if (_has_value)
            accumulate(_last_time, to, _last_value);
        emit();
    }

private:
    ulong _bucket = ulong.max;
    ulong _bucket_time;
    double _sum;
    ulong _duration;
    ulong _last_time;
    double _last_value;
    bool _has_value;
    bool _seeded;
    bool _emitted;

    void accumulate(ulong start, ulong end, double value)
    {
        if (end <= start)
            return;
        if (start < from)
            start = from;
        if (end > to)
            end = to;

        while (start < end)
        {
            ulong b = (start - from) / bucket_width;
            if (b != _bucket)
            {
                emit();
                _bucket = b;
                ulong bucket_start = from + b * bucket_width;
                _bucket_time = (_seeded || _emitted || start <= bucket_start)
                    ? bucket_start : start;
            }

            ulong bucket_end = from + (b + 1) * bucket_width;
            ulong stop = end < bucket_end ? end : bucket_end;
            ulong dt = stop - start;
            _sum += value * cast(double)dt;
            _duration += dt;
            start = stop;
        }
    }

    void emit()
    {
        if (!_duration)
            return;
        *sink ~= Sample(_bucket_time, _sum / cast(double)_duration);
        _sum = 0;
        _duration = 0;
        _emitted = true;
    }
}


// the mean of each span [from + k * width, from + (k + 1) * width) up to to holding numeric records, from span k on, stamped with its last record's time
uint mean_spans(Element* e, ulong from, ulong to, ulong width, ulong k, Sample[] means)
{
    ulong start = from + k * width;
    ulong idx = e.index_for_time(from_unix_time_ns(start));
    if (idx == ulong.max)
        return 0;
    Cursor c = e.open_series_cursor(idx);
    scope (exit) e.close_series_cursor(c);   // drops the raws the walk reconstituted
    uint n, count;
    ulong span, last;
    double sum = 0;
    walk: for (RecordBlock blk = c.next(256); blk.count; blk = c.next(256))
    {
        foreach (i; 0 .. blk.count)
        {
            ulong t = unixTimeNs(blk.time(i));
            if (t < start)
                continue;
            if (t > to)
                break walk;
            double v;
            Variant val = blk.box(i);
            if (!sample_to_double(val, v))
                continue;
            if (count && (t - from) / width != span)
            {
                means[n++] = Sample(last, sum / count);
                if (n == means.length)
                    return n;
                sum = 0;
                count = 0;
            }
            span = (t - from) / width;
            sum += v;
            last = t;
            ++count;
        }
    }
    if (count)
        means[n++] = Sample(last, sum / count);
    return n;
}

// Serves whatever coverage exists; partial coverage is answered as partial.
void query_local(Element* e, ulong from, ulong to, uint max_points, QueryMode mode, ref Array!Sample result)
{
    ulong bucket_width = max_points ? (to - from) / max_points + 1 : 0;
    if (mode == QueryMode.raw)
    {
        Sample[64] means = void;
        ulong width = bucket_width ? bucket_width : 1;
        for (ulong k = 0; ; )
        {
            uint n = mean_spans(e, from, to, width, k, means[]);
            result ~= means[0 .. n];
            if (n < means.length)
                return;
            k = (means[n - 1].time - from) / width + 1;
        }
    }

    Array!Sample local;
    ulong idx = e.index_for_time(from_unix_time_ns(from));
    if (idx != ulong.max)
    {
        Cursor c = e.open_series_cursor(idx);
        for (;;)
        {
            RecordBlock blk = c.next(256);
            if (blk.count == 0)
                break;
            bool past = false;
            foreach (i; 0 .. blk.count)
            {
                ulong t = unixTimeNs(blk.time(i));
                if (t > to)
                {
                    past = true;
                    break;
                }
                double v;
                Variant val = blk.box(i);
                if (sample_to_double(val, v))
                    local ~= Sample(t, v);
            }
            if (past)
                break;
        }
        e.close_series_cursor(c);   // drops the raws the walk reconstituted
    }

    Sample held;
    bool has_held = false;
    foreach (ref const Sample s; local[])
    {
        if (s.time >= from)
            break;
        held = s;
        has_held = true;
    }
    ulong hold_limit = bucket_width ? bucket_width : to - from;
    has_held = has_held && from - held.time <= hold_limit;

    if (!bucket_width)
    {
        if (has_held)
            result ~= Sample(from, held.value);
        foreach (ref const Sample s; local[])
        {
            if (s.time < from)
                continue;
            if (s.time > to)
                break;
            result ~= s;
        }
        return;
    }
    GraphIntervalSampler g;
    g.sink = &result;
    g.from = from;
    g.to = to;
    g.bucket_width = bucket_width;
    if (has_held)
        g.seed(held);
    foreach (ref const Sample s; local[])
    {
        if (s.time < from)
            continue;
        if (s.time > to)
            break;
        g.put(s);
    }
    g.finish();
}


unittest
{
    import urt.time : from_unix_time_ns;

    // query_local serves directly from typed Element history.
    static immutable DataFormat qfmt = DataFormat(ValueType.f64, SeriesKind.held);
    Element en;
    en.format = register_format(qfmt);
    en.ensure_history();
    Array!Sample result;
    query_local(&en, 0, 6_000_000, 0, QueryMode.raw, result);
    query_local(&en, 0, 6_000_000, 4, QueryMode.graph, result);
    assert(result.empty && en.record_count == 0);
    foreach (i; 0 .. 6)
        en.write_sample(i * 10.0, from_unix_time_ns((i + 1) * 1_000_000UL));

    query_local(&en, 4_000_000, 5_000_000, 0, QueryMode.raw, result);
    assert(result.length == 2 && result[0].time == 4_000_000 && result[0].value == 30);
    result.clear();
    query_local(&en, 0, 6_000_000, 0, QueryMode.raw, result);
    assert(result.length == 6 && result[0].time == 1_000_000 && result[0].value == 0);
    result.clear();
    query_local(&en, 3_500_000, 6_000_000, 0, QueryMode.graph, result);
    assert(result[0].time == 3_500_000 && result[0].value == 20);
    en.teardown();

    // reduced: the mean of each span, stamped with its last record time, resumed span by span
    Element spans;
    spans.format = register_format(qfmt);
    spans.ensure_history();
    spans.write_sample(1.0, from_unix_time_ns(1_000_000));
    spans.write_sample(3.0, from_unix_time_ns(5_000_000));
    spans.write_sample(10.0, from_unix_time_ns(12_000_000));
    spans.write_sample(20.0, from_unix_time_ns(31_000_000));
    Sample[1] one;
    assert(mean_spans(&spans, 0, 30_000_000, 10_000_000, 0, one[]) == 1 && one[0].time == 5_000_000 && one[0].value == 2);
    assert(mean_spans(&spans, 0, 30_000_000, 10_000_000, 1, one[]) == 1 && one[0].time == 12_000_000 && one[0].value == 10);
    assert(mean_spans(&spans, 0, 30_000_000, 10_000_000, 2, one[]) == 0);
    spans.teardown();

    // sample-and-hold: time-weighted mean per bucket, seeded at the left edge
    Array!Sample bucketed;
    GraphIntervalSampler graph_agg;
    graph_agg.sink = &bucketed;
    graph_agg.from = 0;
    graph_agg.to = 100;
    graph_agg.bucket_width = 25;
    Sample seed = Sample(0, 10);
    graph_agg.seed(seed);
    graph_agg.put(Sample(40, 20));
    graph_agg.put(Sample(90, 30));
    graph_agg.finish();
    assert(bucketed.length == 4);
    assert(bucketed[0].time == 0);
    assert(bucketed[3].time == 75);
}

static if (has!"fs")
unittest
{
    import urt.file : delete_file;
    import urt.time : from_unix_time_ns;

    // a tail that cannot seal stays out of the container rather than being written as an image
    static immutable DataFormat f64_held = DataFormat(ValueType.f64, SeriesKind.held);
    enum path = "record_seal_unittest.tmp";
    delete_file(path);

    Element e;
    e.format = register_format(f64_held);
    SeriesStore* h = e.ensure_history();
    e.write_sample(1.0, from_unix_time_ns(1_000));

    RecordStream rs;
    rs.element = &e;
    assert(rs.container.open_(path, *h));
    g_fail_seal = true;
    rs.flush();
    g_fail_seal = false;
    assert(!h.buckets[0].sealed && !h.buckets[0].file_offset && rs.flush_pos == 0);

    rs.flush();
    assert(h.buckets[0].sealed && h.buckets[0].file_offset && rs.flush_pos == 1);

    rs.container.close_();
    h.container = null;
    e.teardown();
    delete_file(path);
}


final class Recorder : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("dir", dir),
                                 Prop!("filter", filter));
nothrow @nogc:

    ~this() {}

    enum type_name = "recorder";
    enum path = "/record";
    enum collection_id = CollectionType.recorder;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!Recorder, id, flags);
    }

    // Properties

    final const(char)[] dir() const pure
        => _dir[];
    final void dir(const(char)[] value)
    {
        if (_dir[] == value)
        {
            mark_assigned!(typeof(this), "dir")();
            return;
        }
        _dir = value.make_string();
        mark_set!(typeof(this), "dir")();

        // No restart: each stream detaches its store from the old file and the next
        // flush reopens (and re-adopts) under the new directory.
        if (running)
        {
            import urt.file : create_directory;
            create_directory(_dir[]);
            foreach (rs; _streams.values)
                rs.reset_container();
        }
    }

    final const(char)[] filter() const pure
        => _filter[];
    final void filter(const(char)[][] value...)
    {
        MutableString!0 joined;
        foreach (i, pattern; value)
        {
            if (i)
                joined ~= ',';
            joined ~= pattern;
        }
        if (_filter[] == joined[])
        {
            mark_assigned!(typeof(this), "filter")();
            return;
        }
        _filter = joined[].make_string();
        mark_set!(typeof(this), "filter")();

        if (running)
        {
            drop_unmatched();
            scan();
        }
    }

    // API

    final RecordStream* find_stream(const(char)[] path)
    {
        if (RecordStream** rs = path in _streams)
            return *rs;
        return null;
    }

    final int opApply(scope int delegate(ref RecordStream) nothrow @nogc dg)
    {
        foreach (rs; _streams.values)
            if (auto r = dg(*rs))
                return r;
        return 0;
    }

protected:

    override bool validate() const pure
        => !_dir.empty;

    override CompletionStatus startup()
    {
        import urt.file : create_directory;
        create_directory(_dir[]); // best effort; the db warns if writes later fail
        scan();
        _last_scan = getTime();
        if (_filter.empty)
            log.info("recorder '", name, "': no filter, recording nothing");
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        foreach (rs; _streams.values)
            release(rs);
        _streams.clear();
        return CompletionStatus.complete;
    }

    override void update()
    {
        MonoTime now = getTime();

        // elements are created via several paths with no common creation hook,
        // so sweep the device tree for new arrivals
        if (now - _last_scan >= 1.seconds)
        {
            scan();
            _last_scan = now;
        }

        foreach (rs; _streams.values)
            rs.flush();
    }

private:
    String _dir = StringLit!"records";
    String _filter;

    Map!(const(char)[], RecordStream*) _streams; // keyed by the stream's own path string
    MonoTime _last_scan;

    // a leading '!' excludes, and an exclusion vetoes regardless of where it sits in the list
    bool matches(const(char)[] path)
    {
        import urt.string : wildcard_match;

        bool included = false;
        const(char)[] rest = _filter[];
        while (!rest.empty)
        {
            const(char)[] tok = rest.split!',';
            if (tok.empty)
                continue;
            if (tok[0] == '!')
            {
                if (wildcard_match(tok[1 .. $], path))
                    return false;
            }
            else if (!included && wildcard_match(tok, path))
                included = true;
        }
        return included;
    }

    void scan()
    {
        Array!(Element*) elements;
        const(char)[] rest = _filter[];
        while (!rest.empty)
        {
            const(char)[] tok = rest.split!',';
            if (!tok.empty && tok[0] != '!')
                g_app.find_elements(tok, elements);
        }

        char[256] buf = void;
        foreach (e; elements[])
        {
            ptrdiff_t len = e.full_path(buf);
            if (len <= 0 || len > buf.length)
                continue;
            const(char)[] path = buf[0 .. len];
            if (path !in _streams && matches(path))
                attach(e, path);
        }
    }

    void drop_unmatched()
    {
        Array!(RecordStream*) dropped;
        foreach (rs; _streams.values)
            if (!matches(rs.path[]))
                dropped ~= rs;
        foreach (rs; dropped[])
        {
            _streams.remove(rs.path[]);
            release(rs);
        }
    }

    void release(RecordStream* rs)
    {
        rs.close(); // seals the tail and ships what is still pending
        free(rs);
    }

    void attach(Element* e, const(char)[] path)
    {
        RecordStream* rs = alloc!RecordStream();
        rs.owner = this;
        rs.element = e;
        rs.path = path.make_string();
        _streams.insert(rs.path[], rs);
        // the element self-captures; the first flush ships its standing history
    }

    String make_filename(const(char)[] path, const(char)[] ext = ".ows")
    {
        MutableString!0 fn;
        fn.append(_dir[], '/');
        foreach (char c; path)
        {
            if (c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' ||
                c == '"' || c == '<' || c == '>' || c == '|')
                fn ~= '_';
            else
                fn ~= c;
        }
        fn ~= ext;
        return fn[].make_string();
    }
}


struct SeriesFetch
{
nothrow @nogc:

    Array!String labels;        // path label per series
    Array!(Array!Sample) data;  // per-series samples
    ulong t0, t1;
    uint max_points;
    QueryMode mode;

    void begin(RecordModule* mod, scope const(char)[][] paths, ulong t0, ulong t1, uint max_points, QueryMode mode)
    {
        reset();
        this.t0 = t0;
        this.t1 = t1;
        this.max_points = max_points;
        this.mode = mode;

        Array!(RecordStream*) streams;
        mod.find_streams(paths, streams);
        uint n = cast(uint)streams.length;
        labels.resize(n);
        data.resize(n);
        foreach (i; 0 .. n)
        {
            RecordStream* rs = streams[i];
            labels[][i] = rs.path;
            data[][i].clear();
            query_local(rs.element, t0, t1, max_points, mode, data[][i]);
        }
    }

    void reset()
    {
        labels.clear();
        data.clear();
    }
}


version (cli)
{
    // Render already-fetched series into terminal lines. `panels` mode renders one
    // chart per series, stacked vertically with a shared time range.
    void render_fetch(ref Array!(MutableString!0) lines, ref SeriesFetch f, uint cols, uint rows, ref GraphOptions opt)
    {
        lines.clear();
        uint n = cast(uint)f.labels.length;
        if (n == 0)
        {
            lines.pushBack() ~= "no record streams match";
            return;
        }

        Array!(GraphSeries!Sample) series;
        foreach (i; 0 .. n)
            series ~= GraphSeries!Sample(f.data[][i][], 0, f.labels[][i][]);

        if (opt.mode == GraphMode.panels && n > 1)
        {
            uint per = rows / n;
            if (per < 5)
            {
                lines.pushBack() ~= "graph: too many panels for the area";
                return;
            }

            Array!(MutableString!0) sub;
            foreach (i; 0 .. n)
            {
                bool last_panel = i + 1 == n;
                uint panel_rows = per - 1 + (last_panel ? rows % n : 0);
                Pixel c = graph_palette[i % graph_palette.length];

                ref MutableString!0 title = lines.pushBack();
                title.append("\x1b[38;2;", (c >> 16) & 0xFF, ';', (c >> 8) & 0xFF, ';', c & 0xFF, 'm');
                append_utf8(title, 0x25A0);
                title.append("\x1b[0m ", f.labels[][i][]);

                GraphOptions po = opt;
                po.mode = GraphMode.overlay;
                po.legend = false;
                po.x_axis = last_panel;
                po.color = c;
                render_graph(sub, series[i].samples, f.t0, f.t1, cols, panel_rows, po);
                foreach (ref l; sub[])
                    lines ~= l.move;
            }
            return;
        }

        render_graph(lines, series[], f.t0, f.t1, cols, rows, opt);
    }
}


// Record commands still arrive as CommandState because that is the console's contract,
// but the fetch is synchronous, so the first update() renders and finishes.
abstract class RecordFetchCommand : CommandState
{
nothrow @nogc:

    ~this() {}

    SeriesFetch fetch;

    this(Session session)
    {
        super(session, null);
    }

    final override CommandCompletionState update()
    {
        if (_cancel)
        {
            fetch.reset();
            return CommandCompletionState.cancelled;
        }
        render();
        return CommandCompletionState.finished;
    }

    final override void request_cancel()
    {
        _cancel = true;
    }

    abstract void render();

private:
    bool _cancel;
}


final class RecordQueryCommand : RecordFetchCommand
{
nothrow @nogc:

    ~this() {}

    this(Session session, const(char)[] path)
    {
        super(session);
        _path = path.make_string();
    }

    override void render()
    {
        if (fetch.labels.length == 0)
        {
            session.write_line("No record stream for '", _path[], "'");
            return;
        }
        foreach (ref s; fetch.data[][0][])
            session.write_line(getDateTime(from_unix_time_ns(s.time)), "  ", s.value);
        session.write_line(fetch.data[][0].length, " samples");
    }

private:
    String _path;
}


version (cli)
{
    final class RecordGraphCommand : RecordFetchCommand
    {
    nothrow @nogc:

        ~this() {}

        this(Session session, uint cols, uint rows, GraphOptions opt)
        {
            super(session);
            _cols = cols;
            _rows = rows;
            _opt = opt;
        }

        override void render()
        {
            Array!(MutableString!0) lines;
            render_fetch(lines, fetch, _cols, _rows, _opt);
            foreach (ref l; lines[])
                session.write_line(l[]);
        }

    private:
        uint _cols, _rows;
        GraphOptions _opt;
    }
}


struct RecordModule
{
    mixin DeclareStaticModule!"record";
    static __gshared RecordModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.console.register_collection!Recorder();
        g_app.console.register_command!(query_cmd, "query")("/record", &this);
        version (cli)
            g_app.console.register_command!(graph_cmd, "graph")("/record", &this);
    }

    void update()
    {
        Collection!Recorder().update_all();
    }

    RecordStream* find_stream(const(char)[] path)
    {
        foreach (rec; Collection!Recorder().values)
        {
            if (RecordStream* rs = rec.find_stream(path))
                return rs;
        }
        return null;
    }

    import urt.meta.nullable;

    // expand element path patterns (wildcards and comma-lists allowed) into
    // record streams; capped at the graph palette size
    void find_streams(scope const(char)[][] patterns, ref Array!(RecordStream*) result)
    {
        static void add_unique(ref Array!(RecordStream*) arr, RecordStream* rs)
        {
            foreach (e; arr[])
                if (e is rs)
                    return;
            arr ~= rs;
        }

        Array!(Element*) elements;
        foreach (pattern; patterns)
        {
            const(char)[] rest = pattern;
            while (!rest.empty)
            {
                const(char)[] tok = rest.split!',';
                if (!tok.empty)
                    g_app.find_elements(tok, elements);
            }
        }

        char[256] buf = void;
        foreach (e; elements[])
        {
            ptrdiff_t len = e.full_path(buf);
            if (len <= 0 || len > buf.length)
                continue;
            if (RecordStream* rs = find_stream(buf[0 .. len]))
                add_unique(result, rs);
        }
        version (cli)
            if (result.length > graph_palette.length)
                result.resize(graph_palette.length);
    }

    version (cli)
    {
        // /record/graph path=<elem>[,<elem>...] [last=][from=][to=] [mode=] [style=] [height=] [live=yes]
        CommandState graph_cmd(Session session, const(char)[][] path, Nullable!Duration last,
                               Nullable!SysTime from, Nullable!SysTime to, Nullable!GraphMode mode,
                               Nullable!bool live, Nullable!GraphStyle style, Nullable!uint height)
        {
            GraphOptions opt;
            if (style)
                apply_style(opt, style.value);
            if (mode)
                opt.mode = mode.value;

            if (live && live.value)
            {
                Duration span = last ? last.value : 120.seconds;
                Array!String paths;
                foreach (p; path)
                    paths ~= p.make_string();
                return alloc!GraphViewState(session, &this, paths.move, span, opt, height ? height.value : 0);
            }

            ulong t1 = unixTimeNs(to ? to.value : getSysTime());
            ulong span_ns = cast(ulong)(last ? last.value : 3600.seconds).as!"nsecs";
            ulong t0 = from ? unixTimeNs(from.value) : (t1 > span_ns ? t1 - span_ns : 0);

            uint w = session.width();
            if (w == 0)
                w = 80;
            uint h = height ? height.value : 16;

            auto cmd = alloc!RecordGraphCommand(session, w, h, opt);
            cmd.fetch.begin(&this, path, t0, t1, w * 2, QueryMode.graph);
            return cmd;
        }
    }

    CommandState query_cmd(Session session, const(char)[] path, Nullable!Duration last, Nullable!uint max)
    {
        ulong now = unixTimeNs(getSysTime());
        ulong span = cast(ulong)(last ? last.value : 3600.seconds).as!"nsecs";
        uint max_points = max ? max.value : 24;

        auto cmd = alloc!RecordQueryCommand(session, path);
        cmd.fetch.begin(&this, (&path)[0 .. 1], now > span ? now - span : 0, now, max_points, QueryMode.raw);
        return cmd;
    }
}


version (cli)
{
    // Live graph: re-fetches a sliding [now - span, now] window a few times a
    // second, so short spans scroll in realtime. +/- halve/double the span.
    final class GraphViewState : LiveViewState
    {
        import urt.mem.temp : tconcat;
        import manager.console.command : CommandCompletionState;
    nothrow @nogc:

        ~this() {}

        this(Session session, RecordModule* mod, Array!String paths, Duration span, GraphOptions opt, uint height)
        {
            super(session, null, height ? LiveViewMode.inline_ : LiveViewMode.fullscreen);
            _mod = mod;
            _paths = paths.move;
            _span = span;
            _opt = opt;
            _height = height;
        }

        override uint content_height()
            => cast(uint)_lines.length;

        override void render_content(uint offset, uint count, uint width)
        {
            foreach (i; offset .. offset + count)
            {
                session.write_output("\r", false);
                if (i < _lines.length)
                    session.write_output(_lines[i][], false);
                session.write_output("\x1b[K\r\n", false);
            }
        }

    protected:
        override bool continuous_redraw()
            => false;

        override void poll()
        {
            if (_last_build && getTime() - _last_build < 250.msecs)
                return;
            start_fetch();
            build_lines();
            request_redraw();
            _last_build = getTime();
        }

        override bool handle_key(const(char)[] seq)
        {
            if (seq[] == "+" || seq[] == "=")
            {
                if (_span > 10.seconds)
                {
                    _span = (_span.as!"msecs" / 2).msecs;
                    start_fetch();
                }
                return true;
            }
            if (seq[] == "-")
            {
                if (_span < 86_400.seconds)
                {
                    _span = (_span.as!"msecs" * 2).msecs;
                    start_fetch();
                }
                return true;
            }
            return false;
        }

        override const(char)[] status_text()
        {
            const(char)[] first = _paths.length ? _paths[0][] : null;
            if (_paths.length > 1)
                return tconcat(first, " +", _paths.length - 1, " | span=", _span, " | +/- zoom");
            return tconcat(first, " | span=", _span, " | +/- zoom");
        }

    private:
        RecordModule* _mod;
        Array!String _paths;
        Duration _span;
        GraphOptions _opt;
        uint _height;
        uint _cols, _rows;
        MonoTime _last_build;
        SeriesFetch _fetch;
        Array!(MutableString!0) _lines;

        void start_fetch()
        {
            uint w = session.width();
            uint h = session.height();
            if (w == 0)
                w = 80;
            if (h == 0)
                h = 24;
            _cols = w;
            _rows = _height ? _height : (h > 2 ? h - 1 : 1);

            ulong t1 = unixTimeNs(getSysTime());
            ulong span_ns = cast(ulong)_span.as!"nsecs";
            ulong t0 = t1 > span_ns ? t1 - span_ns : 0;

            Array!(const(char)[]) pats;
            foreach (ref p; _paths[])
                pats ~= p[];
            _fetch.begin(_mod, pats[], t0, t1, _cols * 2, QueryMode.graph);
        }

        void build_lines()
        {
            GraphOptions po = _opt;
            render_fetch(_lines, _fetch, _cols, _rows, po);
        }
    }
}
