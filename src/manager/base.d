module manager.base;

import urt.array;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem.alloc : alloc, free;
import urt.mem.temp;
import urt.meta;
import urt.meta.enuminfo : bitfield;
import urt.result;
import urt.string;
import urt.string.format : FormatArg;
import urt.time;
import urt.traits : is_some_int, Parameters, ReturnType, Unqual;
import urt.util : min;
import urt.variant;

import manager.console.argument;
import manager.element : Access, Element, SampleUpdate, SamplingMode;
import manager.id;
import manager.series : DataFormat, FormatId, register_format, SeriesKind, valid, ValueType;
import manager.value;

public import manager.collection : CID, Collection, CollectionType, collection_type_info, CollectionTypeInfo, dyn_type_info;

//version = TraceLifetimeSubscriptions;

//version = DebugStateFlow;
enum DebugType = null;

nothrow @nogc:


// ============================================================================
// TODO (high priority): startup-latency / pending-reference system
// ============================================================================
// Today, when startup.conf creates an object on one line and references it on
// the next, the second line will fail unless the first object has already
// reached Running. We currently paper over this in
// `manager/console/collection_commands.d` (CollectionAddCommand.execute) by
// synchronously ticking the state machine of every newly-created ActiveObject.
// See the "HACK: synchronous state-machine tick" block there.
//
// That fix only works for one-tick startups; anything that waits on a
// dependency (return CompletionStatus.continue_ from startup) still races the
// next script line. It also gives every object an extra synchronous tick at
// construction time, which is surprising for code running in startup() or
// update().
//
// The proper fix lives close to ObjectRef and the property/argument plumbing:
// when a property setter takes a name that resolves to nothing, we should
// retain the unresolved name and have the relevant Collection wake the
// pending reference up when the named target is created. ObjectRef already
// supports detached state and try_reattach(). We just need creation to
// notify pending refs rather than relying on synchronous ordering.
//
// Until that lands, do NOT add code paths that depend on construction
// ordering at script-execution time, and do NOT rely on the synchronous tick
// in collection_commands.d as a load-bearing mechanism.
// ============================================================================


@bitfield enum ObjectFlags : ubyte
{
    none         = 0,
    dynamic      = 1 << 0, // D
    temporary    = 1 << 1, // T
    disabled     = 1 << 2, // X
    invalid      = 1 << 3, // I
    running      = 1 << 4, // R
    slave        = 1 << 5, // S
    link_present = 1 << 6, // L
    hardware     = 1 << 7, // H

    remote       = 1 << 4, // HACK for construction
}

enum CompletionStatus
{
    continue_,
    complete,
    error = -1,
}

enum StateSignal
{
    online,
    offline,
    destroyed,
    link_up,
    link_down,
}

bool lifecycle_signal(StateSignal signal) pure nothrow @nogc
    => signal <= StateSignal.destroyed;

alias StateSignalHandler = void delegate(ActiveObject object, StateSignal signal) nothrow @nogc;

enum ushort sync_slot_none = ushort.max;

struct DynTypeInfo
{
    String type;
    package const(void)* _parent;

    const(DynTypeInfo)* parent() const pure nothrow @nogc
        => cast(const(DynTypeInfo)*)_parent;
}

package template BaseClassOf(T)
{
    static if (is(T Bases == super))
        alias BaseClassOf = Bases[0];
    else
        alias BaseClassOf = void;
}

package template DynTypeOf(T)
    if (is(T : BaseObject) && !is(T == BaseObject))
{
    alias Super = BaseClassOf!T;
    static if (is(Super == BaseObject))
        __gshared immutable DynTypeInfo info = { StringLit!(T.stringof), null };
    else
        __gshared immutable DynTypeInfo info = { StringLit!(T.stringof), &DynTypeOf!Super.info };
}


template Prop(string name, alias member, string category = null, string flags = null, options...)
{
    enum n = name;
    alias p = member;
    enum c = category;
    enum f = flags;
    alias opts = options;
}

// a new item's value, where that is not the init value of the property's type
template Prop(string name, alias member, alias option)
    if (is(typeof(option.kind)))
{
    alias Prop = .Prop!(name, member, null, null, option);
}

template Elem(string name, PropType, options...)
{
    enum is_elem = true;
    enum n = name;
    alias T = PropType;
    alias opts = options;
}

// no Step: Constraint.check honours min/max and check_fn only, so a declared step would not validate
template Default(alias v)   { enum kind = "default";   alias value = v; }
struct NoDefault            { enum kind = "no_default"; }   // derived, or set by the board
template Min(alias v)       { enum kind = "min";       alias value = v; }
template Max(alias v)       { enum kind = "max";       alias value = v; }
template Check(alias f)     { enum kind = "check";     alias fn = f; }
struct ReadOnly             { enum kind = "read_only"; }
template OnChange(alias f)  { enum kind = "on_change"; alias fn = f; }
template Category(string s) { enum kind = "category";  enum value = s; }
template PropFlags(string s){ enum kind = "flags";     enum value = s; }

struct Property
{
    alias GetFun = Variant function(BaseObject i, ref const Property p) nothrow @nogc;
    alias SetFun = StringResult function(ref const Variant value, BaseObject i, ref const Property p) nothrow @nogc;
    alias ResetFun = void function(BaseObject i) nothrow @nogc;
    alias DefaultFun = void function(Variant* dest) nothrow @nogc;
    alias SuggestFun = Array!String function(const(char)[] arg) nothrow @nogc;
    alias FormatFun = FormatId function() nothrow @nogc;
    alias ChangeFun = void function(BaseObject i, ref const SampleUpdate u) nothrow @nogc;
    alias CheckFun = const(char)[] function(BaseObject item, void* value) nothrow @nogc; // value is a `ref T` of the declared type

    String name;
    String[2] type; // up to 2 types (sometimes like enum + string, or enum + int)
    String category;
    GetFun get;
    SetFun set;
    union
    {
        immutable(Variant)* default_literal;
        DefaultFun make_default;
    }
    SuggestFun suggest;
    FormatFun elem_format;  // non-null = element-backed; interns the format on first call
    ChangeFun on_change;
    CheckFun check;
    ushort index;           // == element slot in the property block
    ubyte flags;
    // not `set is null` like a legacy read-only property: the owner still writes through it
    enum read_only_bit = 1;
    enum function_default_bit = 2;
    ubyte options;

    bool read_only() const pure nothrow @nogc
        => (options & read_only_bit) != 0;

    const(Variant)* default_value(return scope out Variant scratch) const nothrow @nogc
    {
        if (options & function_default_bit)
        {
            make_default(&scratch);
            return &scratch;
        }
        return default_literal;
    }

    static Property create(string name, alias member, string category = null, string flags = null, opts...)()
    {
        alias Type = __traits(parent, member);
        static assert(is(Type : BaseObject), "Type must be a subclass of BaseObject");

        Property prop;
        prop.name = StringLit!name;
        prop.category = category ? StringLit!category : String();
        prop.flags = parse_prop_flags(flags);

        alias Getters = FilterOverloads!(IsGetter, member);
        alias Setters = FilterOverloads!(IsSetter, member);
        alias Suggests = FilterOverloads!(HasSuggest, member);

        // synthesise getter
        static if (Getters.length > 0)
        {
            prop.get = &SynthGetter!Getters;

            // if there are no setters, we'll derive the property type from the getter
            static if (Setters.length == 0)
            {{
                enum type = type_for!(ReturnType!(Getters[0]));
                static if (type)
                    prop.type[0] = StringLit!type;
            }}

            alias U = Unqual!(ReturnType!(Getters[0]));
            alias Def = FindElemOpt!("default", opts);
            static if (FindElemOpt!("no_default", opts).length)
                prop.default_literal = null;
            else static if (Def.length)
                set_default!(U, Def[0].value)(prop);
            else static if (is_some_int!U)
                prop.default_literal = &integer_default;
            else static if (is(U : const(void)[]) && !is(U : const(char)[]))
                prop.default_literal = &empty_array_default;
            else static if (is(U == Variant) || is(U == String) || is(U : BaseObject) || !__traits(compiles, { U v = U.init; return to_variant(v); }))
                prop.default_literal = &null_default;
            else
                set_default!(U, U.init, true)(prop);
        }

        // synthesise setter
        static if (Setters.length > 0)
        {
            prop.set = &SynthSetter!Setters;

            // collect property types from the setters
            size_t num_types = 0;
            static foreach (Setter; Setters)
            {{
                enum type = type_for!(Parameters!Setter[0]);
                static if (type)
                    prop.type[num_types++] = StringLit!type;
            }}
            debug assert(num_types != 0, "Couldn't determine type for setter overloads of property '" ~ name ~ "'; please specify the type(s) manually");
        }

        // synthesise suggest
        static if (Suggests.length > 0)
            prop.suggest = &SynthSuggest!Suggests;

        return prop;
    }

    static Property create_elem(alias Decl, size_t index)()
    {
        alias T = Decl.T;

        Property prop;
        prop.name = StringLit!(Decl.n);

        alias Cat = FindElemOpt!("category", Decl.opts);
        static if (Cat.length)
            prop.category = StringLit!(Cat[0].value);

        alias Fl = FindElemOpt!("flags", Decl.opts);
        static if (Fl.length)
            prop.flags = parse_prop_flags(Fl[0].value);

        static if (FindElemOpt!("read_only", Decl.opts).length)
            prop.options |= read_only_bit;

        enum type = type_for!T;
        static if (type)
            prop.type[0] = StringLit!type;

        prop.index = cast(ushort)index;
        prop.get = &elem_get;
        static if (is(T : BaseObject))
        {
            // reference: the boxed door already converts name <-> id at the edge, so the
            // by-name entry forwards the variant straight through
            static assert(FindElemOpt!("default", Decl.opts).length == 0 &&
                          FindElemOpt!("min", Decl.opts).length == 0 &&
                          FindElemOpt!("max", Decl.opts).length == 0 &&
                          FindElemOpt!("check", Decl.opts).length == 0,
                          "reference properties take no Default/Min/Max/Check");
            prop.set = &elem_ref_set;
        }
        else
            prop.set = &elem_set!T;
        alias Def = FindElemOpt!("default", Decl.opts);
        static if (FindElemOpt!("no_default", Decl.opts).length)
            prop.default_literal = null;
        else static if (Def.length)
            set_default!(T, Def[0].value)(prop);
        else static if (is(T : BaseObject) || is(T == String) || !__traits(compiles, { T v = T.init; return to_variant(v); }))
            prop.default_literal = &null_default;
        else
            set_default!(T, T.init, true)(prop);
        prop.elem_format = &ElemFormat!Decl;

        static if (is(typeof(suggest_completion!T)))
            prop.suggest = &suggest_completion!T;

        alias Chk = FindElemOpt!("check", Decl.opts);
        static if (Chk.length)
            prop.check = &CheckShim!(Chk[0].fn, T);

        alias Change = FindElemOpt!("on_change", Decl.opts);
        static if (Change.length)
            prop.on_change = &ElemOnChange!(Change[0].fn);

        return prop;
    }
}

