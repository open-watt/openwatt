module manager.path;

// Normative address/pattern grammar for the data-model space (sync SUB patterns,
// discovery, api paths):
//
//   address  := ns ':' name ( '.' segment )*
//   ns       := ident | '=' ident | '*'      ; '=' = exact type, no descendants
//   name     := ident | glob
//   segment  := ident | glob
//   glob     := '*' | '**' | ident-with-'*'
//
// '*' matches one segment, '**' matches zero or more. The object-mirror sub grammar
// "[=]<type>:<name>" is this grammar with zero segments.

import urt.array : Array;
import urt.string;

import manager.base;
import manager.collection;
import manager.device : Device;
import manager.element : Element;

nothrow @nogc:


struct Address
{
nothrow @nogc:

    const(char)[] ns;       // namespace/type pattern; '=' stripped into exact
    const(char)[] subject;  // name ( '.' segment )*, dotted
    bool exact;
    bool valid;

    static Address parse(const(char)[] pattern)
    {
        Address a;
        if (pattern.length == 0)
            return a;
        if (pattern[0] == '=')
        {
            a.exact = true;
            pattern = pattern[1 .. $];
        }
        foreach (i, c; pattern)
        {
            if (c == ':')
            {
                a.ns = pattern[0 .. i];
                a.subject = pattern[i + 1 .. $];
                a.valid = true;
                return a;
            }
        }
        return a;
    }
}

// Dotted segment-wise match. `star_descends` gives legacy api semantics where '*'
// also matches any depth (i.e. behaves as '**').
bool match_path(const(char)[] pattern, const(char)[] path, bool star_descends = false)
{
    if (pattern.length == 0)
        return path.length == 0;
    const(char)[] pat = pattern;
    const(char)[] p = pat.split!'.';
    if (p == "**" || (star_descends && p == "*"))
    {
        if (match_path(pat, path, star_descends))
            return true;
        if (path.length == 0)
            return false;
        const(char)[] rest = path;
        rest.split!'.';
        return match_path(pattern, rest, star_descends);
    }
    if (path.length == 0)
        return false;
    const(char)[] rest = path;
    const(char)[] s = rest.split!'.';
    return wildcard_match(p, s) && match_path(pat, rest, star_descends);
}

// Subscription pattern forms (zero-segment addresses):
//   "[=]<type>:<name>"    - type/name match; both halves accept wildcards.
//                           Without '=' the type half matches any ancestor.
//     "modbus:goodwe_ems"  - any modbus (incl. subtypes) named goodwe_ems
//     "=modbus:goodwe_ems" - only objects whose concrete type is exactly "modbus"
//     "interface:*"        - everything derived from "interface"
//     "*:*"                - everything
bool matches_object(ref const Address a, BaseObject obj)
{
    if (!a.valid || !wildcard_match(a.subject, obj.name[]))
        return false;
    if (a.exact)
        return wildcard_match(a.ns, obj.type);
    for (const(CollectionTypeInfo)* ti = obj._typeInfo; ti !is null; ti = ti.collection_super())
    {
        if (wildcard_match(a.ns, ti.type[]))
            return true;
    }
    return false;
}

bool pattern_matches(const(char)[] pattern, BaseObject obj)
    => matches_object(Address.parse(pattern), obj);

alias ElementVisitor = void delegate(Element* e, const(char)[] path) nothrow @nogc;

// The element at an index of the device's table, if the pattern matches it. An index stays with its element
// and new elements go on the end, so a walk can stop at one and resume. buf grows to the longest path.
Element* match_element(Device device, uint index, const(char)[] pattern, ref Array!char buf, out const(char)[] path, bool star_descends = false)
{
    Element* e = device.element_ids.get(cast(ushort)index);
    if (!e || e.eid.index != index)
        return null;
    size_t len = e.full_path(buf[]);
    if (len > buf.length)
    {
        buf.resize(len);
        e.full_path(buf[]);
    }
    path = buf[][0 .. len];
    return match_path(pattern, path, star_descends) ? e : null;
}

void walk_elements(Device device, const(char)[] pattern, scope ElementVisitor visit, bool star_descends = false)
{
    Array!char buf;
    const(char)[] path;
    for (uint i = 1; i <= device.element_ids.index_count; ++i)
    {
        if (Element* e = match_element(device, i, pattern, buf, path, star_descends))
            visit(e, path);
    }
}


unittest
{
    Address a = Address.parse("modbus:inv");
    assert(a.valid && !a.exact && a.ns == "modbus" && a.subject == "inv");
    a = Address.parse("=modbus:inv.battery.voltage");
    assert(a.valid && a.exact && a.ns == "modbus" && a.subject == "inv.battery.voltage");
    a = Address.parse("*:");
    assert(a.valid && a.ns == "*" && a.subject.length == 0);
    assert(!Address.parse("no-colon").valid);
    assert(!Address.parse("").valid);

    assert(match_path("a.b.c", "a.b.c"));
    assert(!match_path("a.b.c", "a.b"));
    assert(!match_path("a.b", "a.b.c"));
    assert(match_path("a.*.c", "a.b.c"));
    assert(!match_path("a.*.c", "a.c"));
    assert(!match_path("a.*.c", "a.b.b.c"));
    assert(match_path("a.**.c", "a.c"));
    assert(match_path("a.**.c", "a.b.c"));
    assert(match_path("a.**.c", "a.x.y.c"));
    assert(match_path("**", ""));
    assert(match_path("**", "a.b.c"));
    assert(match_path("volt*", "voltage"));
    assert(match_path("a.volt*", "a.voltage"));
    assert(!match_path("a.volt*", "a.current"));

    // legacy api semantics: '*' descends
    assert(match_path("a.*", "a.b.c", true));
    assert(!match_path("a.*", "a.b.c"));
    assert(match_path("*.voltage", "a.b.voltage", true));

    // element walk over a small device, which starts with its status.online
    import manager.device : DeviceTable;
    import manager.series : register_value_format;
    DeviceTable table;
    auto builder = table.create("dev");
    Device root = builder.device;
    Element* voltage = builder.element("battery.voltage", register_value_format!float());
    builder.element("current", register_value_format!float());

    static struct Hits
    {
        uint count;
        char[64] last;
        size_t last_len;
        void visit(Element* e, const(char)[] path) nothrow @nogc
        {
            ++count;
            last[0 .. path.length] = path[];
            last_len = path.length;
        }
    }
    Hits h;
    walk_elements(root, "dev.battery.voltage", &h.visit);
    assert(h.count == 1 && h.last[0 .. h.last_len] == "dev.battery.voltage");
    h = Hits.init;
    walk_elements(root, "dev.**", &h.visit);
    assert(h.count == 3);
    h = Hits.init;
    walk_elements(root, "*.voltage", &h.visit, true);
    assert(h.count == 1);

    Array!char buf;
    const(char)[] path;
    assert(match_element(root, 2, "dev.**", buf, path) is voltage && path == "dev.battery.voltage");
    assert(!match_element(root, 2, "dev.current", buf, path));
    assert(!match_element(root, 4, "dev.**", buf, path));
    builder.element("added", register_value_format!float());
    assert(match_element(root, 4, "dev.**", buf, path) && path == "dev.added");
    char[300] id = 'x';
    builder.element(id[], register_value_format!float());
    assert(match_element(root, 5, "dev.*", buf, path) && path.length == 304 && path[4 .. $] == id[]);
    assert(match_element(root, 4, "dev.**", buf, path) && path == "dev.added");
}
