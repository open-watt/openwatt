module manager.collection;

import urt.array;
import urt.attribute : fast_data;
import urt.lifetime;
import urt.mem;
import urt.result;
import urt.string;
import urt.time : Duration, MonoTime, getTime;

import manager : g_app;
import manager.id;

public import manager.base;
public import manager.expression : NamedArgument;

nothrow @nogc:


alias CID = ID!7;

enum CollectionType : ubyte
{
    aa55,
    api,
    appliance,
    binding, // all protocol bindings
    ble_client,
    certificate,
    dhcp_client,
    dhcp_lease,
    dhcp_option,
    dhcp_server,
    dhcp6_client,
    dhcp6_lease,
    dhcp6_server,
    dns_server,
    esphome,
    ezsp,
    http_client,
    http_server,
    http_fileserver,
    interface_, // all interfaces
    interface_group,
    ip_address,
    ip_address6,
    ip_pool,
    ip_pool6,
    ip_ra,
    ip_route,
    ip_route6,
    mb_node,
    mqtt_broker,
    mqtt_client,
    ntp_client,
    ota,
    pcap_server,
    policy,
    ppp_server,
    pppoe_server,
    recorder,
    secret,
    snmp_agent,
    snmp_client,
    spinel,
    stream, // all streams
    sync_channel,
    sync_discovery,
    sync_peer,
    sync_udp_server,
    sync_ws_server,
    tcp_server,
    tesla_vehicle_scanner,
    tesla_vehicle_session,
    tls_server,
    ws_server,
    zb_controller,
    zb_endpoint,
    zigbee, // node, router, coordinator
    link,
    automation,
    device, // NOT BaseObjects: the device type's table is g_app.devices, sharing the CID space
    rtc,
    log_sink,
    console_session,
    smartevse,
    tesla_twc,
    telnet_server,
    bridge_port,
    mdns_server,
    count
}

// A collection past the type field's width would alias another's table and lose its name.
static assert(CollectionType.count <= 1 << CID.type_bits, "CollectionType has outgrown the CID type field; widen CID");

const(char)[] get_id_dstring(CID id) pure
{
    debug assert(id.type_index != CollectionType.device, "device CIDs resolve via DeviceTable");
    return item_table(id.type_index).name_of(id);
}

String get_id(CID id) pure
{
    debug assert(id.type_index != CollectionType.device, "device CIDs resolve via DeviceTable");
    return item_table(id.type_index).name_string(id);
}

BaseObject get_item(CID id) pure
{
    debug assert(id.type_index != CollectionType.device, "device CIDs resolve via DeviceTable");
    return item_table(id.type_index).get(id);
}

Item get_item(Item : BaseObject)(CID id) pure
    if (!is(Item == BaseObject))
{
    assert(id.type_index == Item.collection_id);
    BaseObject item = item_table(Item.collection_id).get(id);
    return dyn_cast!Item(item);
}

Item get_item_by_name(Item : BaseObject)(const(char)[] id) pure
    if (!is(Item == BaseObject))
{
    BaseObject item = item_table(Item.collection_id).get_by_name(id, Item.collection_id);
    return dyn_cast!Item(item);
}

package template CollectionTypeInfoOf(Type)
{
    static if (!is(typeof(Type.type_name)))
        static assert(false, "Type.type_name must be defined");
    else
    {
        import urt.mem;

        static if (__traits(isAbstractClass, Type))
            enum create_instance = null;
        else
        {
            static create(ref BaseCollection c, CID id, ObjectFlags flags)
            {
                return alloc!Type(id, flags);
            }
            enum create_instance = &create;
        }

        alias Root = CollectionRoot!Type;
        enum bool collection_root = is(Type == Root);

        static if (is(typeof(Type.path) : const(char)[]))
            enum _path = Type.path;
        else
            enum _path = null;

        static if (is(typeof(Type.syncable) : bool))
            enum bool _syncable = Type.syncable;
        else
            enum bool _syncable = true;

        static if (is(typeof(Type.singleton) : bool))
            enum bool _singleton = Type.singleton;
        else
            enum bool _singleton = false;

        alias Super = BaseClassOf!Type;
        static if (is(Super == BaseObject))
            enum const(void)* dyn_parent = null;
        else static if (is(typeof(Super.collection_id)))
            enum const(void)* dyn_parent = &CollectionTypeInfoOf!Super.info;
        else
            enum const(void)* dyn_parent = &DynTypeOf!Super.info;

        __gshared immutable CollectionTypeInfo info = cast(immutable)CollectionTypeInfo(DynTypeInfo(StringLit!(Type.type_name), dyn_parent), StringLit!_path, Type.collection_id, PropertyList(property_strip!Type), create_instance, collection_root, _syncable, _singleton);
    }
}

