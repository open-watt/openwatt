module manager.value;

import urt.array;
import urt.format.json;
import urt.inet;
import urt.lifetime;
import urt.mem;
import urt.mem.temp;
import urt.meta;
import urt.meta.enuminfo : VoidEnumInfo;
import urt.meta.nullable;
import urt.si.quantity;
import urt.si.unit : ScaledUnit;
import urt.string;
import urt.time;
import urt.traits;
import urt.variant;

import router.iface;
import router.iface.mac;
import router.stream;

import manager;
import manager.base;
import manager.collection;
import manager.component;
import manager.device;
import manager.element;

nothrow @nogc:


template type_for(T, Extra...)
{
    private alias U = Unqual!T;
    static if (is(U == Array!V, V))
    {
        static assert(is(V == Unqual!V), "TODO: what case is this qualified?");
        enum type_for = type_for!V ~ "[]";
    }
    else static if (is(U == V[], V) && !is(U : const(char)[]))
    {
        enum type_for = type_for!(Unqual!V) ~ "[]";
    }
    else static if (is(U == V[N], V, size_t N))
    {
        static assert(is(V == Unqual!V), "TODO: what case is this qualified?");
        enum type_for = type_for!V ~ "[" ~ N.stringof ~ "]";
    }
    else static if (is_enum!U)
    {
        import urt.meta.enuminfo : is_bitfield_enum;
        // Extra[0]: bool is_bitfield (runtime-desc knowledge; @bitfield covers declared types)
        static if ((Extra.length == 1 && is(typeof(Extra[0]) == bool) && Extra[0]) || is_bitfield_enum!U)
            enum type_for = "bf_" ~ U.stringof;
        else
            enum type_for = "enum_" ~ U.stringof;
    }
    else static if (is_boolean!U)
        enum type_for = "bool";
    else static if (is(U == ubyte))
        enum type_for = "byte";
    else static if (is_unsigned_int!U)
        enum type_for = "uint";
    else static if (is_signed_int!U)
        enum type_for = "int";
    else static if (is_some_float!U)
        enum type_for = "num";
    else static if (is(U == Quantity!(V, unit), V, ScaledUnit unit))
    {
        static if (unit.pack == uint.max)
            enum type_for = "q";        // dynamic quantity; the unit travels with the value
        else
        {
            enum string unit_str = unit.toString();
            enum type_for = "q_" ~ unit_str;
        }
    }
    else static if (is(U : const(char)[]) || is(U == String))
        enum type_for = "str";
    else static if (is(U : Component))
        enum type_for = "com";
    else static if (is(U : Element))
        enum type_for = "elem";
    else static if (is(U == BaseInterface))
        enum type_for = "#iface"; // HACK: this is a legacy name; we should update it and update the web/android apps...
    else static if (is(U == BaseObject) || is(U == ActiveObject))
        enum type_for = "#object";
    else static if (is(U : BaseObject))
        enum type_for = "#" ~ U.type_name;
    else static if (is(U == struct))
        enum type_for = type_name_of!U;
    else
    {
        static assert(false, "type_for!(" ~ T.stringof ~ ") not supported!");
        enum type_for = null; // not supported
    }
}


ref Variant to_variant(ref Variant v) nothrow @nogc
    => v;

Variant to_variant(Variant v) nothrow @nogc
    => v.move;

// this catches a lot of things with Variant's constructor
Variant to_variant(T)(T v) nothrow @nogc
    if (is(Unqual!T == typeof(null)) || is_boolean!T || is_some_int!T || is_some_float!T || is_enum!T ||
        is(T : const(char)[]) || is(Unqual!T == Duration) || is(Unqual!T == Quantity!(U, u), U, alias u))
    => Variant(v);

Variant to_variant(String s) nothrow @nogc
    => Variant(s.move);

Variant to_variant(T)(T[] arr) nothrow @nogc
    if (!is(T[] : const(char)[]))
{
    auto va = Array!Variant(Reserve, arr.length);
    foreach (ref v; arr)
        va ~= to_variant(v);
    return Variant(va.move);
}

Variant to_variant(T)(Array!T arr) nothrow @nogc
{
    static if (is(T == Variant))
        return Variant(arr.move);
    else
        return to_variant(arr[]);
}

Variant to_variant(T)(ref ObjectRef!T v) nothrow @nogc
{
    // TODO: should we put items directly into variants?
//    if (v.detached)
        return Variant(v.name[]);
//    else
//        return Variant(v.get);
}