struct SyncState
{
    BaseObject channel;     // opaque owner identity (a SyncPeer, the kernel mirror, ...); compared by `is`, never dereferenced
    ulong props_dirty;
    ushort next;
}


extern(C++)
class BaseObject
{
extern(D):
nothrow @nogc:

    this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        assert(id, "must have a valid CID");
        assert((flags & ~(ObjectFlags.dynamic | ObjectFlags.temporary | ObjectFlags.disabled | ObjectFlags.remote)) == 0,
               "`flags` may only contain Dynamic, Temporary, Disabled, or Remote");

        debug
        {
            auto props = type_info.properties;
            foreach (i; 0 .. props.length)
            {
                auto p = props[i];
                foreach (j; 0 .. i)
                    assert(props[j].name[] != p.name[], tconcat("Property '", p.name[], "' on ", type_info.type[], " shadows a base class property"));
            }
        }

        _typeInfo = type_info;
        _id = id;

        if (flags & ObjectFlags.remote)
        {
            flags ^= ObjectFlags.remote;
            _is_remote = true;
        }
        _flags = flags;

        _props_set |= ulong(1) << prop_index!(typeof(this), "name") |
                      ulong(1) << prop_index!(typeof(this), "type") |
                      ulong(1) << prop_index!(typeof(this), "flags");

        build_prop_elements();
    }

    ~this()
    {
        if (!_prop_elements)
            return;
        auto props = _typeInfo.properties;
        foreach (i; 0 .. props.length)
            if (props[i].elem_format)
                _prop_elements[i].teardown();
        free((cast(void*)_prop_elements)[0 .. props.length * Element.sizeof]);
        _prop_elements = null;
    }

    // Properties...

    final CID id() const pure
        => _id;

    final const(char)[] type() const pure
        => _typeInfo.type[];

    final String name() const pure
    {
        static String _get_id(CID id)
        {
            import manager.collection : get_id;
            return get_id(id);
        }
        return (cast(String function(CID) pure nothrow @nogc)&_get_id)(_id);
    }
    final const(char)[] name(const(char)[] value)
    {
        import manager.collection : item_table;

        if (value.empty)
            return "`name` must not be empty";
        if (const(char)[] error = check_name(value))
            return error;

        String old = name();
        if (old[] == value[])
            return null;

        if (!item_table(_typeInfo.collection_id).rename(_id, old[], value))
            return "name already in use";

        return null;
    }

    final ptrdiff_t toString(char[] buffer, const(char)[], const(FormatArg)[]) const
    {
        String n = name();
        if (buffer.ptr)
        {
            if (buffer.length < n.length)
                return -1;
            buffer[0 .. n.length] = n[];
        }
        return n.length;
    }

    final ref const(String) comment() const pure
        => _comment;
    final void comment(ref String value)
    {
        _comment = value.move;
        mark_set!(typeof(this), "comment")();
    }

    bool disabled() const pure
        => (_flags & ObjectFlags.disabled) != 0;
    void disabled(bool value)
    {
        if (value)
            _flags |= ObjectFlags.disabled;
        else
            _flags &= ~ObjectFlags.disabled;
        mark_set!(typeof(this), "disabled")();
        mark_set!(typeof(this), "flags")();
    }

    ObjectFlags flags() const
        => cast(ObjectFlags)(_flags | (validate() ? ObjectFlags.none : ObjectFlags.invalid));

    // below the accessors: naming them earlier lays virtuals out ahead of ~this(), which corrupts the MSVC vtbl before dlang/dmd#23946
    alias Properties = AliasSeq!(Prop!("name", name, null, "*"),
                                 Prop!("type", type, null, "*", NoDefault),
                                 Prop!("disabled", disabled, null, "h"),
                                 Prop!("comment", comment, null, "h"),
                                 Prop!("flags", flags, null, "*", NoDefault));

    // Object API...

    final ObjectLog log() const
        => ObjectLog(this);

    final bool is_remote() const pure nothrow @nogc
        => _is_remote;

    void destroy()
    {
        import manager.collection : item_table, signal_object_lifecycle, ObjectLifecycleEvent, CollectionEvent;
        signal_object_lifecycle(this, ObjectLifecycleEvent.destroyed);
        item_table(_typeInfo.collection_id).notify(this, CollectionEvent.removed);
        item_table(_typeInfo.collection_id).defer_free(this);
    }

    static const(char)[] check_name(const(char)[] value)
    {
        import urt.string.ascii : is_numeric;

        bool numeric = value.length != 0;
        foreach (c; value)
        {
            if (c == ':')
                return "names must not contain ':'";
            numeric &= c.is_numeric;
        }
        return numeric ? "names must not be numeric" : null;
    }

    // return a list of properties that can be set on this object
    final PropertyList properties() const
        => _typeInfo.properties;

    final ref inout(Element) prop_element(size_t index) inout pure
    {
        debug assert(_prop_elements && _typeInfo.properties[index].elem_format, "property is not element-backed");
        return _prop_elements[index];
    }

    // element_index is EID-space: 0 is the container, properties claim 1..N
    final inout(Element)* find_prop_element(ushort element_index) inout
    {
        size_t index = size_t(element_index) - 1;
        if (!_prop_elements || index >= _typeInfo.properties.length || !_typeInfo.properties[index].elem_format)
            return null;
        return &_prop_elements[index];
    }

    ElemType!(Type, prop) prop_read(Type, string prop)() const
    {
        alias T = ElemType!(Type, prop);
        static if (is(T : BaseObject))
        {
            import manager.collection : get_item;
            EID eid = EID(prop_element(prop_index!(Type, prop)).read!ulong);
            // dynamic cast: the slot can rebind to a same-named sibling of another class
            return eid ? dyn_cast!T(get_item(eid.container)) : null;
        }
        else
            return prop_element(prop_index!(Type, prop)).read!T;
    }

    void prop_write(Type, string prop)(auto ref ElemType!(Type, prop) value)
    {
        enum index = prop_index!(Type, prop);
        static if (is(ElemType!(Type, prop) : BaseObject))
        {
            ulong eid = value ? EID(value.id).raw : 0;
            const(char)[] error = prop_element(index).try_write(eid);
            debug assert(error is null, tconcat("write to property '", prop, "' refused: ", error));
            if (error is null)
                _props_set |= ulong(1) << index;
        }
        else
        {
            StringResult r = elem_apply(this, *_typeInfo.properties[index], value);
            debug assert(r, tconcat("write to property '", prop, "' refused: ", r.message));
            if (r)
                _props_set |= ulong(1) << index;
        }
    }

    // get and set and reset (to default) properties
    final Variant get(scope const(char)[] property)
    {
        size_t index;
        auto p = properties().find(property, index);
        if (p && p.get)
            return p.get(this, *p);
        // TODO: should we return empty if the property doesn't exist; or should we complain somehow?
        return Variant();
    }

    final StringResult set(scope const(char)[] property, ref const Variant value)
    {
        if (is_destroyed(this))
            return StringResult("removed");
        size_t index;
        auto p = properties().find(property, index);
        if (!p)
            return set_unknown_property(property, value);
        if (!p.set || p.read_only)
            return StringResult(tconcat("Property '", property, "' is read-only"));
        auto r = p.set(value, this, *p);
        if (r)
        {
            // safety-net tracking for old-style classes; for new-style
            // the wrapper already did the same mark (idempotent OR).
            _props_set |= ulong(1) << index;
            mark_dirty(index);
        }
        return r;
    }

    StringResult set_unknown_property(scope const(char)[] property, ref const Variant value)
    {
        return StringResult(tconcat("No property '", property, "' for ", name[]));
    }

    final package StringResult sync_apply(scope const(char)[] property, ref const Variant value)
    {
        // the authority's echo bypasses the read-only gate: a proxy cannot recompute derived state
        size_t index;
        auto p = properties().find(property, index);
        if (!p)
            return set_unknown_property(property, value);
        if (!p.set)
            return StringResult(tconcat("Property '", property, "' is read-only"));
        auto r = p.set(value, this, *p);
        if (r)
        {
            _props_set |= ulong(1) << index;
            mark_dirty(index);
        }
        return r;
    }

    // null, or why the value could not be reset
    final const(char)[] reset(scope const(char)[] property)
    {
        if (is_destroyed(this))
            return "it was removed";
        size_t index;
        auto p = properties().find(property, index);
        if (!p)
            return "no such property";
        if (!p.set || p.read_only)
            return "it is read-only";
        ulong mask = ulong(1) << index;
        if (!(_props_set & mask))
            return null;
        Variant scratch;
        auto def = p.default_value(scratch);
        if (!def)
            return "it has no fixed default";
        StringResult r = p.set(*def, this, *p);
        if (!r)
            return r.message;
        _props_set &= ~mask;
        mark_dirty(index);
        return null;
    }

    final Variant gather(scope const(char)[][] patterns...)
    {
        auto values = Array!VariantKVP(Reserve, 16);
        foreach (p; properties().range())
        {
            if (!p.get)
                continue;

            bool add_item = false;
            if (!patterns)
                add_item = true;
            else foreach (pattern; patterns)
            {
                if (wildcard_match(pattern, p.name[]))
                {
                    add_item = true;
                    break;
                }
            }

            if (add_item)
                values.emplaceBack(p.name[], p.get(this, *p));
        }
        return Variant(values[]);
    }

    // get the whole config
    final Variant get_config()
        => gather();

    final void export_config(ref MutableString!0 buf, const(char)[] path)
    {
        bool any = false;
        auto props = properties();
        foreach (i; 0 .. props.length)
        {
            auto p = props[i];
            if (!p.get || !p.set || p.read_only)
                continue;
            if (!(_props_set & (1uL << i)))
                continue;
            if (p.name[] == "name" || p.name[] == "type" || p.name[] == "flags" || p.name[] == "disabled")
                continue;
            Variant v = p.get(this, *p);
            if (v.isNull)
                continue;
            if (!any)
            {
                buf.append(path, "/set ", name[]);
                any = true;
            }
            buf.append(' ', p.name[], '=');
            append_config_value(buf, v);
        }
        if (any)
            buf.append('\n');
    }

    final int opCmp(const BaseObject rhs) const pure
        => cast(int)(cast(long)_id.raw - cast(long)rhs._id.raw);

    final bool opEquals(const BaseObject rhs) const pure
        => _id == rhs._id;