const(CollectionTypeInfo)* collection_type_info(Type)() nothrow @nogc
{
    static if (!is(typeof(Type.type_name)))
        return null;
    else
        return &CollectionTypeInfoOf!Type.info;
}

package const(DynTypeInfo)* dyn_type_info(Type)() nothrow @nogc
    if (is(Type : BaseObject) && !is(Type == BaseObject))
{
    static if (is(typeof(Type.collection_id)))
        return &CollectionTypeInfoOf!Type.info.dyn_type;
    else
        return &DynTypeOf!Type.info;
}

struct CollectionTypeInfo
{
    alias CreateFun = BaseObject function(ref BaseCollection collection, CID id, ObjectFlags flags = ObjectFlags.none) nothrow @nogc;

    DynTypeInfo dyn_type;
    alias dyn_type this;
    String path;
    CollectionType collection_id;
    PropertyList properties;
    CreateFun create;
    bool collection_root;
    bool syncable = true;
    bool singleton;

    bool is_abstract() const pure nothrow @nogc
        => create is null;

    pragma(inline, false)
    const(CollectionTypeInfo)* collection_super() const pure nothrow @nogc
        => collection_root ? null : cast(const(CollectionTypeInfo)*)parent;
}

struct BaseCollection
{
nothrow @nogc:
    const CollectionTypeInfo* type_info;

    CID allocate_id(const(char)[] name)
        => item_table(type_info.collection_id).allocate(name, type_info.collection_id);

    BaseObject create(const(char)[] name, ObjectFlags flags = ObjectFlags.none, in NamedArgument[] named_args...)
    {
        const(char)[] error;
        return create(name, flags, named_args, false, error);
    }

    BaseObject create_for_user(in NamedArgument[] named_args, out const(char)[] error)
    {
        const(char)[] name;
        foreach (ref arg; named_args)
        {
            if (arg.name[] != "name")
                continue;
            if (!arg.value.isString)
                error = "`name` must be text";
            else
            {
                name = arg.value.asString();
                error = BaseObject.check_name(name);
            }
            if (error)
                return null;
        }
        return create(name, ObjectFlags.none, named_args, true, error);
    }

    ref CollectionTable table() pure
        => item_table(type_info.collection_id);

    void subscribe(CollectionHandler handler)
        => table.subscribe(type_info, handler);

    void unsubscribe(CollectionHandler handler)
        => table.unsubscribe(handler);

    uint item_count()
    {
        ref t = table;
        uint n = 0;
        for (uint slot = 1; slot <= t.slot_count; ++slot)
        {
            BaseObject o = t.at(slot);
            if (o !is null && type_matches(type_info, o._typeInfo))
                ++n;
        }
        return n;
    }

    void update_all()
    {
        assert(type_info.collection_root, "update_all should only be called on root collections");

        enum SlowObjectUpdateMs = 50;
        ref t = table;
        // slots are stable and append-only, so items added mid-update are reached too
        for (uint slot = 1; slot <= t.slot_count; ++slot)
        {
            if (auto active = dyn_cast!ActiveObject(t.at(slot)))
            {
                MonoTime start = getTime();
                active.do_update();
                Duration d = getTime() - start;
                if (d.as!"msecs" >= SlowObjectUpdateMs)
                {
                    import urt.log : writeWarning;
                    writeWarning("collection.update.", type_info.type[], ".", active.name[], ": ", d.as!"msecs", "ms");
                }
            }
        }

        t.free_pending();
    }

