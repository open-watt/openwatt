module protocol.http.capture;

version (http_binding):

import urt.array;
import urt.conv;
import urt.format.json;
import urt.lifetime : move;
import urt.string;

nothrow @nogc:


enum max_token = 128;   // the longest a value may be written, unless it is text

// Captures the values at a set of paths from a JSON document as it arrives. Everything else is read past
// without being kept, so it holds no more than the cap of each path.
struct JsonCapture
{
nothrow @nogc:

    @disable this(this);

    struct Value
    {
        JsonEvent type;     // begin_object or begin_array for a container; none if the path has no value
        bool truncated;     // the string was longer than its cap
        Array!char text;    // a string's characters, or a number or boolean as written

    private:
        uint cap;
        uint index;         // elements seen of the array it is inside
        ushort first;       // its segments
        ubyte count;
        ubyte level;        // how many containers on its path are open
        bool here;          // the next value is on its path
        bool done;
        bool open;          // its string is still arriving
    }

    inout(Value)[] values() inout pure
        => _values[];

    // path and member then say where the value is
    void add(size_t cap)
    {
        ref Value v = _values.pushBack();
        v.cap = cast(uint)cap;
        v.first = cast(ushort)_segments.length;
    }

    // "a.b[2].c"; the text must outlive the capture, as must a member's name
    void path(const(char)[] text)
    {
        while (!text.empty)
        {
            const(char)[] segment = text.split!('.', false, false);
            size_t bracket = segment.findFirst('[');
            if (bracket > 0)
                member(segment[0 .. bracket]);
            while (bracket < segment.length)
            {
                segment = segment[bracket + 1 .. $];
                size_t taken;
                ulong index = segment.parse_uint_with_base(&taken);
                extend(Segment(null, taken && index < no_element ? cast(uint)index : no_element));
                bracket = segment.findFirst('[');
            }
        }
    }

    void member(const(char)[] name)
    {
        if (name.empty)
            return;
        extend(Segment(name));
        if (name.length > _key.length)
            _key.resize(name.length);
    }

    bool active() const pure
        => _active;

    void begin()
    {
        foreach (ref v; _values[])
        {
            v.type = JsonEvent.none;
            v.truncated = v.here = v.done = v.open = false;
            v.text.clear();
            v.index = 0;
            v.level = 0;
        }
        _reader = JsonStreamReader(_carry[]);
        _name = JsonText(_key[]);
        _failed = _in_object = _in_string = false;
        _active = true;
    }
    void end()
    {
        foreach (ref v; _values[])
            Array!char freed = v.text.move;
        _active = false;
    }

    // both return false once the document is known to be malformed
    bool feed(const(char)[] chunk)
    {
        if (_failed)
            return false;
        _reader.feed(chunk);
        return read() != JsonEvent.error;
    }
    bool finish()
    {
        _reader.finish();
        return read() == JsonEvent.eof;
    }

private:
    enum uint no_element = uint.max;

    struct Segment
    {
        const(char)[] name; // null for an array element
        uint index;
    }

    Array!Value _values;
    Array!Segment _segments;
    Array!char _key;        // as long as the longest name; a longer key matches nothing
    JsonText _name;
    JsonStreamReader _reader;
    char[max_token + 1] _carry = void;
    bool _active;
    bool _failed;
    bool _in_object;
    bool _in_string;

    void extend(Segment segment)
    {
        ref Value v = _values.back();
        if (v.count == ubyte.max)
            return;
        ++v.count;
        _segments ~= segment;
    }

    JsonEvent read()
    {
        while (!_failed)
        {
            JsonEvent e = _reader.next();
            switch (e)
            {
                case JsonEvent.none:
                case JsonEvent.eof:
                    return e;

                case JsonEvent.key:
                    if (!_name.append(_reader.text))
                        _failed = true;
                    if (!_reader.partial)
                        match_key();
                    break;

                case JsonEvent.end_object:
                case JsonEvent.end_array:
                    foreach (ref v; _values[])
                    {
                        if (v.level > _reader.depth)
                            v.done = true;
                    }
                    break;

                case JsonEvent.error:
                    _failed = true;
                    break;

                default:
                    if (!_in_string)
                        match_value(e);
                    if (e == JsonEvent.text)
                        take_text();
                    break;
            }
        }
        return JsonEvent.error;
    }

    void match_key()
    {
        const(char)[] name = _name.truncated ? null : _name.text;
        foreach (ref v; _values[])
        {
            if (expects(v, _reader.depth) && name.length && _segments[v.first + v.level - 1].name == name)
                v.here = true;
        }
        _name = JsonText(_key[]);
        _in_object = true;
    }

    void match_value(JsonEvent e)
    {
        bool container = e == JsonEvent.begin_object || e == JsonEvent.begin_array;
        int depth = _reader.depth - container;
        foreach (ref v; _values[])
        {
            if (!_in_object && expects(v, depth))
            {
                ref const Segment segment = _segments[v.first + v.level - 1];
                v.here = !segment.name.ptr && v.index++ == segment.index;
            }
            if (!v.here && depth > 0)
                continue;
            v.here = false;

            // the first value on a path is the only one, so a repeated key changes nothing
            if (v.level < v.count && container)
            {
                ++v.level;
                v.index = 0;
                continue;
            }
            v.done = true;
            if (v.level < v.count)
                continue;
            v.type = e;
            if (e == JsonEvent.text)
                v.open = true;
            else if (e == JsonEvent.number || e == JsonEvent.boolean)
                v.text = _reader.text;
        }
        _in_object = false;
    }