protected:
    package const CollectionTypeInfo* _typeInfo;
    ulong _props_set;   // TODO: I wonder if this should move the sync state? trouble is, this needs to be known for initial sync :/
    ObjectFlags _flags;
    package bool _is_remote;
    package ushort _sync_slot = sync_slot_none;
    final package ulong props_set() const pure
        => _props_set;

    // validate configuration is in an operable state
    bool validate() const
        => true;

    pragma(inline, true)
    void mark_set(T, string[] props)() nothrow @nogc
    {
        mark_set(prop_mask!(T, props));
    }
    void mark_set(T, string prop)() nothrow @nogc
    {
        return mark_set!(T, [ prop ])();
    }

    pragma(inline, false)
    private final void mark_set(ulong mask)
    {
        _props_set |= mask;
        _mark_dirty(mask);
    }

    pragma(inline, true)
    void mark_assigned(T, string[] props)() nothrow @nogc
    {
        _props_set |= prop_mask!(T, props);
    }
    void mark_assigned(T, string prop)() nothrow @nogc
    {
        return mark_assigned!(T, [ prop ])();
    }

    final void mark_dirty(size_t prop_index) nothrow @nogc
    {
        return _mark_dirty(ulong(1) << prop_index);
    }

    final void _mark_dirty(ulong mask) nothrow @nogc
    {
        for (ushort slot = _sync_slot; slot != sync_slot_none; )
        {
            ref ss = sync_state(slot);
            ss.props_dirty |= mask;
            slot = ss.next;
        }
    }

    public final ushort attach_delta_slot(BaseObject owner) nothrow @nogc
    {
        ushort slot = sync_state_alloc(owner);
        sync_state(slot).next = _sync_slot;
        _sync_slot = slot;
        return slot;
    }

    public final void detach_delta_slot(ushort slot) nothrow @nogc
    {
        if (slot == sync_slot_none)
            return;
        if (_sync_slot == slot)
            _sync_slot = sync_state(slot).next;
        else
        {
            for (ushort prev = _sync_slot; prev != sync_slot_none; )
            {
                ref ps = sync_state(prev);
                if (ps.next == slot)
                {
                    ps.next = sync_state(slot).next;
                    break;
                }
                prev = ps.next;
            }
        }
        sync_state_free(slot);
    }

package(manager):
    final void prop_element_changed(ref const SampleUpdate update)
    {
        size_t index = update.element - _prop_elements;
        ref const Property p = *_typeInfo.properties[index];
        // a proxy's elements carry the authority's echo; reacting locally would drive absent hardware
        if (p.on_change && !_is_remote && !is_destroyed(this))
            p.on_change(this, update);
        mark_dirty(index);
    }

private:
    package CID _id;
    String _comment;
    Element* _prop_elements;

    void build_prop_elements()
    {
        auto props = _typeInfo.properties;
        bool any = false;
        foreach (p; props.range())
        {
            if (p.elem_format)
            {
                any = true;
                break;
            }
        }
        if (!any)
            return;

        void[] mem = alloc(props.length * Element.sizeof);
        (cast(ubyte[])mem)[] = 0;
        _prop_elements = cast(Element*)mem.ptr;

        foreach (i; 0 .. props.length)
        {
            auto p = props[i];
            if (!p.elem_format)
                continue;
            ref Element e = _prop_elements[i];
            e.initialize_bindings();
            e.id = p.name;
            e._eid = _id.element(cast(ushort)(i + 1)); // element index 0 is the container
            e.format = p.elem_format();
            e.access = p.read_only ? Access.read : Access.read_write;
            e.sampling_mode = SamplingMode.config;
            Variant scratch;
            const(Variant)* def = p.default_value(scratch);
            if (def && !def.isNull)
                e.try_set(*def);
            e.bind_property_owner(this); // after the default write: defaults are not changes
        }
    }
}

inout(T) dyn_cast(T)(inout(BaseObject) object) nothrow @nogc
    if (is(T : BaseObject) && !is(T == BaseObject))
    => is_kind_of(object, dyn_type_info!T()) ? cast(inout(T))cast(inout(void)*)object : null;

// a removed object stays in its collection until its shutdown completes, but takes no more changes
pragma(inline, false)
bool is_destroyed(const BaseObject object) nothrow @nogc
{
    const ActiveObject active = dyn_cast!ActiveObject(object);
    return active && active.destroyed;
}

class ActiveObject : BaseObject
{
    alias Properties = AliasSeq!(Elem!("running", bool, ReadOnly, PropFlags!"h"),
                                 Elem!("status", String, ReadOnly, NoDefault, PropFlags!"d"));
nothrow @nogc:

    this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(type_info, id, flags);

        if (flags & ObjectFlags.disabled)
        {
            _flags ^= ObjectFlags.disabled;
            _state = State.disabled;
        }

        _props_set |= (ulong(1) << prop_index!(typeof(this), "running")) |
                      (ulong(1) << prop_index!(typeof(this), "status"));
        write_status();
    }

    ~this()
    {
        assert((_state & _destroyed) || (_state & ~_disabled) == 0, "ActiveObject was started but not destroyed before destruction!");
    }


    // Properties...

    final override bool disabled() const pure
        => _state & _disabled;
    final override void disabled(bool value)
    {
        if (destroyed)
            return;
        if (value)
        {
            bool was_running = _state == State.running;
            _state |= _disabled;
            _state &= ~(_start | _fail);
            if (_state & _valid)
                _state |= _stop;
            if (was_running)
                set_offline();
        }
        else
            _state &= ~_disabled;
        mark_set!(typeof(this), "disabled")();
        mark_set!(typeof(this), "flags")();
        write_status();
    }

    final bool running() const pure
        => _state == State.running;

    // true from the call to destroy(), though shutdown may take a while yet
    final bool destroyed() const pure
        => (_state & _destroyed) != 0;

    final override ObjectFlags flags() const
    {
        return cast(ObjectFlags)(_flags |
                                 ((_state & _valid) || validate() ? ObjectFlags.none : ObjectFlags.invalid) |
                                 ((_state & _disabled) ? ObjectFlags.disabled :
                                 _state == State.running ? ObjectFlags.running : ObjectFlags.none));
    }

    // give a helpful status string, e.g. "Ready", "Disabled", "Error: <message>"
    const(char)[] status_message() const pure
    {
        const(char)[] detail = status_detail();
        if (detail)
            return detail;

        switch (_state)
        {
            case State.disabled:
            case State.stopping:
                return "Disabled";
            case State.destroying:
            case State.destroyed:
                return "Destroyed";
            case State.init_failed:
            case State.failure:
                return _fail_reason ? _fail_reason : "Failed";
            case State.validate:
                return "Invalid";
            case State.starting:
                return "Starting";
            case State.restarting:
                return "Restarting";
            case State.running:
                return "Running";
            default:
                assert(false, "Invalid state!");
        }
    }


    // Object API...

    final void restart()
        => restart_impl(true);

    // the shutdown runs on the state machine's next pass, outside the delivery that asked for it
    final void restart_deferred()
        => restart_impl(false);

    private void restart_impl(bool dispatch)
    {
        assert(!(_state & _destroyed), "Cannot restart a destroyed object!");

        if (is_remote)
            return;

        if (_state == State.init_failed)
        {
            set_state_impl(State.validate, dispatch);
            return;
        }

        if (_state & _valid)
            set_state_impl(cast(State)((_state & ~_start) | _stop), dispatch);
    }

    final override void destroy()
        => destroy_impl(true);

    private void destroy_impl(bool dispatch)
    {
        assert(!(_state & _destroyed), "destroy() called twice - bookkeeping bug");

        bool was_running = _state == State.running;
        bool stops = (_state & _valid) && !is_remote;   // a proxy runs no shutdown

        _state = stops ? State.destroying : State.destroyed;
        write_status();

        if (was_running)
            set_offline();

        log.info("destroyed");

        signal_state_change(StateSignal.destroyed);
        _subscribers.clear();

        if (!stops)
            super.destroy();    // no shutdown to run; detach and queue now
        else if (dispatch)
            do_update();        // start the teardown now; an async shutdown() continues on the state machine
    }

    final package void set_remote_state(StateSignal signal)
    {
        final switch (signal)
        {
            case StateSignal.online:
                if (_state == State.running)
                    return;
                _state = State.running;
                write_status();
                set_online();
                break;
            case StateSignal.offline:
                if (_state != State.running)
                    return;
                set_offline();
                _state = State.disabled;
                write_status();
                break;
            case StateSignal.destroyed:
                if (_state & _destroyed)
                    return;
                if (_state == State.running)
                    set_offline();
                _state = State.destroyed;
                write_status();
                signal_state_change(StateSignal.destroyed);
                _subscribers.clear();
                super.destroy();
                break;
            case StateSignal.link_up:
            case StateSignal.link_down:
                assert(false, "link state does not travel on the wire");
        }
    }

    final void subscribe(StateSignalHandler handler)
    {
        assert(!_subscribers[].contains(handler), "Already registered");
        version (TraceLifetimeSubscriptions)
            debug log.trace("new subscriber: ", handler.ptr);
        _subscribers ~= handler;
    }

    final void unsubscribe(StateSignalHandler handler) pure
    {
        version (TraceLifetimeSubscriptions)
            debug log.trace("remove subscriber: ", handler.ptr);
        _subscribers.removeFirstSwapLast(handler);
    }