    BaseObject alloc(const(char)[] name, ObjectFlags flags = ObjectFlags.none)
    {
        assert(type_info, "Can't create into a base collection!");
        if (type_info.singleton && !(flags & ObjectFlags.remote) && has_local())
            return null;
        if (name.empty)
            name = generate_name(type_info.type[]);
        CID id = allocate_id(name);
        if (!id)
            return null;
        // Note: entry.value stays null until add() installs and announces.
        return type_info.create(this, id, flags);
    }

    void add(BaseObject item)
    {
        assert(cast(bool)item._id, "item must have a valid CID");
        debug assert(!type_info.singleton || item.is_remote || !has_local(), "A local singleton was added since allocation");
        table.bind(item._id, item);
        signal_object_lifecycle(item, ObjectLifecycleEvent.created);
        table.notify(item, CollectionEvent.added);
    }

    void remove(BaseObject item)
    {
        if (table.get(item._id) is item)
        {
            table.notify(item, CollectionEvent.removed);
            table.remove(item._id);
        }
    }

    BaseObject get(const(char)[] name)
    {
        BaseObject obj = table.get_by_name(name, type_info.collection_id);
        if (obj !is null && !type_matches(type_info, obj._typeInfo))
            return null;
        return obj;
    }

    auto keys()
    {
        static struct Range
        {
        nothrow @nogc:
            CollectionCursor cursor;
            alias cursor this;
            String front() => cursor.table.name_at(cursor.slot);
        }
        return Range(values());
    }

    auto values()
        => CollectionCursor(table(), type_info);

    const(char)[] generate_name(const(char)[] prefix)
    {
        import urt.mem.temp : tconcat;

        assert(prefix !is null);

        ref t = table;
        if (t.get_by_name(prefix, type_info.collection_id) is null)
            return prefix;
        for (size_t i = 1; i < ushort.max; i++)
        {
            const(char)[] name = tconcat(prefix, i);
            if (t.get_by_name(name, type_info.collection_id) is null)
                return name;
        }
        return null;
    }

private:

    BaseObject create(const(char)[] name, ObjectFlags flags, const NamedArgument[] named_args, bool for_user, ref const(char)[] error)
    {
        import urt.mem.temp : tconcat;

        BaseObject item = alloc(name, flags);
        if (!item)
        {
            if (type_info.singleton && has_local())
                error = tconcat("Only one local ", type_info.type[], " is allowed");
            else if (get(name))
                error = tconcat("Item with name '", name, "' already exists");
            else
                error = "Cannot allocate item";
            return null;
        }

        foreach (ref arg; named_args)
        {
            if (arg.name[] == "name")
            {
                debug assert(for_user, "Can't set name via named argument");
                continue;
            }
            StringResult result = item.set(arg.name, arg.value);
            if (!result)
            {
                error = tconcat("Invalid value for property: ", arg.name, " - ", result.message);
                free(item);
                return null;
            }
        }
        add(item);
        if (for_user)
        {
            g_app.config_dirty = true;
            item.log.info("created");
        }

        // HACK: advance the state machine synchronously so subsequent script lines
        // have a chance to work when the early startup creates things.
        // this should be removed, and replaced by a more comprehensive latent startup tolerance.
        if (auto active = dyn_cast!ActiveObject(item))
            active.do_update();

        return item;
    }

    bool has_local()
    {
        foreach (item; values())
            if (!item.is_remote)
                return true;
        return false;
    }
}

private struct CollectionCursor
{
nothrow @nogc:
    CollectionTable* table;
    const(CollectionTypeInfo)* filter;
    uint slot;

    this(ref CollectionTable table, const(CollectionTypeInfo)* filter)
    {
        this.table = &table;
        this.filter = filter;
        popFront();
    }