Variant to_variant(T)(T v) nothrow @nogc
    if (is(T : const BaseObject))
{
    // we would like to store collection types in variant, but we need a few things
    // 1. variant typeinfo needs to know the hierarchy for asUser!BaseType
    // 2. it must be stored as an ObjectRef!T, because if it's in a variant and the item is destroyed, the variant needs to be corrected!
    if (!v)
        return Variant();
    return Variant(v.name[]);
}

Variant to_variant(T)(auto ref T v) nothrow @nogc
    if (is(T == struct) && ValidUserType!(Unqual!T) && !is(T == ObjectRef!U, U))
    => Variant(forward!v);

Variant to_variant(T)(ref T v) nothrow @nogc
    if (is(T == class) && ValidUserType!(Unqual!T) && !is(T : const BaseObject))
    => Variant(v);


// argument conversion functions...
// TODO: THESE NEED ADL STYLE LOOKUP!

const(char[]) from_variant(ref const Variant v, out typeof(null) r) nothrow @nogc
{
    if (!v.isNull)
        return "Not null";
    r = null;
    return null;
}

const(char[]) from_variant(ref const Variant v, out bool r) nothrow @nogc
{
    if (v.isBool)
        r = v.asBool;
    else if (v.isNumber)
    {
        // TODO: confirm; do we even want this implicit conversion?
        if (v.isDouble)
            r = v.asDouble != 0.0;
        else if (v.isLong)
            r = v.asLong != 0;
        else
            r = v.asUlong != 0;
    }
    else if (v.isString)
    {
        const(char)[] s = v.asString;
        if (s == "true" || s == "yes")
            r = true;
        else if (s == "false" || s == "no")
            r = false;
        else
            return "Invalid boolean value";
    }
    else
        return "Invalid boolean value";
    return null;
}

const(char[]) from_variant(T)(ref const Variant v, out T r) nothrow @nogc
    if (is_some_int!T)
{
    if (v.isNumber)
    {
        if (v.isDouble)
        {
            double d = v.asDouble;
            r = cast(T)d;
            if (r != d)
                return "Not an integer value";
        }
        else if (v.isLong)
        {
            long l = v.asLong;
            if (l > T.max || l < T.min)
                return "Integer value out of range";
            r = cast(T)l;
        }
        else
        {
            long u = v.asUlong;
            if (u > T.max)
                return "Integer value out of range";
            r = cast(T)u;
        }
    }
    else if (v.isString)
    {
        long i;
        if (!parse_integer_token(v.asString, i))
            return "Invalid integer value";
        if ((long.max > T.max && i > T.max) || (long.min < T.min && i < T.min))
            return "Integer value out of range";
        r = cast(T)i;
    }
    else
        return "Invalid integer value";
    return null;
}

const(char[]) from_variant(T)(ref const Variant v, out T r) nothrow @nogc
    if (is_some_float!T)
{
    if (v.isNumber)
    {
        if (v.isDouble)
            r = cast(T)v.asDouble;
        else if (v.isLong)
            r = cast(T)v.asLong;
        else
            r = cast(T)v.asUlong;
    }
    else if (v.isString)
    {
        import urt.conv : parse_float;

        const(char)[] s = v.asString;
        size_t taken;
        r = cast(T)s.parse_float(&taken);
        if (taken != s.length || r != r)
            return "Invalid float value";
    }
    else
        return "Invalid float value";
    return null;
}

const(char[]) from_variant(T)(ref const Variant v, out T r) nothrow @nogc
    if (is(T == Quantity!(U, _U), U, ScaledUnit _U))
{
    static if (is(T == Quantity!(U, _U), U, ScaledUnit _U))
    {
        if (v.isQuantity)
        {
            VarQuantity q = v.asQuantity;
            static if (T.Dynamic)
                r = T(q);   // dynamic target carries any unit through as written
            else
            {
                if (!q.isCompatible(r))
                    return "Incompatible units";
                r = cast(T)q;
            }
        }
        else if (v.isNumber)
        {
            // TODO: should we actually accept raw numbers? it could be awkward for scripts not to, but for cli, maybe?
            r = T(v.as!U);
        }
        else if (v.isString)
        {
            const(char)[] s = v.asString;
            ptrdiff_t taken = r.fromString(s);
            if (taken != s.length)
                return tconcat("Couldn't parse \"", s, "\" as quantity");
        }
        else
            return "Invalid quantity value";
        return null;
    }
}