protected:

    const(char)[] status_detail() const pure
        => null;

    enum ubyte _disabled   = 1 << 0;
    enum ubyte _destroyed  = 1 << 1;
    enum ubyte _start      = 1 << 2;
    enum ubyte _stop       = 1 << 3;
    enum ubyte _valid      = 1 << 4;
    enum ubyte _fail       = 1 << 5;

    enum State : ubyte
    {
        validate    = 0,
        init_failed = _fail,
        disabled    = _disabled,
        destroyed   = _disabled | _destroyed,
        running     = _valid,
        starting    = _start | _valid,
        restarting  = _stop | _valid,
        failure     = _fail | _stop | _valid,
        stopping    = _disabled | _stop | _valid,
        destroying  = _disabled | _destroyed | _stop | _valid,
    }

    State _state = State.validate;

    // set before returning error from startup(); shown through backoff; must be immortal (string literal)
    const(char)[] _fail_reason;

    final void set_state(State new_state)
        => set_state_impl(new_state, true);

    final void set_state_deferred(State new_state)
        => set_state_impl(new_state, false);

    private void set_state_impl(State new_state, bool dispatch)
    {
        assert(_state != State.destroyed, "Cannot change state of a destroyed object!");

        State old = _state;

        if (new_state == _state)
            return;
        _state = new_state;
        // held dedup makes redundant status writes free: an unchanged message stores and notifies nothing
        write_status();

        if (old == State.running)
        {
            set_offline();
            assert(_state == new_state, "a subscriber restarted or destroyed the object inside its offline signal - bookkeeping bug");

            if (_flags & ObjectFlags.temporary)
            {
                // destroy drives the machine itself; dispatching below would double-run it
                destroy_impl(dispatch);
                return;
            }
        }

        debug version (DebugStateFlow)
            if (!DebugType || type() == DebugType)
                debug log.trace("state change: ", old, " -> ", _state);

        switch (_state)
        {
            case State.init_failed:
                debug version (DebugStateFlow)
                    if (!DebugType || type() == DebugType)
                        debug log.trace("init fail - retry in ", _backoff_ms, "ms");
                goto case;
            case State.disabled:
                break;
            case State.destroyed:
                super.destroy();
                break;

            case State.running:
                _backoff_ms = 0;
                set_online();
                if (_state != State.running)
                    break;      // online() re-targeted us (restart, destroy)
                goto do_update;

            case State.starting:
                _last_init_attempt = getTime();
                _fail_reason = null;
                goto do_update;

            case State.validate:
            case State.restarting:
            case State.destroying:
            case State.stopping:
            case State.failure:
            do_update:
                if (dispatch)
                    do_update();
                break;

            default:
                assert(false, "Invalid state!");
        }
    }

    CompletionStatus startup()
        => CompletionStatus.complete;

    CompletionStatus shutdown()
        => CompletionStatus.complete;

    void update()
    {
    }

    final void set_online()
    {
        online();
        if (_state != State.running)
            return;
        signal_state_change(StateSignal.online);

        if (!(flags & ObjectFlags.temporary))
            log.notice("online");
        else
            log.trace("online");

        write_running(true);
        mark_set!(typeof(this), "flags")();
    }

    final void set_offline()
    {
        if (!(flags & ObjectFlags.temporary))
            log.notice("offline");
        else
            log.trace("offline");

        signal_state_change(StateSignal.offline);
        offline();

        write_running(false);
        mark_set!(typeof(this), "flags")();
    }

    void online()
    {
    }

    void offline()
    {
    }

    final void signal_link(bool up)
    {
        signal_state_change(up ? StateSignal.link_up : StateSignal.link_down);
    }

    // push the derived views: state transitions (and any subclass state feeding status_message)
    // write the elements the moment they change
    final void write_status()
    {
        prop_element(prop_index!(ActiveObject, "status")).try_write(status_message());
    }

    final void write_running(bool value)
    {
        prop_element(prop_index!(ActiveObject, "running")).try_write(value);
    }


package:
    final void do_update()
    {
        if (is_remote)
            return;

        switch (_state)
        {
            case State.disabled:
                // do nothing...
                break;

            case State.init_failed:
                if (getTime() - _last_init_attempt >= _backoff_ms.msecs)
                {
                    _backoff_ms = cast(ushort)(_backoff_ms == 0 ? 100 : min(_backoff_ms * 2, 60_000));
                    set_state(State.validate);
                }
                break;

            case State.validate:
                if (validate())
                    set_state(State.starting);
                break;

            case State.starting:
                CompletionStatus s = startup();
                if (_state != State.starting)
                    break;      // startup() re-targeted us (restart, destroy); its result is stale
                if (s == CompletionStatus.complete)
                    set_state(State.running);
                else if (s == CompletionStatus.error)
                    set_state(State.failure);
                break;

            case State.restarting:
            case State.stopping:
            case State.destroying:
            case State.failure:
                State entry = _state;
                CompletionStatus s = shutdown();
                debug assert(s != CompletionStatus.error, "shutdown() should not fail; just clear/reset the state!");
                if (_state != entry)
                    break;
                if (s == CompletionStatus.complete)
                    set_state_deferred(cast(State)(_state & ~(_stop | _valid)));
                break;

            case State.running:
                update();
                break;

            default:
                assert(false, "Invalid state!");
        }
    }

private:
    Array!StateSignalHandler _subscribers;
    MonoTime _last_init_attempt;
    ushort _backoff_ms = 0;

    void signal_state_change(StateSignal signal)
    {
        // TODO: there's a potential (yet unlikely) issue here...
        //       if a handler unsubscribes a handler *other than itself* during the callback, and
        //       that handler is before the current index, then some other handler(/s) may be skipped!

        for (size_t i = 0; i < _subscribers.length; )
        {
            auto handler = _subscribers[i];
            handler(this, signal);

            // handlers often un-subscribe during the callback, so check if it's still there before we increment
            if (i < _subscribers.length && _subscribers[i] is handler)
                i++;
        }

        foreach (h; _on_object_state[])
            h(this, signal);
    }
}


struct ObjectRef(Type)
{
    import manager.collection : get_id, get_item, Collection;
nothrow @nogc:
    static assert (is(Type : BaseObject), "Type must be a subclass of BaseObject");

    alias get this;

    this(Type object)
    {
        _id = object ? object.id : CID();
    }

    static if (is(typeof(Type.collection_id)))
    {
        this(const(char)[] name)
        {
            if (name.length)
                _id = Collection!Type().table.reserve(name, Type.collection_id);
        }
    }

    void opAssign(Type object)
    {
        _id = object ? object.id : CID();
    }

    inout(Type) get() inout pure
    {
        static if (is(Type == BaseObject))
            return cast(inout(Type))get_item(_id);
        else
            return cast(inout(Type))cast(void*)resolve_object_ref(_id, dyn_type_info!Type());
    }

    String name() const pure
        => get_id(_id);

    bool detached() const pure
        => get_item(_id) is null;

private:
    CID _id;
}

struct ObjectLog
{
nothrow @nogc:
    const(BaseObject) object;

    pragma(inline, true) void emergency(T...)(ref T args) { write_log_from(Severity.emergency, object, args); }
    pragma(inline, true) void alert(T...)(ref T args) { write_log_from(Severity.alert, object, args); }
    pragma(inline, true) void critical(T...)(ref T args) { write_log_from(Severity.critical, object, args); }
    pragma(inline, true) void error(T...)(ref T args) { write_log_from(Severity.error, object, args); }
    pragma(inline, true) void warning(T...)(ref T args) { write_log_from(Severity.warning, object, args); }
    pragma(inline, true) void notice(T...)(ref T args) { write_log_from(Severity.notice, object, args); }
    pragma(inline, true) void info(T...)(ref T args) { write_log_from(Severity.info, object, args); }
    pragma(inline, true) void debug_(T...)(ref T args) { write_log_from(Severity.debug_, object, args); }
    pragma(inline, true) void trace(T...)(ref T args) { write_log_from(Severity.trace, object, args); }

    pragma(inline, true) void emergencyf(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.emergency, object, fmt, args); }
    pragma(inline, true) void alertf(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.alert, object, fmt, args); }
    pragma(inline, true) void criticalf(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.critical, object, fmt, args); }
    pragma(inline, true) void errorf(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.error, object, fmt, args); }
    pragma(inline, true) void warningf(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.warning, object, fmt, args); }
    pragma(inline, true) void noticef(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.notice, object, fmt, args); }
    pragma(inline, true) void infof(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.info, object, fmt, args); }
    pragma(inline, true) void debugf(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.debug_, object, fmt, args); }
    pragma(inline, true) void tracef(T...)(const(char)[] fmt, ref T args) { write_logf_from(Severity.trace, object, fmt, args); }
}


template total_prop_count(T)
{
    static if (has_local_properties!T)
        enum num_props = T.Properties.length;
    else
        enum num_props = 0;
    static if (is(T S == super) && S.length && !is(S[0] == Object))
        enum total_prop_count = total_prop_count!S + num_props;
    else
        enum total_prop_count = num_props;
}

template prop_index(T, string prop)
{
    static if (is(T S == super) && S.length && !is(S[0] == Object))
        enum _parent_index = prop_index!(S[0], prop);
    else
        enum _parent_index = -2;
    static if (_parent_index >= 0)
        enum prop_index = _parent_index;
    else
    {
        static foreach (i, p; T.Properties)
        {
            static if (p.n[] == prop[])
                enum index = i;
        }
        static if (is(typeof(index)))
        {
            static if (_parent_index != -2)
                enum prop_index = total_prop_count!(S[0]) + index;
            else
                enum prop_index = index;
        }
        else
            enum prop_index = -1;
    }
}

enum prop_mask(T, string[] props) = () {
    ulong m = 0;
    static foreach (p; props)
    {{
        enum i = prop_index!(T, p);
        static assert(i >= 0, "Invalid property name '" ~ p ~ "' for type " ~ T.stringof);
        m |= ulong(1) << i;
    }}
    return m;
}();

struct PropertyList
{
nothrow @nogc:

    const(PropertyStrip)* strip = &empty_property_strip;

    size_t length() const pure
        => strip.length;

    pragma(inline, true)
    const(Property)* opIndex(size_t index) const pure
        => property_at(strip, index);