    bool empty() const pure => slot > table.slot_count;
    BaseObject front() pure => table.at(slot);

    void popFront()
    {
        while (++slot <= table.slot_count)
        {
            BaseObject obj = table.at(slot);
            if (obj !is null && type_matches(filter, obj._typeInfo))
                break;
        }
    }
}

struct Collection(Type)
{
nothrow @nogc:
    static assert(is(Type : BaseObject), "Type must be a subclass of BaseObject");

    @property BaseCollection _base() const nothrow @nogc
        => BaseCollection(collection_type_info!Type());
    alias _base this;

    Type create(const(char)[] name, ObjectFlags flags = ObjectFlags.none, in NamedArgument[] named_args...)
    {
        return cast(Type)cast(void*)_base.create(name, flags, named_args);
    }

    Type alloc(const(char)[] name, ObjectFlags flags = ObjectFlags.none)
    {
        return cast(Type)cast(void*)_base.alloc(name, flags);
    }

    void add(Type item)
        => _base.add(item);

    Type get(const(char)[] name)
        => cast(Type)cast(void*)_base.get(name);

    // iterate live objects of Type and all derived types
    auto values()
    {
        static struct Range
        {
        nothrow @nogc:
            CollectionCursor cursor;
            alias cursor this;
            Type front() pure => cast(Type)cast(void*)cursor.front();
        }
        return Range(_base.values());
    }

    static if (is(Type : ActiveObject) && is(typeof((Type t) => t.heartbeat(MonoTime.init))))
    {
        void heartbeat(MonoTime now)
        {
            foreach (obj; values)
                if (obj.running)
                    obj.heartbeat(now);
        }
    }
}

bool type_matches(const(CollectionTypeInfo)* filter, const(CollectionTypeInfo)* element_type) nothrow @nogc
{
    for (const(CollectionTypeInfo)* ti = element_type; ti !is null; ti = ti.collection_super())
        if (ti is filter)
            return true;
    return false;
}

template CollectionRoot(T)
{
    alias Super = BaseClassOf!T;
    static if (!is(Super == BaseObject) && !is(Super == void) && is(typeof(Super.collection_id)) && Super.collection_id == T.collection_id)
        alias CollectionRoot = CollectionRoot!Super;
    else
        alias CollectionRoot = T;
}

enum ObjectLifecycleEvent : ubyte
{
    created,
    destroyed,
}

alias ObjectLifecycleHandler = void delegate(BaseObject obj, ObjectLifecycleEvent event) nothrow @nogc;

enum CollectionEvent : ubyte
{
    added,
    removed,
}

alias CollectionHandler = void delegate(BaseObject, CollectionEvent) nothrow @nogc;

void register_object_lifecycle_handler(ObjectLifecycleHandler handler) nothrow @nogc
{
    _on_object_lifecycle ~= handler;
}

void unregister_object_lifecycle_handler(ObjectLifecycleHandler handler) nothrow @nogc
{
    foreach (i, h; _on_object_lifecycle[])
        if (h is handler)
        {
            _on_object_lifecycle.remove(i);
            return;
        }
}

BaseObject next_object(ref uint table, ref uint slot)
{
    while (table < g_item_tables.length)
    {
        CollectionTable* t = &g_item_tables[table];
        while (slot <= t.slot_count)
        {
            BaseObject o = t.at(slot++);
            if (o)
                return o;
        }
        ++table;
        slot = 1;
    }
    return null;
}

void foreach_object(scope void delegate(BaseObject obj) nothrow @nogc fn)
{
    foreach (ref table; g_item_tables)
        for (uint slot = 1; slot <= table.slot_count; ++slot)
            if (BaseObject o = table.at(slot))
                fn(o);
}


private:

// HACK: is this satisfactory?
__gshared Array!ObjectLifecycleHandler _on_object_lifecycle;

@fast_data __gshared CollectionTable[CollectionType.count] g_item_tables;

package void signal_object_lifecycle(BaseObject obj, ObjectLifecycleEvent event) nothrow @nogc
{
    foreach (h; _on_object_lifecycle[])
        h(obj, event);
}