struct NonnegativeDuration
{
    enum type_name = type_for!Duration;
    Duration value;
}

const(char[]) from_variant(ref const Variant v, out NonnegativeDuration r)
{
    // Both text and quantities lose the sign of sub-tick delays on conversion.
    if ((v.isString && v.asString.length && v.asString[0] == '-') || (v.isDuration && v.asDouble < 0))
        return "negative duration";
    const(char)[] error = from_variant(v, r.value);
    return r.value < Duration.zero ? "negative duration" : error;
}

const(char[]) from_variant(ref const Variant v, out Duration r) nothrow @nogc
{
    if (v.isDuration)
        r = v.asDuration;
    else if (v.isString)
    {
        const(char)[] s = v.asString;
        ptrdiff_t taken = r.fromString(s);
        if (taken != s.length)
            return "Invalid duration value";
    }
    else
        return "Invalid duration value";
    return null;
}

const(char[]) from_variant(T)(ref const Variant v, out T r) nothrow @nogc
    if (is(const(char)[] : T))
{
    if (v.isNull)
        r = null;
    else if (v.isString)
        r = v.asString;
    else
    {
        // TODO: expand this and catch possible error cases...
        r = v.tstring();
    }
    return null;
}

const(char[]) from_variant(ref const Variant v, out String r) nothrow @nogc
{
    if (v.isNull)
        r = null;
    else if (v.isString)
        r = v.asString.make_string();
    else
    {
        // TODO: expand this and catch possible error cases...
        r = v.tstring().make_string();
    }
    return null;
}

const(char[]) from_variant(T)(ref const Variant v, out T r) nothrow @nogc
    if (is(T U == enum))
{
    import urt.meta.enuminfo : enum_info, is_bitfield_enum;

    auto info = enum_info!T.make_void();
    static if (is_some_int!(EnumType!T) && !is_bitfield_enum!T)
        return read_integer_enum(v, info, &r);
    else
    {
        Variant parsed;
        long flags;
        if (const(char)[] error = read_enum_value(v, info, parsed, is_bitfield_enum!T ? &flags : null))
            return error;
        static if (is_bitfield_enum!T)
        {
            if (parsed.isNull)
            {
                r = cast(T)flags;
                return null;
            }
        }
        r = cast(T)parsed.as!(EnumType!T);
        return null;
    }
}

const(char[]) from_variant(U)(ref const Variant v, out Array!U r) nothrow @nogc
{
    const(Variant)[] arr;
    if (v.isArray)
        arr = v.asArray()[];
    else
        arr = (&v)[0..1];

    r.reserve(arr.length);
    foreach (i, ref e; arr)
    {
        if (const(char[]) error = from_variant(e, r.pushBack()))
            return error;
    }
    return null;
}

const(char[]) from_variant(U)(ref const Variant v, out U[] r) nothrow @nogc
    if (!is_some_char!U)
{
    static if (is(U == const V, V))
    {
        V[] tmp;
        const(char[]) err = v.from_variant(tmp);
        r = tmp;
        return err;
    }
    else
    {
        const(Variant)[] arr;
        if (v.isArray)
            arr = v.asArray()[];
        else
            arr = (&v)[0..1];

        r = talloc_array!U(arr.length);
        foreach (i, ref e; arr)
        {
            if (const(char[]) error = from_variant(e, r[i]))
                return error;
        }
        return null;
    }
}

const(char[]) from_variant(U, size_t N)(ref const Variant v, out U[N] r) nothrow @nogc
    if (!is(U : dchar))
{
    U[] tmp;
    const(char)[] err = from_variant!(U[])(v, tmp);
    if (err)
        return err;
    if (tmp.length != N)
        return "Array length mismatch";
    r = tmp[0..N];
    return null;
}

const(char[]) from_variant(T : Nullable!U, U)(ref const Variant v, out T r) nothrow @nogc
{
    U tmp;
    const(char[]) error = from_variant(v, tmp);
    if (!error)
        r = tmp.move;
    return error;
}