    pragma(inline, true)
    PropertyRange range() const pure
        => PropertyRange(this);

    const(Property)* find(scope const(char)[] name, out size_t index) const
    {
        foreach (i; 0 .. length)
        {
            auto p = property_at(strip, i);
            if (p.name[] == name)
            {
                index = i;
                return p;
            }
        }
        return null;
    }

private:
    pragma(inline, false)
    static const(Property)* property_at(const(PropertyStrip)* current, size_t index) pure
    {
        assert(index < current.length);
        while (index < current.first)
            current = current.parent;
        return &current.local[index - current.first];
    }
}

struct PropertyRange
{
nothrow @nogc:

    pragma(inline, true)
    bool empty() const pure
        => _index == _list.length;

    pragma(inline, true)
    const(Property)* front() const pure
        => this[0];

    pragma(inline, true)
    void popFront() pure
    {
        ++_index;
    }

    pragma(inline, true)
    const(Property)* opIndex(size_t offset) const pure
        => _list[_index + offset];

private:
    PropertyList _list;
    uint _index;
}

package struct PropertyStrip
{
    const(PropertyStrip)* parent;
    const(Property)* local;
    ushort first, length;
}

// Point at flash so LDC keeps even the empty strip out of .bss.
private __gshared const PropertyStrip empty_property_strip = PropertyStrip(null, MaterialProperties!BaseObject.ptr, 0, 0);

package template property_strip(T)
{
    static if (is(T == BaseObject))
        enum const(PropertyStrip)* parent = null;
    else
        enum parent = property_strip!(BaseClassOf!T);

    static if (has_local_properties!T && T.Properties.length != 0)
    {
        enum count = total_prop_count!T;
        static assert(count <= ushort.max);
        static const PropertyStrip strip = PropertyStrip(parent, MaterialProperties!T.ptr,
            count - T.Properties.length, count);
        enum property_strip = &strip;
    }
    else
        enum property_strip = parent;
}

void register_object_state_handler(StateSignalHandler handler) nothrow @nogc
{
    _on_object_state ~= handler;
}

ushort sync_state_alloc(BaseObject channel) nothrow @nogc
{
    ushort slot;
    if (_free_sync_slots.length > 0)
    {
        slot = _free_sync_slots[$ - 1];
        _free_sync_slots.popBack();
    }
    else
    {
        assert(_sync_states.length < sync_slot_none, "too many sync slots");
        slot = cast(ushort)_sync_states.length;
        _sync_states ~= SyncState();
    }
    ref ss = _sync_states[slot];
    ss.channel = channel;
    ss.props_dirty = 0;
    ss.next = sync_slot_none;
    return slot;
}

void sync_state_free(ushort slot) nothrow @nogc
{
    assert(slot < _sync_states.length);
    ref ss = _sync_states[slot];
    ss.channel = null;
    ss.props_dirty = 0;
    ss.next = sync_slot_none;
    _free_sync_slots ~= slot;
}

ref SyncState sync_state(ushort slot) nothrow @nogc
{
    return _sync_states[slot];
}


private:

__gshared Array!StateSignalHandler _on_object_state;

__gshared Array!SyncState _sync_states;
__gshared Array!ushort _free_sync_slots;

enum has_local_properties(Type) = Alias!(_check([__traits(derivedMembers, Type)]));

bool _check(scope string[] members)
{
    assert(__ctfe);
    foreach (m; members)
        if (m == "Properties")
            return true;
    return false;
}

template MaterialProperties(Type)
{
    enum Count = Type.Properties.length;
    auto _make()
    {
        assert(__ctfe);
        Property[Count] r;
        static foreach (i; 0 .. Count)
        {
            static if (is(typeof(Type.Properties[i].is_elem)))
                r[i] = Property.create_elem!(Type.Properties[i], prop_index!(Type, Type.Properties[i].n))();
            else
                r[i] = Property.create!(Type.Properties[i].n, Type.Properties[i].p, Type.Properties[i].c, Type.Properties[i].f, Type.Properties[i].opts)();
        }
        return r;
    }
    __gshared const MaterialProperties = _make();
}

package void append_config_value(ref MutableString!0 buf, ref const Variant v)
{
    if (v.isArray)
    {
        foreach (i; 0 .. v.length)
        {
            if (i > 0)
                buf.append(',');
            append_config_value(buf, v[i]);
        }
        return;
    }
    {
        import manager.expression : Script;
        if (v.isUser!Script)
        {
            buf.append('{', v.asUser!Script.source, '}');
            return;
        }
    }
    if (v.isString)
    {
        buf.append('"');
        foreach (c; v.asString)
        {
            if (c == '"' || c == '\\' || c == '$')
                buf.append('\\');
            buf.append(c);
        }
        buf.append('"');
        return;
    }
    buf.append(v);
}

// '*' always, 'd' default, 'h' hidden
ubyte parse_prop_flags(string flags) pure
{
    ubyte r = flags.contains('*') ? 1 : 0;
    r |= flags.contains('d') ? 2 : 0;
    r |= flags.contains('h') ? 4 : 0;
    return r;
}

template FindElemOpt(string kind, Opts...)
{
    alias FindElemOpt = AliasSeq!();
    static foreach (Opt; Opts)
        static if (Opt.kind == kind)
            FindElemOpt = AliasSeq!(FindElemOpt, Opt);
}

template elem_decl(Type, string prop)
{
    static if (has_local_properties!Type)
    {
        static foreach (P; Type.Properties)
            static if (is(typeof(P.is_elem)) && P.n == prop)
                alias local = P;
    }
    static if (is(typeof(local)))
        alias elem_decl = local;
    else static if (is(Type S == super) && S.length && !is(S[0] == Object))
        alias elem_decl = elem_decl!(S[0], prop);
    else
        static assert(false, "no element-backed property '" ~ prop ~ "' on " ~ Type.stringof);
}

alias ElemType(Type, string prop) = elem_decl!(Type, prop).T;

template FilterOverloads(alias Filter, alias Symbol)
{
    import urt.meta : AliasSeq;
    alias Parent = __traits(parent, Symbol);
    enum string Identifier = __traits(identifier, Symbol);

    alias FilterOverloads = AliasSeq!();
    static foreach (Overload; __traits(getOverloads, Parent, Identifier))
        static if (Filter!Overload)
            FilterOverloads = AliasSeq!(FilterOverloads, Overload);
}

template IsGetter(alias Func)
{
    static if (is(typeof(&Func) == R function(Args) nothrow @nogc, R, Args...))
        enum IsGetter = Args.length == 0 && !is(R == void);
    else
        enum IsGetter = false;
}

template IsSetter(alias Func)
{
    static if (is(typeof(&Func) == R function(Args) nothrow @nogc, R, Args...))
        enum IsSetter = Args.length == 1;
    else static if (is(typeof(&Func) == R function(Arg...) nothrow @nogc, R, Arg))
        enum IsSetter = true;
    else
        enum IsSetter = false;
}

template HasSuggest(alias Func)
{
    static if (is(typeof(&Func) == R function(Args) nothrow @nogc, R, Args...) && IsSetter!Func)
        enum HasSuggest = is(typeof(suggest_completion!(Args[0])));
    else
        enum HasSuggest = false;
}


Variant SynthGetter(Getters...)(BaseObject item, ref const Property) nothrow @nogc
{
    static assert(Getters.length == 1, "Only one getter overload is allowed for a property");
    alias Getter = Getters[0];

    alias Type = __traits(parent, Getter);
    Type instance = cast(Type)cast(void*)item;

    alias Result = ReturnType!(__traits(child, instance, Getter));
    alias Value = Unqual!Result;
    static if (is(Result == Variant))
        return __traits(child, instance, Getter)();
    else static if (is(Value == byte) || is(Value == short))
        return box_property_integer!int(__traits(child, instance, Getter)());
    else static if (is(Value == ubyte) || is(Value == ushort))
        return box_property_integer!uint(__traits(child, instance, Getter)());
    else static if (is(Value == int) || is(Value == uint) || is(Value == long) || is(Value == ulong))
        return box_property_integer!Value(__traits(child, instance, Getter)());
    else
        return to_variant(__traits(child, instance, Getter)());
}

Variant box_property_integer(T)(T value)
{
    version (Tiny)
        pragma(inline, false);
    return to_variant(value);
}


StringResult SynthSetter(Setters...)(ref const Variant value, BaseObject item, ref const Property) nothrow @nogc
{
    alias Type = __traits(parent, Setters[0]);
    Type instance = cast(Type)cast(void*)item;

    const(char)[] error;
    static foreach (Setter; Setters)
    {{
        alias PropType = Parameters!Setter[0];
        PropType arg;
        error = from_variant(value, arg);
        if (!error)
        {
            alias RT = ReturnType!Setter;
            static if (is(RT : StringResult))
                return __traits(child, instance, Setter)(arg.move);
            else static if (is(RT : const(char)[]))
                return StringResult(__traits(child, instance, Setter)(arg.move));
            else static if (is(RT == void))
            {
                __traits(child, instance, Setter)(arg.move);
                return StringResult.success;
            }
            else
                static assert(false, "Setter must return void, const(char)[], or StringResult");
        }
    }}
    if (Setters.length == 1)
        return StringResult(error);
    return StringResult(tconcat("Couldn't set property '" ~ __traits(identifier, Setters[0]) ~ "' with value: ", value));
}

// The machinery instantiates per value type, never per property: everything property-specific
// travels as data in the Property. Only a declared Check! costs a per-declaration shim.
Variant elem_get(BaseObject item, ref const Property p) nothrow @nogc
    => item._prop_elements[p.index].value;

StringResult elem_apply(T)(BaseObject item, ref const Property p, auto ref T value) nothrow @nogc
{
    if (p.check)
    {
        if (const(char)[] error = p.check(item, &value))
            return StringResult(error);
    }
    return StringResult(item._prop_elements[p.index].try_write(value));
}

StringResult elem_set(T)(ref const Variant value, BaseObject item, ref const Property p) nothrow @nogc
{
    T arg;
    if (const(char)[] error = from_variant(value, arg))
        return StringResult(error);
    return elem_apply(item, p, arg.move);
}

StringResult elem_ref_set(ref const Variant value, BaseObject item, ref const Property p) nothrow @nogc
    => StringResult(item._prop_elements[p.index].try_set(value));