package ref CollectionTable item_table(uint collection) pure
{
    static CollectionTable* hack(uint i) => &g_item_tables[i];
    return *(cast(CollectionTable* function(uint i) pure nothrow @nogc)&hack)(collection);
}

struct CollectionTable
{
nothrow @nogc:

    inout(BaseObject) get(CID id) inout pure
        => _machine.get(id.slot);

    BaseObject deref(ref CID id)
    {
        uint slot = id.slot;
        BaseObject o = _machine.deref(slot);
        if (slot != id.slot)
            id = make_cid(id.type_index, slot);
        return o;
    }

    inout(BaseObject) get_by_name(const(char)[] name, ubyte type_idx) inout pure
        => _machine.get(_machine.find(name));

    CID get_id(const(char)[] name, ubyte type_idx) const pure
    {
        uint slot = _machine.find(name);
        return slot ? make_cid(type_idx, slot) : CID.invalid;
    }

    CID reserve(const(char)[] name, ubyte type_idx)
        => make_cid(type_idx, _machine.reserve(name));

    CID allocate(const(char)[] name, ubyte type_idx)
    {
        uint slot = _machine.reserve(name);
        if (_machine.get(slot) !is null)
            return CID.invalid;
        return make_cid(type_idx, slot);
    }

    package void bind(CID id, BaseObject value)
        => _machine.bind(id.slot, value);

    bool rename(CID id, const(char)[] old_name, const(char)[] new_name)
        => _machine.rename(id.slot, old_name, new_name);

    bool remove(CID id)
    {
        uint slot = id.slot;
        if (_machine.deref(slot) is null)
            return false;
        _machine.release(slot);
        return true;
    }

    const(char)[] name_of(CID id) const pure
        => _machine.name_of(id.slot);

    String name_string(CID id) const pure
        => _machine.name_string(id.slot);

    uint slot_count() const pure
        => _machine.slot_count();

    inout(BaseObject) at(uint slot) inout pure
        => _machine.at(slot);

    String name_at(uint slot) const pure
        => _machine.name_string(slot);

    package void defer_free(BaseObject item)
    {
        uint slot = item._id.slot;
        debug assert(_machine.get(slot) is item, "defer_free on stray or already-freed object");
        _machine.release(slot);
        _pending_free ~= item;
    }

    package void free_pending()
    {
        foreach (item; _pending_free)
            free(item);
        _pending_free.clear();
    }

    void subscribe(const(CollectionTypeInfo)* type, CollectionHandler handler)
    {
        _subscribers ~= Subscription(type, handler);
    }

    void unsubscribe(CollectionHandler handler)
    {
        foreach (i, ref s; _subscribers[])
        {
            if (s.handler !is handler)
                continue;
            if (_notifying)
                s.handler = null;
            else
                _subscribers.remove(i);
            return;
        }
    }

    package void notify(BaseObject item, CollectionEvent event)
    {
        ++_notifying;
        size_t count = _subscribers.length;
        for (size_t i = 0; i < count; ++i)
        {
            auto s = _subscribers[i];
            if (s.handler && type_matches(s.type, item._typeInfo))
                s.handler(item, event);
        }
        if (--_notifying == 0)
            for (size_t i = _subscribers.length; i-- > 0;)
                if (!_subscribers[i].handler)
                    _subscribers.remove(i);
    }
private:
    IdAllocator!BaseObject _machine;
    Array!BaseObject _pending_free;
    struct Subscription
    {
        const(CollectionTypeInfo)* type;
        CollectionHandler handler;
    }
    Array!Subscription _subscribers;
    uint _notifying;

}

package(manager) CID make_cid(uint type_idx, uint slot) pure
{
    debug assert(slot && slot <= CID.id_mask, "invalid collection slot");
    debug assert(type_idx < 1 << CID.type_bits, "collection type outside the CID type field");
    return CID((type_idx << CID.id_bits) | slot);
}