const(char[]) from_variant(T)(ref const Variant v, out T r) nothrow @nogc
    if (ValidUserType!(Unqual!T) && !is(T : const BaseObject))
{
    alias Type = Unqual!T;

    if (v.isUser!Type)
    {
        static if (is(T == class) && !is(T == const Type))
        {
            assert(false, "TODO: can we get a mutable reference to this class from a const Variant?");
//            r = v.asUser!T;
        }
        else
            r = v.asUser!T;
    }
    else if (v.isString)
    {
        const(char)[] s;
        static if (__traits(compiles, { r.fromString(s); }))
        {
            s = v.asString;
            return r.fromString(s) == s.length ? null : tconcat("Couldn't parse `" ~ Type.stringof ~ "` from string: ", v);
        }
        else
            return Type.stringof ~ " must implement fromString";
    }
    else
        return "Invalid value";
    return null;
}

const(char[]) from_variant(T)(ref const Variant v, out T r) nothrow @nogc
    if (ValidUserType!(Unqual!T) && is(T : const BaseObject))
{
    alias Type = Unqual!T;

    import urt.typereg : UserTypeId;

    static if (is(typeof(Type.type_name)))
    {
        BaseObject item;
        const(char)[] error = resolve_collection_item(v, UserTypeId!Type, collection_type_info!Type(), collection_type_info!(CollectionRoot!Type)(), item);
        r = cast(Type)cast(void*)item;
        return error;
    }
    else
    {
        const(void)* object;
        if (v.isNull || v.try_class_user(UserTypeId!Type, object))
        {
            r = cast(Type)cast(void*)object;
            return null;
        }
        if (!v.isString)
            return "Invalid value";

        const(char)[] tail = v.asString;
        const(char)[] type = tail.split!':';
        // abstract (BaseObject, ActiveObject, ...) - `type:` prefix is required
        if (type.empty || tail.empty)
            return "Expected `type:name`";

        auto rt = type in g_app.types;
        if (!rt)
            return tconcat("Unknown type: ", type);

        ubyte cid = rt.type_info.collection_id;
        BaseObject obj = item_table(cid).get_by_name(tail, cid);
        if (!obj)
            return tconcat("Item does not exist: ", type, ":", tail);
        static if (is(Type == BaseObject))
            r = obj;
        else
            r = dyn_cast!Type(obj);
        if (!r)
            return tconcat("expected " ~ Type.stringof ~ ", got ", type);
        return null;
    }
}

private const(char)[] resolve_collection_item(ref const Variant v, uint type_id, const(CollectionTypeInfo)* expected, const(CollectionTypeInfo)* root, out BaseObject item)
{
    if (v.isNull)
        return null;
    const(void)* object;
    if (v.try_class_user(type_id, object))
    {
        item = cast(BaseObject)cast(void*)object;
        return null;
    }
    if (!v.isString)
        return "Invalid value";

    const(char)[] name = v.asString;
    const(char)[] tail = name;
    const(char)[] type = tail.split!':';
    if (!tail.empty)
    {
        auto rt = type in g_app.types;
        if (!rt)
            return tconcat("Unknown type: ", type);
        if (!type_matches(expected, rt.type_info))
            return tconcat("expected ", expected.type[], " (or descendant), got ", type);
        name = tail;
    }

    auto id = expected.collection_id;
    BaseObject found = item_table(id).get_by_name(name, id);
    if (found && type_matches(expected, found._typeInfo))
    {
        item = found;
        return null;
    }
    if (found && expected !is root && type_matches(root, found._typeInfo))
        return tconcat("expected ", expected.type[], ", but '", name, "' is a ", found.type[]);
    return tconcat("Item does not exist: ", name);
}

const(char[]) from_variant(ref const Variant v, out Component r) nothrow @nogc
{
    if (!v.isString)
        return "Invalid component value";
    const(char)[] s = v.asString;
    r = g_app.find_component(s);
    return r ? null : tconcat("No component '", s, '\'');
}

const(char[]) from_variant(ref const Variant v, out Device r) nothrow @nogc
{
    if (!v.isString)
        return "Invalid device value";
    const(char)[] s = v.asString;
    r = g_app.find_device(s);
    return r ? null : tconcat("No device '", s, '\'');
}

bool append_json(ref Array!char json, ref const Variant v, const(char)[] fallback = "null") nothrow @nogc
{
    ptrdiff_t n = v.write_json(null);
    size_t base = json.length;
    if (n > 0 && v.write_json(json.extend(cast(size_t)n)) == n)
        return true;
    json.resize(base);
    json ~= fallback;
    return false;
}


private:

bool parse_integer_token(const(char)[] s, out long value)
{
    import urt.conv : parse_int, parse_uint;

    int base = 10;
    if (s.length > 2 && s[0..2] == "0x")
    {
        base = 16;
        s = s[2 .. $];
    }
    if (s.length > 2 && s[0..2] == "0b")
    {
        base = 2;
        s = s[2 .. $];
    }
    size_t taken;
    value = base != 10 ? cast(long)s.parse_uint(&taken, base) : s.parse_int(&taken);
    return taken == s.length;
}

// Keep the lookup shared when -O3 can specialize it for each enum table.
pragma(inline, false)
const(char)[] read_integer_enum(ref const Variant v, const(VoidEnumInfo)* info, void* result)
{
    const(char)[] text;
    if (const(char)[] error = enum_text(v, info, text))
        return error;

    size_t index = enum_index_icase(info, text);
    if (index == info.count)
        return "Invalid value";
    info.copy_value_by_sorted_index(index, result);
    return null;
}

// the key to look up: given as text, or by a value of the same enum
const(char)[] enum_text(ref const Variant v, const(VoidEnumInfo)* info, out const(char)[] text)
{
    if (v.isNumber && v.is_enum && v.get_enum_info() is info)
        text = v.tstring;
    else if (v.isString)
        text = v.asString;
    else
        return "Invalid value";
    return text ? null : "No value";
}

const(char)[] read_enum_value(ref const Variant v, const(VoidEnumInfo)* info, ref Variant parsed, long* flags)
{
    if (flags && v.isNumber && v.is_enum && v.get_enum_info() is info)
    {
        *flags = v.asLong;
        return null;
    }
    const(char)[] text;
    if (const(char)[] error = enum_text(v, info, text))
        return error;

    parsed = enum_value_icase(info, text);
    if (!parsed.isNull)
        return null;
    if (flags)
    {
        bool ok;
        *flags = info.parse_flags(text, ok);
        if (ok)
            return null;
    }
    return "Invalid value";
}

Variant enum_value_icase(const(VoidEnumInfo)* info, const(char)[] value)
{
    size_t index = enum_index_icase(info, value);
    return index < info.count ? info.value_for(info.key_by_sorted_index(index)) : Variant();
}

size_t enum_index_icase(const(VoidEnumInfo)* info, const(char)[] value)
{
    import urt.string.ascii : ieq;
    foreach (i; 0 .. info.count)
    {
        if (ieq(info.key_by_sorted_index(i), value))
            return i;
    }
    return info.count;
}


unittest
{
    import urt.meta.enuminfo : bitfield;

    enum Choice : byte { negative = -1, up = 1 }
    enum WideChoice : ulong { high_bit = 0x8000_0000_0000_0001UL }
    @bitfield enum Permissions : ubyte { read = 1, write = 2 }

    static assert(type_for!NonnegativeDuration == type_for!Duration);
    NonnegativeDuration delay;
    Variant ns;
    assert(ns.fromString("-1ns") == 4 && ns.isDuration);
    assert(from_variant(ns, delay));
    assert(from_variant(Variant("-1ns"), delay));
    assert(!from_variant(Variant("0s"), delay) && delay.value == Duration.zero);

    Choice choice;
    assert(!from_variant(Variant("NEGATIVE"), choice) && choice == Choice.negative);
    assert(!from_variant(Variant("UP"), choice) && choice == Choice.up);
    assert(from_variant(Variant(1), choice) == "Invalid value");
    assert(from_variant(Variant(""), choice) == "Invalid value");
    assert(!from_variant(Variant(Choice.negative), choice) && choice == Choice.negative);
    assert(from_variant(Variant(WideChoice.high_bit), choice) == "Invalid value");

    WideChoice wide;
    assert(!from_variant(Variant("HIGH_BIT"), wide) && wide == WideChoice.high_bit);

    Permissions permissions;
    assert(!from_variant(Variant("READ"), permissions) && permissions == Permissions.read);
    assert(!from_variant(Variant("read|write"), permissions) && cast(ubyte)permissions == 3);
    assert(from_variant(Variant("read|unknown"), permissions) == "Invalid value");
    assert(!from_variant(Variant(cast(Permissions)3), permissions) && cast(ubyte)permissions == 3);
    permissions = cast(Permissions)0;
    assert(!from_variant(to_variant(permissions), permissions) && cast(ubyte)permissions == 0);
}