const(char)[] CheckShim(alias fn, T)(BaseObject item, void* value) nothrow @nogc
{
    static if (__traits(isStaticFunction, fn))
        return fn(*cast(T*)value);
    else
    {
        alias Type = __traits(parent, fn);
        Type instance = cast(Type)cast(void*)item;
        return __traits(child, instance, fn)(*cast(T*)value);
    }
}

alias null_default = Variant.string_literal!"";
immutable Variant empty_array_default = Variant((Variant[]).init);
immutable Variant integer_default = () { int zero; return Variant(zero); }(); // a literal 0 would be boxed as a bool

void set_default(T, alias value, bool type_init = false)(ref Property prop) nothrow @nogc
{
    static if (is(T == String) && is(typeof(value) : const(char)[]))
        prop.default_literal = &Variant.string_literal!value;
    else static if (is(T == E[], E) && !is(T : const(char)[]) && (cast(T)value).length == 0)
        prop.default_literal = &empty_array_default;
    else static if (type_init && !is(T == ObjectRef!C, C) && __traits(compiles, &Variant.embedded_init!T))
        prop.default_literal = &Variant.embedded_init!T;
    else static if ((!type_init || !ValidUserType!T) && __traits(compiles, { enum boxed = to_variant(cast(T)value); }))
    {
        static immutable Variant literal = to_variant(cast(T)value);
        prop.default_literal = &literal;
    }
    else
    {
        prop.options |= Property.function_default_bit;
        prop.make_default = &make_default_value!(T, value);
    }
}

void make_default_value(T, alias value)(Variant* dest) nothrow @nogc
{
    // Field initialization passes the destination straight through to the boxer.
    struct Storage
    {
        Variant boxed;

        pragma(inline, true) this(T initial) nothrow @nogc
        {
            boxed = to_variant(initial);
        }
    }

    (cast(Storage*)dest).__ctor(cast(T)value);
}

FormatId ElemFormat(alias Decl)() nothrow @nogc
{
    __gshared FormatId cached = FormatId.invalid;
    if (cached.valid)
        return cached;

    import manager.sample : register_constraint;
    import manager.series : Constraint, data_format_of, Scalar;

    static if (is(Decl.T : BaseObject))
        DataFormat format = DataFormat(ValueType.u64, SeriesKind.held, collection_type_info!(Decl.T)());
    else
        DataFormat format = data_format_of!(Decl.T)();

    alias Mn = FindElemOpt!("min", Decl.opts);
    alias Mx = FindElemOpt!("max", Decl.opts);
    static if (Mn.length || Mx.length)
    {
        Constraint c;
        static if (Mn.length)
        {
            c.min = Scalar.of(cast(Decl.T)Mn[0].value);
            c.has |= Constraint.Has.min;
        }
        static if (Mx.length)
        {
            c.max = Scalar.of(cast(Decl.T)Mx[0].value);
            c.has |= Constraint.Has.max;
        }
        format.constraint = register_constraint(c);
    }

    cached = register_format(format);
    return cached;
}

void ElemOnChange(alias fn)(BaseObject item, ref const SampleUpdate update) nothrow @nogc
{
    alias Type = __traits(parent, fn);
    Type instance = cast(Type)cast(void*)item; // static cast: the handler only ever binds to its own class
    static if (is(typeof(__traits(child, instance, fn)(update))))
        __traits(child, instance, fn)(update);  // handlers that care receive previous+new
    else
        __traits(child, instance, fn)();
}

template SynthSuggest(Setters...)
{
    // synth suggest function only if there's more than one.
    static if (Setters.length == 1)
    {
        alias PropType = Parameters!(Setters[0])[0];
        alias SynthSuggest = suggest_completion!PropType;
    }
    else
    {
        Array!String SynthSuggest(const(char)[] arg) nothrow @nogc
        {
            Array!String tokens;
            static foreach (Setter; Setters)
            {{
                alias PropType = Parameters!Setter[0];
                static if (is(typeof(suggest_completion!PropType)))
                    tokens ~= suggest_completion!PropType(arg);

                // TODO: also support types with a suggest member function...
            }}

            // TODO: sort and de-duplicate the tokens...

            return tokens;
        }
    }
}

pragma(inline, false)
bool is_kind_of(const(BaseObject) object, const(DynTypeInfo)* target) pure nothrow @nogc
{
    if (object is null)
        return false;
    for (const(DynTypeInfo)* type_info = &object._typeInfo.dyn_type; type_info; type_info = type_info.parent)
        if (type_info is target)
            return true;
    return false;
}

pragma(inline, false)
BaseObject resolve_object_ref(CID id, const(DynTypeInfo)* target) pure
{
    import manager.collection : get_item;
    BaseObject object = get_item(id);
    return is_kind_of(object, target) ? object : null;
}


unittest
{
    import urt.mem : alloc, free;

    static abstract class Parent : BaseObject
    {
    nothrow @nogc:
        enum type_name = "destructor-test";
        enum collection_id = cast(CollectionType)0;
        uint* destroyed;

        this(CID id, uint* destroyed)
        {
            super(collection_type_info!Parent(), id);
            this.destroyed = destroyed;
        }

        ~this() { *destroyed |= 1; }
    }

    static final class Child : Parent
    {
    nothrow @nogc:
        this(CID id, uint* destroyed) { super(id, destroyed); }
        ~this() { *destroyed |= 2; }
    }

    uint destroyed;
    BaseObject object = alloc!Child(CID(1), &destroyed);
    free(object);
    assert(destroyed == 3, "free through BaseObject runs the derived and parent destructors");
}