    // whether v is waiting for one of the values directly inside the container at this depth
    static bool expects(ref const Value v, int depth) pure
        => !v.done && depth > 0 && v.level == depth;

    void take_text()
    {
        const(char)[] raw = _reader.text;
        _in_string = _reader.partial;

        // a string that nobody captures must still be well formed
        if (_reader.escaped && !JsonText(null).append(raw))
            _failed = true;

        foreach (ref v; _values[])
        {
            if (!v.open)
                continue;
            v.open = _in_string;
            if (v.truncated)
                continue;
            size_t held = v.text.length, room = v.cap - held;
            v.text.resize(held + (raw.length < room ? raw.length : room));
            JsonText t = JsonText(v.text[], held);
            t.append(raw);
            v.truncated = t.truncated;
            v.text.resize(t.text.length);
        }
    }
}


unittest
{
    static struct Case
    {
        string path;
        JsonEvent type;
        string text;
    }

    enum doc = `{"skip": ["x\n", {"b": 1}], "a": {"b": {"c": 42}, "c.d": true, "b": 7}, "arr": [10, [20, 21], {"id": 30}],` ~
               ` "s": "line\n\u00e9nd \ud83d\ude00", "n": null, "e": "", "long": "0123456789", "f": -1.50}`;
    static immutable Case[14] cases = [
        Case("a.b.c", JsonEvent.number, "42"),
        Case("a.b", JsonEvent.begin_object),
        Case("arr", JsonEvent.begin_array),
        Case("arr[0]", JsonEvent.number, "10"),
        Case("arr[1][1]", JsonEvent.number, "21"),
        Case("arr[2].id", JsonEvent.number, "30"),
        Case("arr[3]"),
        Case("arr.id"),
        Case("a.missing"),
        Case("f.x"),
        Case("s", JsonEvent.text, "line\n\xC3\xA9nd \xF0\x9F\x98\x80"),
        Case("n", JsonEvent.null_),
        Case("e", JsonEvent.text),
        Case("f", JsonEvent.number, "-1.50"),
    ];

    // reads the document cut at 'cut' and then in steps
    static bool run(ref JsonCapture c, const(char)[] doc, size_t cut, size_t step)
    {
        c.begin();
        bool ok = c.feed(doc[0 .. cut]);
        for (doc = doc[cut .. $]; ok && doc.length; )
            ok = c.feed(doc.takeFront(step < doc.length ? step : doc.length));
        return ok && c.finish();
    }

    // values are the same however the document is cut
    foreach (cut; 0 .. doc.length + 1)
        foreach (step; [size_t(1), doc.length])
        {
            JsonCapture c;
            foreach (ref expect; cases)
            {
                c.add(64);
                c.path(expect.path);
            }
            c.add(64);
            c.path("a");
            c.member("c.d");
            c.add(4);
            c.path("long");
            c.add(0);
            assert(run(c, doc, cut, step));
            foreach (i, ref expect; cases)
                assert(c.values[i].type == expect.type && c.values[i].text[] == expect.text && !c.values[i].truncated, expect.path);
            assert(c.values[$ - 3].type == JsonEvent.boolean && c.values[$ - 3].text[] == "true");
            assert(c.values[$ - 2].text[] == "0123" && c.values[$ - 2].truncated);
            assert(c.values[$ - 1].type == JsonEvent.begin_object, "an empty path is the root");
        }

    // a document that is malformed anywhere, or cut short, fails even where nothing is captured
    foreach (bad; [`{"a": 1`, `{"a": 1,}`, `{"a": 1} x`, `{"a": 1, "s": "\q"}`, `{"a": 1, "\q": 2}`, `{"a": 1, "s": "abc`, ``])
        foreach (cut; 0 .. bad.length + 1)
        {
            JsonCapture c;
            c.add(8);
            c.path("a");
            assert(!run(c, bad, cut, 1), bad);
        }

    // a number is limited to max_token, wherever it is and however it is cut
    char[max_token + 1] digits = '1';
    foreach (length; [max_token, max_token + 1])
        foreach (path; ["n", "a"])
        {
            Array!char text;
            text.append(`{"n": `, digits[0 .. length], `, "a": 5}`);
            foreach (cut; 0 .. text.length + 1)
            {
                JsonCapture c;
                c.add(max_token);
                c.path(path);
                assert(run(c, text[], cut, text.length) == (length == max_token));
                if (length == max_token)
                    assert(!c.values[0].truncated && c.values[0].text[] == (path == "n" ? digits[0 .. length] : "5"));
            }
        }

    // a megabyte in a skipped path is never held
    {
        JsonCapture c;
        c.add(8);
        c.path("a");
        c.begin();
        char[1024] filler = 'x';
        assert(c.feed(`{"big": "`));
        foreach (i; 0 .. 1024)
        {
            assert(c.feed(filler[]));
        }
        assert(c.feed(`", "a": 5}`) && c.finish());
        assert(c.values[0].text[] == "5" && c._key.length == 1);
    }
}