unittest
{
    import urt.mem;
    import urt.si.quantity : Quantity;
    import urt.si.unit : ScaledUnit, Second, Watt;
    import manager.collection : item_table;

    assert(BaseObject.check_name("7") && BaseObject.check_name("a:b") && BaseObject.check_name("") is null && BaseObject.check_name("eth7") is null && BaseObject.check_name("7a") is null);

    Property missing, bytes, words, string_prop;
    Variant scratch;
    assert(missing.default_value(scratch) is null);
    set_default!(ubyte[], null)(bytes);
    set_default!(ushort[], null)(words);
    set_default!(const(char)[], null)(string_prop);
    const(Variant)* empty = bytes.default_value(scratch);
    assert(empty is bytes.default_literal && empty is words.default_value(scratch));
    assert(empty.isArray && empty.length == 0);
    assert(string_prop.default_value(scratch).isNull);

    enum TestMode : ubyte { idle, run, fault }

    static abstract class ElemTestBase : BaseObject
    {
    nothrow @nogc:

        ~this() {}

        this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags)
        {
            super(type_info, id, flags);
        }
    }

    static abstract class ElemTestSibling : ElemTestBase
    {
    nothrow @nogc:

        ~this() {}

        this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags)
        {
            super(type_info, id, flags);
        }
    }

    static final class ActiveTestObject : ActiveObject
    {
        enum type_name = "active-test";
        enum collection_id = cast(CollectionType)0;
    nothrow @nogc:

        ~this() {}

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!ActiveTestObject(), id, flags);
        }
    }

    static final class ElemTestObject : ElemTestBase
    {
        enum type_name = "elem-test";
        enum collection_id = cast(CollectionType)0;

        alias Properties = AliasSeq!(Elem!("gain", uint, Default!7, Min!1, Max!10, OnChange!bump),
                                     Elem!("checked", uint, Check!checked_check),
                                     Elem!("mode", TestMode, Default!(TestMode.idle), OnChange!mode_changed),
                                     Elem!("label", String, Default!"initial charger label"),
                                     Elem!("link", bool, ReadOnly),
                                     Elem!("offset", uint),
                                     Elem!("timeout", Duration, Default!(msecs(800))),
                                     Elem!("power", Quantity!(int, ScaledUnit(Watt))),
                                     Elem!("delay", Quantity!(int, ScaledUnit(Second, -3))),
                                     Elem!("peer", ElemTestObject),
                                     Elem!("ratio", float, Default!0.5f, Min!0.0f, Max!1.0f));
    nothrow @nogc:

        ~this() {}

        bool cascade;
        Element* retire;
        ElemTestObject retire_owner;
        uint stale_deliveries;
        uint changes;
        uint checks;
        String last_previous;

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!ElemTestObject(), id, flags);
        }

        void bump()
        {
            ++changes;
            if (retire_owner)
            {
                item_table(0).remove(retire_owner.id);
                free(retire_owner);
                retire_owner = null;
            }
            if (retire)
            {
                retire.teardown();
                retire.subscribe(&replacement);
            }
            if (cascade)
                prop_write!(ElemTestObject, "mode")(TestMode.idle);
        }

        void replacement(ref const SampleUpdate)
        {
            ++stale_deliveries;
        }

        const(char)[] checked_check(ref uint value)
        {
            ++checks;
            return value > 10 ? "check refused" : null;
        }

        void mode_changed(ref const SampleUpdate update)
        {
            import urt.mem;
            last_previous = update.previous.tstring.make_string();
        }
    }

    static final class LifecycleTestObject : ActiveObject
    {
        alias Properties = AliasSeq!(Elem!("first", uint, OnChange!restart),
                                     Elem!("second", uint, OnChange!restart));
        enum type_name = "lifecycle-test";
        enum collection_id = cast(CollectionType)0;
    nothrow @nogc:

        ~this() {}

        uint startups, shutdowns, holds;
        bool restart_online;

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!LifecycleTestObject(), id, flags);
        }

        override void online()
        {
            if (restart_online)
                restart();
        }

        override CompletionStatus startup()
        {
            ++startups;
            return CompletionStatus.complete;
        }

        override CompletionStatus shutdown()
        {
            ++shutdowns;
            if (holds)
            {
                --holds;
                return CompletionStatus.continue_;
            }
            return CompletionStatus.complete;
        }
    }

    auto table = &item_table(0);
    ElemTestObject o = alloc!ElemTestObject(table.allocate("elem-test-o", 0));
    table.bind(o.id, o);
    enum gain = prop_index!(ElemTestObject, "gain");
    static assert(property_strip!ActiveTestObject is property_strip!ActiveObject);
    auto property_list = collection_type_info!ElemTestObject().properties;
    assert(PropertyList.init.length == 0);
    assert(PropertyList.init.range().empty);
    assert(property_list.length == total_prop_count!ElemTestObject);
    assert(property_list[0].name[] == "name");
    assert(property_list[gain].name[] == "gain");
    assert(property_list[gain + 1].name[] == "checked");
    size_t visited;
    foreach (p; property_list.range())
        assert(p is property_list[visited++]);
    assert(visited == property_list.length);
    size_t found;
    assert(property_list.find("gain", found) is property_list[gain] && found == gain);

    static assert(is(typeof(dyn_cast!ElemTestObject(cast(BaseObject)null)) == ElemTestObject));
    static assert(is(typeof(dyn_cast!ElemTestObject(cast(const(BaseObject))null)) == const(ElemTestObject)));
    static assert(is(typeof(dyn_cast!ElemTestObject(cast(immutable(BaseObject))null)) == immutable(ElemTestObject)));
    assert(dyn_cast!ElemTestObject(cast(BaseObject)o) is o);
    assert(dyn_cast!ElemTestBase(cast(BaseObject)o) is o);
    assert(dyn_cast!ActiveObject(o) is null);
    assert(dyn_type_info!ElemTestObject() is &o._typeInfo.dyn_type);
    assert(dyn_type_info!ElemTestObject().parent is &DynTypeOf!ElemTestBase.info);
    assert(&DynTypeOf!ElemTestBase.info !is &DynTypeOf!ElemTestSibling.info);
    const(BaseObject) const_o = o;
    assert(dyn_cast!ElemTestObject(const_o) is o);

    assert(dyn_cast!ElemTestSibling(o) is null);
    assert(dyn_cast!ElemTestObject(cast(BaseObject)null) is null);

    assert(dyn_type_info!ActiveTestObject().parent is &DynTypeOf!ActiveObject.info);

    // declared defaults apply at construction and are not "changes"
    assert(o.prop_read!(ElemTestObject, "gain") == 7);
    assert(o.get("gain").asLong == 7);
    assert(o.changes == 0);
    assert(!(o.props_set & (ulong(1) << gain)));

    // console-shaped writes convert, validate, store, and notify
    static struct Observer
    {
        ElemTestObject owner;
        uint observed_changes;
        String observed_previous;

        void receive(ref const SampleUpdate update) nothrow @nogc
        {
            observed_changes = owner.changes;
            observed_previous = owner.last_previous;
        }
    }
    Observer observer = Observer(o);
    o.prop_element(gain).subscribe(&observer.receive);
    Variant v = Variant(5);
    assert(o.set("gain", v));
    assert(observer.observed_changes == 1);
    o.prop_element(gain).unsubscribe(&observer.receive);
    assert(o.prop_read!(ElemTestObject, "gain") == 5);
    assert(o.changes == 1);
    assert(o.props_set & (ulong(1) << gain));

    // held dedup: an equal write is not a change
    assert(o.set("gain", v));
    assert(o.changes == 1);

    Variant checked = Variant(6);
    assert(o.set("checked", checked));
    assert(o.prop_read!(ElemTestObject, "checked") == 6);
    Variant refused = Variant(11);
    StringResult check_result = o.set("checked", refused);
    assert(check_result.failed && check_result.message == "check refused");
    assert(o.prop_read!(ElemTestObject, "checked") == 6);
    assert(o.checks == 2);

    // constraints refuse with their own message; nothing stores, nothing notifies
    Variant big = Variant(20);
    StringResult r = o.set("gain", big);
    assert(r.failed && r.message == "above maximum");
    assert(o.prop_read!(ElemTestObject, "gain") == 5);
    assert(o.changes == 1);
    Variant nan_text = Variant("nan"), nan_value = Variant(double.nan);
    assert(o.set("ratio", nan_text).message == "Invalid float value");
    assert(o.set("ratio", nan_value).message == "not a number");
    assert(o.prop_read!(ElemTestObject, "ratio") == 0.5f);

    // enums arrive as strings from the console; change handlers see the previous value
    Variant mode = Variant("run");
    assert(o.set("mode", mode));
    assert(o.prop_read!(ElemTestObject, "mode") == TestMode.run);
    assert(o.last_previous[] == "idle");

    // text properties store through the same path
    assert(o.prop_read!(ElemTestObject, "label") == "initial charger label");
    Variant label = Variant("charger");
    assert(o.set("label", label));
    assert(o.prop_read!(ElemTestObject, "label") == "charger");

    o.reset("label");
    assert(o.prop_read!(ElemTestObject, "label") == "initial charger label");

    // typed internal writes ride the same path
    o.prop_write!(ElemTestObject, "gain")(9u);
    assert(o.prop_read!(ElemTestObject, "gain") == 9);
    assert(o.changes == 2);

    // reset restores the declared default through the ordinary write path
    o.reset("gain");
    assert(o.prop_read!(ElemTestObject, "gain") == 7);
    assert(o.changes == 3);
    assert(!(o.props_set & (ulong(1) << gain)));

    // per-T synthesis: same-typed properties share one setter, and the getter is universal
    enum offset = prop_index!(ElemTestObject, "offset");
    assert(o.properties[gain].set is o.properties[offset].set);
    assert(o.properties[gain].set !is o.properties[prop_index!(ElemTestObject, "mode")].set);
    assert(o.properties[gain].get is o.properties[prop_index!(ElemTestObject, "label")].get);

    // read-only: refused at both external entries, still written by the owner
    enum link = prop_index!(ElemTestObject, "link");
    Variant on = Variant(true);
    StringResult ro = o.set("link", on);
    assert(ro.failed && ro.message == "Property 'link' is read-only");
    assert(o.prop_read!(ElemTestObject, "link") == false);
    o.prop_write!(ElemTestObject, "link")(true);
    assert(o.prop_read!(ElemTestObject, "link") == true);
    o.reset("link");
    assert(o.prop_read!(ElemTestObject, "link") == true);
    assert(o.prop_element(link).access == Access.read);
    assert(o.prop_element(gain).access == Access.read_write);

    // Duration round-trips: the declared default applies, strings parse, and the box comes back as a duration
    assert(o.prop_read!(ElemTestObject, "timeout") == msecs(800));
    char[16] text;
    Variant boxed = o.get("timeout");
    assert(text[0 .. boxed.toString(text, null, null)] == "800ms");
    Variant timeout = Variant("5s");
    assert(o.set("timeout", timeout));
    assert(o.prop_read!(ElemTestObject, "timeout") == seconds(5));
    assert(o.get("timeout").asDuration == seconds(5));
    o.prop_write!(ElemTestObject, "timeout")(msecs(1500));
    assert(o.get("timeout").asDuration == msecs(1500));
    timeout = Variant("10min");
    assert(o.set("timeout", timeout) && o.get("timeout").asDuration == seconds(600));
    assert(timeout.fromString("10min") == 5);
    assert(o.set("timeout", timeout) && o.get("timeout").asDuration == seconds(600));
    assert(timeout.fromString("10m") == 3);
    assert(!o.set("timeout", timeout) && o.get("timeout").asDuration == seconds(600));
    timeout = Variant("10m");
    assert(!o.set("timeout", timeout));

    // Quantity round-trips through both doors and boxes with its unit
    o.prop_write!(ElemTestObject, "power")(Quantity!(int, ScaledUnit(Watt))(240));
    assert(o.prop_read!(ElemTestObject, "power").value == 240);
    assert(o.get("power").asQuantity!double().value == 240);
    Variant power = Variant("100W");
    assert(o.set("power", power));
    assert(o.prop_read!(ElemTestObject, "power").value == 100);

    // durations and seconds-dimension quantities interchange at every boundary: a Variant
    // stores a Duration as Quantity!(long, Nanosecond), so the generic paths do the work
    Variant five_s = Variant(Quantity!long(5, ScaledUnit(Second)));
    assert(o.set("timeout", five_s));                       // quantity -> Duration element, scale-adjusted
    assert(o.prop_read!(ElemTestObject, "timeout") == seconds(5));
    Variant dur = Variant(msecs(1500));
    assert(o.set("delay", dur));                            // duration -> millisecond quantity element
    assert(o.prop_read!(ElemTestObject, "delay").value == 1500);
    assert(!o.set("power", dur));                           // the dimension gate still holds

    // property EIDs are (object CID, prop index + 1); resolution indexes the property block
    assert(o.prop_element(gain).eid == o.id.element(cast(ushort)(gain + 1)));
    assert(o.find_prop_element(cast(ushort)(gain + 1)) is &o.prop_element(gain));
    assert(o.find_prop_element(0) is null);                                     // the container, not a property
    assert(o.find_prop_element(1) is null);                                     // legacy property, not element-backed
    assert(o.find_prop_element(cast(ushort)(o.properties.length + 1)) is null); // out of range

    // reference properties: the edge converts name <-> id, storage is an EID
    ElemTestObject target = alloc!ElemTestObject(table.allocate("ref-target", 0));
    table.bind(target.id, target);
    Variant peer = Variant("ref-target");
    assert(o.set("peer", peer));
    assert(o.prop_read!(ElemTestObject, "peer") is target);
    assert(o.get("peer").asString == "ref-target");

    // the ref tracks the name's slot: destruction tombstones, recreation at the name rebinds
    table.remove(target.id);
    assert(o.prop_read!(ElemTestObject, "peer") is null);
    ElemTestObject target2 = alloc!ElemTestObject(table.allocate("ref-target", 0));
    table.bind(target2.id, target2);
    assert(o.prop_read!(ElemTestObject, "peer") is target2);
    free(target);

    // a forward reference reserves its id: the write succeeds before the target exists
    Variant later = Variant("ref-later");
    assert(o.set("peer", later));
    assert(o.prop_read!(ElemTestObject, "peer") is null);
    ElemTestObject target3 = alloc!ElemTestObject(table.allocate("ref-later", 0));
    table.bind(target3.id, target3);
    assert(o.prop_read!(ElemTestObject, "peer") is target3);

    // the typed door writes the id straight in; null clears
    o.prop_write!(ElemTestObject, "peer")(target2);
    assert(o.get("peer").asString == "ref-target");
    o.prop_write!(ElemTestObject, "peer")(null);
    assert(o.prop_read!(ElemTestObject, "peer") is null);
    assert(o.get("peer").isNull);

    table.remove(target2.id);
    table.remove(target3.id);
    free(target2);
    free(target3);

    // The originator is skipped independently of the property owner, including in a batch.
    import manager.element : begin_commit, end_commit;
    Element* gain_element = &o.prop_element(gain);
    assert(gain_element.parent is null);
    gain_element.subscribe(&observer.receive);
    uint changes = o.changes;
    uint observed = observer.observed_changes;
    begin_commit();
    assert(gain_element.try_write(8u, getSysTime(), &observer.receive) is null);
    assert(o.changes == changes);
    end_commit();
    assert(o.changes == changes + 1 && observer.observed_changes == observed);

    gain_element.unsubscribe(&observer.receive);
    // The first observer sees both a later property's owner and the owner of a
    // write it triggers. The explicit nested scope must not flush early.
    o.last_previous = String();
    o.cascade = true;
    enum offset_element = prop_index!(ElemTestObject, "offset");
    o.prop_element(offset_element).subscribe(&observer.receive);
    begin_commit();
    o.prop_write!(ElemTestObject, "offset")(3u);
    begin_commit();
    o.prop_write!(ElemTestObject, "gain")(9u);
    end_commit();
    assert(o.changes == changes + 1 && !observer.observed_previous);
    end_commit();
    assert(observer.observed_changes == changes + 2 && observer.observed_previous[] == "run");
    o.prop_element(offset_element).unsubscribe(&observer.receive);
    o.cascade = false;
    assert(gain_element.try_write(6u) is null);
    assert(o.changes == changes + 3);

    // Reusing the subscriber list makes a stale delivery observable after teardown.
    ElemTestObject doomed = alloc!ElemTestObject(table.allocate("doomed", 0));
    table.bind(doomed.id, doomed);
    doomed.prop_element(gain).subscribe(&o.replacement);
    begin_commit();
    o.prop_write!(ElemTestObject, "gain")(8u);
    doomed.prop_write!(ElemTestObject, "gain")(9u);
    o.retire_owner = doomed;
    end_commit();
    assert(o.retire_owner is null && o.stale_deliveries == 0);

    o.retire = gain_element;
    assert(gain_element.try_write(7u) is null);
    assert(o.changes == changes + 5 && o.stale_deliveries == 0);

    table.remove(o.id);
    free(o);

    // a proxy (is_remote) stores echoed values but never runs on_change side effects
    ElemTestObject proxy = alloc!ElemTestObject(table.allocate("elem-test-proxy", 0), ObjectFlags.remote);
    table.bind(proxy.id, proxy);
    Variant echoed = Variant(3);
    assert(proxy.set("gain", echoed));
    assert(proxy.prop_read!(ElemTestObject, "gain") == 3);
    assert(proxy.changes == 0);

    // read-only refuses the console but not the authority's echo
    Variant lk = Variant(true);
    assert(!proxy.set("link", lk));
    assert(proxy.sync_apply("link", lk));
    assert(proxy.prop_read!(ElemTestObject, "link") == true);
    table.remove(proxy.id);
    free(proxy);

    static struct Watcher
    {
    nothrow @nogc:
        StateSignal[4] seen;
        uint count;
        void on_signal(ActiveObject, StateSignal signal)
        {
            if (count < seen.length)
                seen[count] = signal;
            ++count;
        }
    }

    // A sibling can claim the same slot while the original reference survives.
    auto first_target = alloc!LifecycleTestObject(table.allocate("ref-typed", 0));
    table.bind(first_target.id, first_target);
    ObjectRef!LifecycleTestObject typed = first_target;
    auto base_ref = ObjectRef!BaseObject(first_target);
    assert(base_ref.get is first_target);
    CID saved_id = first_target.id;
    assert(typed.get is first_target);
    table.remove(first_target.id);
    assert(base_ref.get is null);
    assert(typed.get is null);

    auto sibling = alloc!ActiveTestObject(table.allocate("ref-typed", 0));
    table.bind(sibling.id, sibling);
    assert(dyn_cast!ActiveObject(table.get(saved_id)) is sibling);
    assert(base_ref.get is sibling);
    assert(typed.get is null);
    table.remove(sibling.id);

    auto replacement = alloc!LifecycleTestObject(table.allocate("ref-typed", 0));
    table.bind(replacement.id, replacement);
    assert(typed.get is replacement);
    assert(base_ref.get is replacement);
    base_ref = null;
    assert(base_ref.get is null);
    base_ref = replacement;
    assert(base_ref.get is replacement);
    table.remove(replacement.id);
    free(replacement);
    free(sibling);
    free(first_target);

    // destroy() starts teardown immediately; the object leaves with shutdown already run
    LifecycleTestObject lifecycle = alloc!LifecycleTestObject(table.allocate("lifecycle-o", 0));
    table.bind(lifecycle.id, lifecycle);
    lifecycle.do_update();
    assert(lifecycle.running && lifecycle.startups == 1);

    // disabling a running object announces offline, like every other exit from running
    LifecycleTestObject d = alloc!LifecycleTestObject(table.allocate("lifecycle-d", 0));
    table.bind(d.id, d);
    d.do_update();
    assert(d.running);

    Watcher wd;
    d.subscribe(&wd.on_signal);
    d.disabled(true);
    assert(wd.count == 1 && wd.seen[0] == StateSignal.offline);
    assert(d._state == ActiveObject.State.stopping);
    d.do_update();
    assert(d.shutdowns == 1 && wd.count == 1);
    d.destroy();
    assert(wd.count == 2 && wd.seen[1] == StateSignal.destroyed);

    Watcher w;
    lifecycle.subscribe(&w.on_signal);
    lifecycle.destroy();
    assert(lifecycle.shutdowns == 1);
    assert(lifecycle._state == ActiveObject.State.destroyed);
    assert(w.count == 2 && w.seen[0] == StateSignal.offline && w.seen[1] == StateSignal.destroyed);

    // an async shutdown() continues on the state machine
    LifecycleTestObject a = alloc!LifecycleTestObject(table.allocate("lifecycle-a", 0));
    table.bind(a.id, a);
    a.do_update();
    a.holds = 1;
    String kept = StringLit!"kept";
    a.comment = kept;
    a.destroy();
    assert(a.shutdowns == 1 && a._state == ActiveObject.State.destroying);

    // it takes no changes meanwhile
    Variant no = Variant(false);
    assert(!a.set("disabled", no));
    a.reset("comment");
    a.disabled = false;
    assert(a.comment[] == "kept" && a._state == ActiveObject.State.destroying);
    a.do_update();
    assert(a.shutdowns == 2 && a._state == ActiveObject.State.destroyed);

    // a temporary dying from running destroys itself; shutdown runs exactly once
    LifecycleTestObject t = alloc!LifecycleTestObject(table.allocate("lifecycle-t", 0), ObjectFlags.temporary);
    table.bind(t.id, t);
    t.do_update();
    assert(t.running);
    t.restart();
    assert(t.shutdowns == 1 && t._state == ActiveObject.State.destroyed);

    // a deferred restart of a running temporary leaves its shutdown to the next pass, as for any object
    LifecycleTestObject td = alloc!LifecycleTestObject(table.allocate("lifecycle-td", 0), ObjectFlags.temporary);
    table.bind(td.id, td);
    td.do_update();
    assert(td.running);
    td.restart_deferred();
    assert(td.shutdowns == 0 && td._state == ActiveObject.State.destroying);
    td.do_update();
    assert(td.shutdowns == 1 && td._state == ActiveObject.State.destroyed);

    // a proxy has no shutdown to wait for, so it frees its name at once, online or not
    LifecycleTestObject online_proxy = alloc!LifecycleTestObject(table.allocate("lifecycle-proxy", 0), ObjectFlags.remote);
    table.bind(online_proxy.id, online_proxy);
    online_proxy.set_remote_state(StateSignal.online);
    Watcher wp;
    online_proxy.subscribe(&wp.on_signal);
    online_proxy.destroy();
    assert(wp.count == 2 && wp.seen[0] == StateSignal.offline && wp.seen[1] == StateSignal.destroyed);
    assert(!table.get(online_proxy.id) && online_proxy.shutdowns == 0);

    // two changes delivered together end a temporary once
    LifecycleTestObject tc = alloc!LifecycleTestObject(table.allocate("lifecycle-tc", 0), ObjectFlags.temporary);
    table.bind(tc.id, tc);
    tc.do_update();
    {
        import manager.element : open_commit;
        auto commit = open_commit();
        Variant value = Variant(5);
        assert(tc.set("first", value) && tc.set("second", value) && tc.running);
    }
    assert(tc.shutdowns == 1 && tc._state == ActiveObject.State.destroyed);

    // a temporary that ends itself in online() is destroyed there, and never announced online
    LifecycleTestObject early = alloc!LifecycleTestObject(table.allocate("lifecycle-early", 0), ObjectFlags.temporary);
    table.bind(early.id, early);
    early.restart_online = true;
    Watcher wr;
    early.subscribe(&wr.on_signal);
    early.do_update();
    assert(early.shutdowns == 1 && early._state == ActiveObject.State.destroyed);
    foreach (s; wr.seen[0 .. wr.count < wr.seen.length ? wr.count : wr.seen.length])
        assert(s != StateSignal.online);

    table.free_pending();

    import manager.expression : EvalContext, free_script_command, parse_commands;

    foreach (value; [ "source", "00123", "true", "null", "@missing", "$name", "a,b", "a b", "\"", "\\", "\\a\\b", "a\"b\"c", "line\nnext", "\\$name\"" ])
    {
        Variant original = Variant(value);
        MutableString!0 encoded;
        append_config_value(encoded, original);
        assert(encoded[0] == '"' && encoded[$ - 1] == '"');
        if (value == "line\nnext")
            assert(encoded[] == "\"line\nnext\"");

        MutableString!0 source;
        source.append("/test/set sample=", encoded[], '\n');
        const(char)[] script = source[];
        const(char)[] error;
        auto commands = parse_commands(script, error);
        assert(!error && commands.length == 1 && commands[0].named_args.length == 1);
        scope (exit) free_script_command(commands[0]);
        EvalContext context;
        Variant restored = commands[0].named_args[0].value.evaluate(context);
        assert(restored.isString && restored.asString == value);
    }
}
