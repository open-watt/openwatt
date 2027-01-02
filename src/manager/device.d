module manager.device;

import urt.algorithm;
import urt.array;
import urt.hash;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.si.unit : ScaledUnit;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.base : ActiveObject, PropertyList;
import manager.collection : CID, CollectionType, CollectionTypeInfo, DynTypeInfo, make_cid;
import manager.component;
import manager.element;
import manager.expression;
import manager.id : EID, IdAllocator, IndexTable;
import manager.profile;

nothrow @nogc:


alias CreateElementHandler = FormatId delegate(Device device, Element* e, ref const ElementDesc desc, ubyte index) nothrow @nogc;

enum DeviceLifecycleEvent : ubyte
{
    created,
    destroyed,
    reclassified,   // an existing node changed its template
}

alias DeviceLifecycleHandler = void delegate(Device device, DeviceLifecycleEvent event) nothrow @nogc;

void register_device_lifecycle_handler(DeviceLifecycleHandler handler)
{
    _on_device_lifecycle ~= handler;
}

enum OnlineStatus : ubyte
{
    unknown,
    online,
    offline,
}

// null create: devices are not BaseObjects; their table is g_app.devices, not g_item_tables
__gshared const CollectionTypeInfo device_type_info = CollectionTypeInfo(DynTypeInfo(StringLit!"device", null), StringLit!"/device", CollectionType.device, PropertyList(), null, true, false);

struct DeviceTable
{
nothrow @nogc:

    ulong node;     // this node's id, for resolve()

    Device* opBinaryRight(string op : "in")(const(char)[] name)
        => _machine.lookup(name);

    Device find(const(char)[] name, ulong peer_id) pure
    {
        if (!peer_id)
            return _machine.get(_machine.find(name));
        ulong hash = identity_hash(name, peer_id);
        for (size_t index = binary_search!(compare_local_device, true)(_local_devices[], hash); index < _local_devices.length && _local_devices[index].hash == hash; ++index)
        {
            Device device = _local_devices[index].device;
            if (device.peer_id == peer_id && device.id[] == name)
                return device;
        }
        return null;
    }

    // the identity is claimed here (bindings need the CID while building); commit announces the device
    DeviceBuilder create(const(char)[] id, ulong peer_id = 0, bool private_ = false)
    {
        Device d = alloc!Device(id.make_string(), peer_id, private_);
        insert(d);
        DeviceBuilder builder = DeviceBuilder(d, true);
        Element* online = builder.element("status.online", register_value_format!bool());
        online.access = manager.element.Access.read;
        online.sampling_mode = SamplingMode.report;
        return builder;
    }

    // A bare name is the global device, else this node's own peer-local one. Sync keeps to find().
    Device resolve(const(char)[] name) pure
    {
        if (Device d = find(name, 0))
            return d;
        return node ? find(name, node) : null;
    }

    DeviceBuilder open(const(char)[] id, ulong peer_id = 0, bool private_ = false)
    {
        if (Device d = peer_id ? find(id, peer_id) : resolve(id))
            return d.edit();
        return create(id, peer_id, private_);
    }

package:
    void insert(Device device)
    {
        debug assert(device !is null);
        const(char)[] name = device.id[];
        debug assert(device.peer_id || !device.private_);
        debug assert(find(name, device.peer_id) is null, "device identity already in use");

        uint slot;
        if (device.peer_id)
        {
            slot = _machine.claim_unindexed(name, device);
            ulong hash = identity_hash(name, device.peer_id);
            size_t index = binary_search!(compare_local_device, true)(_local_devices[], hash);
            _local_devices.insert(index, LocalDevice(hash, device));
        }
        else
            slot = _machine.claim(name, device);
        debug assert(slot, "device identity already in use");
        device.cid = make_cid(CollectionType.device, slot);
    }

public:
    inout(Element)* resolve(EID eid) inout pure
    {
        if (eid.container.type_index != CollectionType.device)
            return null;
        inout Device d = _machine.get(eid.container.slot);
        return d ? d.element_ids.get(eid.index) : null;
    }

    inout(Device) container(CID cid) inout pure
    {
        if (cid.type_index != CollectionType.device)
            return null;
        return _machine.get(cid.slot);
    }

    auto values() => _machine.values();
    auto keys() => _machine.names();

    uint slot_count() const pure
        => _machine.slot_count;
    inout(Device) at(uint slot) inout pure
        => _machine.at(slot);

    size_t length()
    {
        size_t n = 0;
        foreach (device; _machine.values())
            ++n;
        return n;
    }

package:
    IdAllocator!Device _machine;

private:
    struct LocalDevice
    {
        ulong hash;
        Device device;
    }

    static ulong identity_hash(const(char)[] name, ulong peer_id) pure
        => fnv1a64(cast(const(ubyte)[])name, peer_id);

    static int compare_local_device(ref LocalDevice device, ulong hash) pure
        => device.hash < hash ? -1 : device.hash > hash ? 1 : 0;

    Array!LocalDevice _local_devices;
}

// The only writer of a device tree: commit announces a created device (element-created per new
// element, then device-created) or emits one tree_changed for an builder. A synchronous burst, never held across ticks.
struct DeviceBuilder
{
nothrow @nogc:

    @disable this();
    @disable this(this);

    ~this()
    {
        commit();
    }

    Device device() pure
        => _device;

    bool created() const pure
        => _new;

    Component component(const(char)[] path, const(char)[] template_ = null)
        => _device.find_or_create_component(path, template_);

    Component component(Component parent, const(char)[] path, const(char)[] template_ = null)
    {
        assert(parent.root_device() is _device, "component belongs to another device");
        return parent.find_or_create_component(path, template_);
    }

    Element* element(const(char)[] path, FormatId format = FormatId.init)
        => _device.find_or_create_element(path, format);

    Element* element(Component parent, const(char)[] path, FormatId format = FormatId.init)
    {
        assert(parent.root_device() is _device, "component belongs to another device");
        return parent.find_or_create_element(path, format);
    }

    // an element whose value is part of its shape: format from the value, never sampled; redeclaring
    // it with a new value is how a producer updates it
    Element* constant(T)(const(char)[] path, auto ref T value)
        => constant(_device, path, value);

    Element* constant(T)(Component parent, const(char)[] path, auto ref T value)
    {
        Element* e = element(parent, path, register_value_format(value));
        e.value(value);
        e.sampling_mode = SamplingMode.constant;
        return e;
    }

    void commit()
    {
        Device d = _device;
        if (!d)
            return;
        _device = null;
        d._editing = false;
        bool dirty = d._dirty;
        bool reclassified = d._reclassified;
        d._dirty = false;
        d._reclassified = false;
        Array!(Element*) created = d._created.move;
        foreach (e; created[])
        {
            if (!e.format.valid)
            {
                writeWarning("element '", e.id[], "' attached without a format");
                continue;
            }
            if (g_app)
                g_app.notify_element_created(e);
        }
        if (_new)
            signal_device_lifecycle(d, DeviceLifecycleEvent.created);
        else if (dirty)
        {
            d.notify(ComponentEvent.tree_changed);
            if (reclassified)
                signal_device_lifecycle(d, DeviceLifecycleEvent.reclassified);
        }
    }

package:
    // adopts an element prepared outside the tree (profile builder, computation targets)
    void adopt(Component parent, Element* e)
        => parent.attach_element(e);

    this(Device device, bool is_new)
    {
        assert(!device._editing, "device already under builder");
        device._editing = true;
        _device = device;
        _new = is_new;
    }

private:
    Device _device;
    bool _new;
}

enum ComputationKind : ubyte
{
    expression,
    accumulator,
    alias_
}

struct Computation
{
nothrow @nogc:

    Device device;
    Element* target;
    ComputationKind kind;
    bool bound;

    union
    {
        Expression* expression;
        struct { Element* source; SumType sum_type; }
        struct { ElementLink* link; const(char)* alias_source; }
    }

    void element_updated(ref const SampleUpdate update)
    {
        if (update.event != SeriesEvent.none)
            return; // TODO: gap events should reset accumulator integration

        final switch (kind) with (ComputationKind)
        {
            case expression:
                evaluate_expression(update.timestamp);
                break;

            case accumulator:
                if (update.element !is source)
                    break;
                Variant previous = update.previous;
                SysTime previous_timestamp = update.previous_timestamp;
                foreach (i; 0 .. update.count)
                {
                    Variant value = update.box(i);
                    SysTime timestamp = update.time(i);
                    accumulate(value, timestamp, previous, previous_timestamp);
                    previous = value.move;
                    previous_timestamp = timestamp;
                }
                break;

            case alias_:
                // ElementLink manages its own subscribers
                break;
        }
    }

    void evaluate_expression(SysTime timestamp)
    {
        EvalContext ctx;
        ctx.root = device;
        Variant result = expression.evaluate(ctx);
        target.value(result.move, timestamp, &element_updated);
    }

    FormatId infer_expression_format()
    {
        EvalContext ctx;
        ctx.root = device;
        return expression.infer_format(ctx);
    }

    FormatId infer_accumulator_format(Element* element)
    {
        const(DataFormat)* source_format = element.data_format;
        if (source_format.type.value_class == ValueClass.exact ||
            source_format.desc == DataFormat.Desc.enum_)
            return FormatId.invalid;

        ScaledUnit unit = source_format.desc == DataFormat.Desc.quantity
            ? source_format.unit : ScaledUnit();
        if (sum_type != SumType.sum)
        {
            import urt.si.unit : Second;
            unit = unit * ScaledUnit(Second);
        }
        return register_format(DataFormat(ValueType.f64, SeriesKind.held, unit));
    }

    void accumulate(ref const Variant new_value, SysTime timestamp, ref const Variant previous_value, SysTime previous_timestamp)
    {
        import urt.si.quantity;
        import urt.si.unit;

        if (!new_value.isNumber)
            return;
        VarQuantity sample = new_value.asQuantity;

        if (sum_type != SumType.sum)
        {
            if (!previous_value.isNumber)
                return;
            enum Seconds = ScaledUnit(Second);
            Duration t = timestamp - previous_timestamp;
            ulong ns = t.as!"nsecs";
            if (ns == 0)
                return;
            auto dt = VarQuantity(ns / 1_000_000_000.0, Seconds);

            if (sum_type == SumType.right)
                sample = sample * dt;
            else
            {
                VarQuantity previous = previous_value.asQuantity;

                if (sum_type == SumType.negative_trapezoid)
                    sample = -sample, previous = -previous;

                auto zero = VarQuantity(0, sample.unit);

                if (sum_type == SumType.trapezoid || (sample >= zero && previous >= zero))
                    sample = (previous + sample) * (dt * 0.5);
                else if (sample < zero && previous < zero)
                    sample = VarQuantity(0, sample.unit * Seconds);
                else if (previous > zero)
                    sample = previous * (previous / (previous - sample)) * (dt * 0.5);
                else
                    sample = sample * (sample / (sample - previous)) * (dt * 0.5);
            }
        }

        Variant value = target.value;
        if (!value.isNumber)
            target.value(Variant(sample), timestamp, &element_updated);
        else
            target.value(Variant(value.asQuantity + sample), timestamp, &element_updated);
    }
}


extern(C++)
final class Device : Component
{
extern(D):
nothrow @nogc:

    this(String id, ulong peer_id = 0, bool private_ = false)
    {
        assert(peer_id || !private_);
        super(id.move);
        _peer_id = peer_id;
        _private = private_;
    }

    override bool is_device() const pure
        => true;

    ulong peer_id() const pure
        => _peer_id;

    bool global() const pure
        => _peer_id == 0;

    bool local() const pure
        => _peer_id != 0;

    bool private_() const pure
        => _private;

    ~this()
    {
        clear_computations();
    }

    DeviceBuilder edit()
        => DeviceBuilder(this, false);

    CID cid;                            // unset until DeviceTable.insert stamps it
    IndexTable!(Element*) element_ids;

    Array!ActiveObject bindings;

    Array!Computation computations;

    ubyte attach_binding(ActiveObject binding, Element* element, manager.element.Access access, bool peer = false)
    {
        assert(binding !is null);
        EID eid = element.ensure_eid();
        assert(cid && eid.container == cid, "binding element belongs to another device");
        ubyte index;
        for (; index < bindings.length; ++index)
            if (bindings[index] is binding)
            {
                assert(binding_is_peer(index) == peer);
                break;
            }
        if (index == bindings.length)
        {
            for (index = 0; index < bindings.length; ++index)
                if (!bindings[index])
                    break;
            if (index == bindings.length)
            {
                assert(bindings.length < Element.max_bindings, "device has too many bindings");
                bindings ~= binding;
            }
            else
                bindings.ptr[index] = binding;
            if (peer)
                _peer_binding_mask |= cast(ubyte)(1 << index);
            else
                _peer_binding_mask &= cast(ubyte)~(1 << index);
        }
        element.attach_binding(index, access);
        return index;
    }

    void set_binding_access(ActiveObject binding, Element* element, manager.element.Access access)
    {
        foreach (index, attached; bindings)
            if (attached is binding)
            {
                element.set_binding_access(cast(ubyte)index, access);
                return;
            }
    }

    void detach_binding(ActiveObject binding)
    {
        ubyte index;
        for (; index < bindings.length; ++index)
            if (bindings[index] is binding)
                break;
        if (index == bindings.length)
            return;
        ushort count = element_ids.index_count;
        for (uint element_index = 1; element_index <= count; ++element_index)
        {
            Element* element = element_ids.get(cast(ushort)element_index);
            if (element)
                element.detach_binding(index);
        }
        bindings.ptr[index] = null;
        _peer_binding_mask &= cast(ubyte)~(1 << index);
    }

    bool binding_is_peer(ubyte index) const pure
        => index < bindings.length && (_peer_binding_mask & (1 << index)) != 0;
    OnlineStatus online_status() const pure
        => _online;

    // online while any source can reach it; `source` is an identity only, never dereferenced, and must stay stable until removed
    // a relayed source gives its origin's time, and `home` if it is a session with the node that owns the device
    void set_online(void* source, bool online, SysTime origin_time = SysTime(), bool home = false)
    {
        size_t i;
        while (i < _online_sources.length && _online_sources[i].source !is source)
            ++i;
        if (i == _online_sources.length)
            _online_sources ~= OnlineSource(source);
        else if (_online_sources[i].online == online && _online_sources[i].origin_time == origin_time)
            return;
        ref s = _online_sources[i];
        SysTime heard = s.origin_time;
        bool was_online = s.online;
        s.online = online;
        s.home = home;
        s.origin_time = origin_time;
        // losing a path repeats the last time heard, so a newer false is the origin's own
        SysTime shown = find_element("status.online").last_update;
        bool newer = origin_time > shown;
        bool refuted = !online && (home ? newer || _online != OnlineStatus.offline : newer && origin_time > heard);
        if (refuted)
        {
            if (!newer)
                origin_time = shown + 1.msecs;
            _refuted_at = origin_time;
        }
        else if (home && online && origin_time < _refuted_at)
            _refuted_at = SysTime();    // its clock went back
        if (!online || s.direct || (origin_time >= _refuted_at && (_online != OnlineStatus.offline || newer)))
            s.counts_at = MonoTime();
        else if (!was_online)
            s.counts_at = getTime() + relayed_hold;
        refresh_online(origin_time, refuted);
    }

    void remove_online_source(void* source)
    {
        foreach (i; 0 .. _online_sources.length)
        {
            if (_online_sources[i].source is source)
            {
                SysTime origin_time = _online_sources[i].origin_time;
                _online_sources.remove(i);
                refresh_online(origin_time);
                return;
            }
        }
    }

    void clear_computations()
    {
        foreach (ref c; computations)
        {
            final switch (c.kind) with (ComputationKind)
            {
                case expression:
                    if (c.bound)
                    {
                        bool have_var_refs;
                        Array!(const(char)[]) refs = c.expression.get_element_refs(have_var_refs);
                        foreach (r; refs)
                        {
                            Element* el = resolve_ref(r);
                            if (el)
                                el.unsubscribe(&c.element_updated);
                        }
                    }
                    c.expression.free_expression();
                    break;

                case accumulator:
                    if (c.bound && c.source)
                        c.source.unsubscribe(&c.element_updated);
                    break;

                case alias_:
                    if (c.link)
                        g_app.destroy_link(c.link);
                    break;
            }
            if (!c.bound && c.target)
                free(c.target);
        }
        computations.clear();
    }

    Element* resolve_ref(const(char)[] r)
    {
        if (r.length > 0 && r[0] == '.')
            return g_app.find_element(r[1 .. $]);
        return find_element(r);
    }

    void update(MonoTime tick = getTime())
    {
        SysTime now = getSysTime();
        foreach (ref c; computations)
        {
            if (c.kind != ComputationKind.accumulator || !c.bound)
                continue;
            Element* src = c.source;
            // force an element update to progress accumulation
            if (now - src.last_update >= 1.seconds)
                src.force_update(now);
        }
        if (_regain_at != MonoTime() && tick >= _regain_at)
            refresh_online(find_element("status.online").last_update, false, tick);
    }

package:
    int try_bind_pending()
    {
        DeviceBuilder builder = this.edit();
        int newly_bound = 0;
        foreach (ref c; computations)
        {
            if (c.bound || c.kind != ComputationKind.expression)
                continue;
            bool _;
            Array!(const(char)[]) refs = c.expression.get_element_refs(_);
            bool all_resolved = true;
            foreach (r; refs)
            {
                if (!resolve_ref(r))
                {
                    all_resolved = false;
                    break;
                }
            }
            if (!all_resolved)
                continue;
            FormatId format = c.infer_expression_format();
            if (!format.valid)
                continue;
            attach_computation(c.target, format);
            foreach (r; refs)
            {
                Element* e = resolve_ref(r);
                e.subscribe(&c.element_updated);
            }
            c.evaluate_expression(getSysTime());
            c.bound = true;
            ++newly_bound;
        }

        foreach (ref c; computations)
        {
            if (c.bound || c.kind != ComputationKind.accumulator)
                continue;
            const(char)[] src = as_dstring(cast(const char*)c.source);
            Element* e = resolve_ref(src);
            if (!e)
                continue;
            FormatId format = c.infer_accumulator_format(e);
            if (!format.valid)
                continue;
            attach_computation(c.target, format);
            e.subscribe(&c.element_updated);
            c.source = e;
            c.bound = true;
            ++newly_bound;
        }

        foreach (ref c; computations)
        {
            if (c.bound || c.kind != ComputationKind.alias_)
                continue;
            const(char)[] src = as_dstring(c.alias_source);
            Element* source = resolve_ref(src);
            if (!source)
                continue;
            attach_computation(c.target, source.format);
            c.link = g_app.create_link(c.target, null, source, null, true);
            c.bound = true;
            ++newly_bound;
        }

        return newly_bound;
    }

    void attach_computation(Element* element, FormatId format)
    {
        assert(element && format.valid && element.parent);
        element.format = format;
        element.parent.attach_element(element);
        apply_default_retention(element.parent);
    }

    bool _editing;
    bool _dirty;
    bool _reclassified;
    Array!(Element*) _created;

private:
    enum relayed_hold = 2.seconds;

    struct OnlineSource
    {
    nothrow @nogc:
        void* source;
        SysTime origin_time;
        MonoTime counts_at;     // set while a relayed true, perhaps a stale copy or an echo, waits for the false that follows one
        bool online;
        bool home;

        bool direct() const pure
            => home || origin_time == SysTime();
    }

    ulong _peer_id;
    Array!OnlineSource _online_sources;
    SysTime _refuted_at;    // an origin's last false. An older relayed true is a stale copy if a node owns the device; a global one can have other origins
    MonoTime _regain_at;    // the first counts_at still to come
    OnlineStatus _online;
    bool _private;
    ubyte _peer_binding_mask;

    // losing a relayed source repeats its last time, which tells the next node that nothing newer was heard
    void refresh_online(SysTime time, bool refuted = false, MonoTime now = getTime())
    {
        bool online;
        _regain_at = MonoTime();
        foreach (ref src; _online_sources)
        {
            if (!src.online)
                continue;
            if (refuted && !src.direct)
                src.counts_at = now + relayed_hold;
            if (!src.direct && _peer_id && src.origin_time < _refuted_at)
                continue;
            if (src.counts_at <= now)
            {
                src.counts_at = MonoTime();
                online = true;
            }
            else if (_regain_at == MonoTime() || src.counts_at < _regain_at)
                _regain_at = src.counts_at;
        }
        Element* status = find_element("status.online");
        OnlineStatus s = online ? OnlineStatus.online : _online_sources.length || _online != OnlineStatus.unknown ? OnlineStatus.offline : OnlineStatus.unknown;
        if (s == _online)
        {
            if (refuted)
                status.restate(time);
            return;
        }
        _online = s;
        if (s == OnlineStatus.unknown)
            return;
        // peers compare milliseconds, and a false no newer than its true reads as a loss
        SysTime earliest = status.last_update;
        if (time == SysTime())
            earliest += 1.msecs;
        if (time == SysTime())
            time = getSysTime();
        status.value(s == OnlineStatus.online, time > earliest ? time : earliest);
        notify(s == OnlineStatus.online ? ComponentEvent.online : ComponentEvent.offline);
    }
}

Device create_device_from_profile(ref Profile profile, const(char)[] model, const(char)[] id, const(char)[] name, scope CreateElementHandler create_element_handler, ulong peer_id = 0, bool private_ = false)
{
    import urt.mem;
    import manager;

    DeviceTemplate* device_template = profile.get_model_template(model);
    if (!device_template)
    {
        writeWarning("No device template for model '", model, "'");
        return null;
    }

    ModelMask model_bit;
    if (model)
    {
        foreach (i; 0 .. device_template.num_models)
        {
            if (device_template.get_model(i, profile).wildcard_match_i(model))
            {
                model_bit = cast(ModelMask)(1 << i);
                break;
            }
        }
    }
    else
        model_bit = ModelMask.max;

    DeviceBuilder builder = g_app.devices.open(id, peer_id, private_);
    Device device = builder.device;
    assert(device.private_ == private_, "device visibility conflict");
    if (!device.name && name)
        device.name = name.make_string();

    bool has_computation(Element* target, ComputationKind kind)
    {
        foreach (ref computation; device.computations)
            if (computation.target is target && computation.kind == kind)
                return true;
        return false;
    }

    Component find_or_create_component(Component parent, ref ComponentTemplate ct)
    {
        const(char)[] comp_id = ct.get_id(profile);

        Component c = builder.component(parent, comp_id, ct.get_template(profile));
        if (ct.is_hidden())
            c.hidden = true;

        foreach (ref child; ct.components(profile))
        {
            if ((child._model_mask & model_bit) == 0)
                continue;
            find_or_create_component(c, child);
        }

        foreach (ref el; ct.elements(profile))
        {
            if ((el._model_mask & model_bit) == 0)
                continue;

            const(char)[] el_id = el.get_id(profile);

            Element* e;
            foreach (Element* existing; c.elements)
            {
                if (existing.id[] == el_id)
                {
                    e = existing;
                    break;
                }
            }
            bool is_new_element = (e is null);
            if (is_new_element)
            {
                e = alloc_element();
                e.parent = c;
                e.id = el_id.make_string();
                e.name = el.get_name(profile).make_string();
                e.desc = el.get_desc(profile).make_string();
                e.display_unit = el.get_display_units(profile).make_string();
                if (el.type != ElementTemplate.Type.map)
                    e.access = cast(manager.element.Access)el.access;
            }
            else
            {
                if (el.type != ElementTemplate.Type.map)
                    e.access = cast(manager.element.Access)(e.access | cast(manager.element.Access)el.access);
                if (!e.name)
                    e.name = el.get_name(profile).make_string();
                if (!e.desc)
                    e.desc = el.get_desc(profile).make_string();
                if (!e.display_unit)
                    e.display_unit = el.get_display_units(profile).make_string();
            }
            e.sampling_mode = el.update_frequency.freq_to_element_mode;
            if (!e.name || !e.desc || !e.display_unit)
            {
                if (const KnownElementTemplate* et = find_known_element(c.template_[], e.id[]))
                {
                    if (!e.display_unit)
                        e.display_unit = et.units.make_string();
                    if (!e.name)
                        e.name = et.name.make_string();
                    if (!e.desc)
                        e.desc = et.desc.make_string();
                }
            }

            final switch (el.type) with (ElementTemplate.Type)
            {
                case expression:
                    if (has_computation(e, ComputationKind.expression))
                        break;
                    const(char)[] expr_str = el.get_expression(profile);
                    Expression* expr = parse_expression(expr_str);
                    if (!expr)
                    {
                        writeWarning("Failed to parse expression: ", expr_str);
                        if (is_new_element)
                            free(e);
                        continue;
                    }

                    bool have_var_refs;
                    Array!(const(char)[]) refs = expr.get_element_refs(have_var_refs);
                    if (have_var_refs)
                    {
                        writeWarning("Element expressions can't have variable references: ", expr_str);
                        expr.free_expression();
                        if (is_new_element)
                            free(e);
                        continue;
                    }

                    if (refs.empty)
                    {
                        EvalContext ctx;
                        Variant value = expr.evaluate(ctx);
                        FormatId expression_format = expr.infer_format(ctx);
                        if (!expression_format.valid || value.isNull)
                        {
                            writeWarning("Element expression has no stable format: ", expr_str);
                            expr.free_expression();
                            if (is_new_element)
                                free(e);
                            continue;
                        }
                        if (is_new_element)
                            e.format = expression_format;
                        else
                            assert(e.format == expression_format || value_compatible(*format_info(expression_format), *e.data_format), "element path reused with an incompatible format");
                        if (e.record_update() == SysTime())
                            e.value = value.move;
                        e.sampling_mode = SamplingMode.constant;
                        expr.free_expression();
                    }
                    else
                    {
                        Computation comp;
                        comp.kind = ComputationKind.expression;
                        comp.device = device;
                        comp.target = e;
                        comp.expression = expr;
                        device.computations ~= comp;
                        e.sampling_mode = SamplingMode.dependent;
                    }
                    break;

                case map:
                    FormatId mapped_format;
                    foreach (ai; profile.element_aliases(el.element_index))
                    {
                        ref const(ElementDesc) alias_desc = profile.element_desc(ai);
                        const(char)[] alias_units = alias_desc.get_display_units(profile);
                        if (is_new_element && !(el.explicit & ElementTemplate.Explicit.units) && alias_units.length)
                            e.display_unit = alias_units.make_string();
                        if (!(el.explicit & ElementTemplate.Explicit.frequency))
                            e.sampling_mode = alias_desc.update_frequency.freq_to_element_mode;
                        mapped_format = create_element_handler(device, e, alias_desc, el.index);
                        if (mapped_format.valid)
                            break;
                    }
                    if (mapped_format.valid)
                    {
                        if (is_new_element)
                            e.format = mapped_format;
                        else
                            assert(e.format == mapped_format || value_compatible(*format_info(mapped_format), *e.data_format), "element path reused with an incompatible format");
                    }
                    else if (is_new_element)
                    {
                        free(e);
                        continue;
                    }
                    break;

                case sum:
                    if (has_computation(e, ComputationKind.accumulator))
                        break;
                    Computation comp;
                    comp.kind = ComputationKind.accumulator;
                    comp.device = device;
                    comp.target = e;
                    comp.source = cast(Element*)el.get_source(profile);  // path string until try_bind_pending resolves
                    comp.sum_type = cast(SumType)el.index;
                    device.computations ~= comp;
                    e.sampling_mode = SamplingMode.dependent;
                    break;

                case alias_:
                    if (has_computation(e, ComputationKind.alias_))
                        break;
                    Computation comp;
                    comp.kind = ComputationKind.alias_;
                    comp.device = device;
                    comp.target = e;
                    comp.alias_source = el.get_source(profile);
                    device.computations ~= comp;
                    e.sampling_mode = SamplingMode.dependent;
                    break;
            }

            if (is_new_element && e.format.valid)
                builder.adopt(c, e);
        }

        return c;
    }

    foreach (ref ct; device_template.components(profile))
    {
        if ((ct._model_mask & model_bit) == 0)
            continue;
        find_or_create_component(device, ct);
    }

    apply_default_retention(device);

    g_app.request_rebind();

    builder.commit();
    device.notify(ComponentEvent.tree_changed);
    device.notify(ComponentEvent.materialised);

    return device;
}

package void signal_device_lifecycle(Device device, DeviceLifecycleEvent event)
{
    foreach (h; _on_device_lifecycle[])
        h(device, event);
}

private __gshared Array!DeviceLifecycleHandler _on_device_lifecycle;

// recording intent default: every element that isn't a constant or config value gets history;
// profiles will grow explicit record/retention overrides (grammar TODO)
void apply_default_retention(Component c)
{
    import urt.time : seconds;

    enum default_min_records = 256;      // rendering floor even when older than the window
    enum default_max_records = 16_384;   // RAM ceiling; laps stalled consumers
    enum default_window = 3600.seconds;

    foreach (Element* e; c.elements)
    {
        assert(e.format.valid, "attached element has no data format");
        if (e.has_history)
            continue;
        if (e.sampling_mode == SamplingMode.constant || e.sampling_mode == SamplingMode.config)
            continue;
        e.retention(default_min_records, default_max_records);
        e.retention(default_window);
    }
    foreach (Component child; c.components)
        apply_default_retention(child);
}

unittest
{
    import urt.mem;
    import urt.string : make_string;
    import urt.time : from_unix_time_ns;

    import manager.base : ObjectFlags;
    import manager.collection : collection_type_info, item_table;

    static final class TestBinding : ActiveObject
    {
        enum type_name = "test-binding";
        enum collection_id = cast(CollectionType)0;
    nothrow @nogc:

        ~this() {}

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TestBinding, id, flags);
        }
    }

    Device d = alloc!Device(StringLit!"testdev");
    Component c = d.find_or_create_component("child");
    assert(!c.is_device);
    Component as_comp = d;
    assert(as_comp.is_device);

    // element identity: indices allocate lazily against the device's table once it registers
    DeviceTable table;
    table.insert(d);
    assert(d.cid);

    Device local_device = alloc!Device(StringLit!"testdev", 0xA1);
    Device private_device = alloc!Device(StringLit!"testdev", 0xB2, true);
    table.insert(local_device);
    table.insert(private_device);
    assert(table.length == 3);
    assert(*("testdev" in table) is d);
    assert(table.find("testdev", 0xA1) is local_device);
    assert(table.find("testdev", 0xB2) is private_device);
    assert(table.find("testdev", 0xC3) is null);
    assert(d.global && !d.local && !d.private_);
    assert(!local_device.global && local_device.local && !local_device.private_);
    assert(private_device.local && private_device.private_);
    assert(d.cid != local_device.cid && local_device.cid != private_device.cid);

    Component local_component = alloc!Component(StringLit!"child");
    local_component.parent = local_device;
    Element* local_element = alloc_element();
    local_element.parent = local_component;
    EID local_handle = local_element.ensure_eid();
    assert(local_handle.container == local_device.cid);

    Element* e = alloc_element();
    e.parent = c;
    assert(!e.eid);
    EID handle = e.ensure_eid();
    assert(handle && handle.container == d.cid && handle.index == 1);
    assert(e.ensure_eid() == handle);
    assert(table.resolve(handle) is e);
    assert(table.resolve(EID(d.cid, 2)) is null);

    // unmounted elements have no identity to allocate
    Element* stray = alloc_element();
    assert(stray.ensure_eid() == EID.invalid);

    // deref follows element-level forwards and heals the held EID
    Element* e2 = alloc_element();
    e2.parent = c;
    EID handle2 = e2.ensure_eid();
    assert(handle2.index == 2);
    d.element_ids.release(1);
    d.element_ids.forward(1, 2);
    ushort idx = handle.index;          // a stale holder still at index 1
    assert(d.element_ids.deref(idx) is e2 && idx == 2);

    DeviceBuilder binding_builder = table.create("binding-test");
    Device binding_device = binding_builder.device;
    Component binding_component = binding_builder.component("binding-component");
    Element* binding_element1 = alloc_element();
    Element* binding_element2 = alloc_element();
    Element* binding_element3 = alloc_element();
    Element* unbound_element = alloc_element();
    binding_element1.id = StringLit!"e1";
    binding_element2.id = StringLit!"e2";
    binding_element3.id = StringLit!"e3";
    unbound_element.id = StringLit!"unbound";
    binding_component.attach_element(binding_element1);
    binding_component.attach_element(binding_element2);
    binding_component.attach_element(binding_element3);
    binding_component.attach_element(unbound_element);
    unbound_element.access = manager.element.Access.write;
    unbound_element.ensure_eid();

    auto binding_table = &item_table(0);
    TestBinding[4] test_bindings;
    test_bindings[0] = alloc!TestBinding(binding_table.allocate("binding-0", 0), ObjectFlags.disabled);
    test_bindings[1] = alloc!TestBinding(binding_table.allocate("binding-1", 0), ObjectFlags.disabled);
    test_bindings[2] = alloc!TestBinding(binding_table.allocate("binding-2", 0), ObjectFlags.disabled);
    test_bindings[3] = alloc!TestBinding(binding_table.allocate("binding-3", 0), ObjectFlags.disabled);
    foreach (binding; test_bindings)
        binding_table.bind(binding.id, binding);
    scope(exit)
    {
        foreach (binding; test_bindings)
            binding.destroy();
        binding_table.free_pending();
    }
    alias ElementAccess = manager.element.Access;
    foreach (index, binding; test_bindings)
        binding_device.attach_binding(binding, binding_element1, ElementAccess.read, index == 3);
    binding_device.attach_binding(test_bindings[1], binding_element2, manager.element.Access.write);
    binding_device.attach_binding(test_bindings[1], binding_element2, manager.element.Access.read);
    binding_device.attach_binding(test_bindings[2], binding_element3, manager.element.Access.read);
    binding_device.attach_binding(test_bindings[3], binding_element2, manager.element.Access.read, true);
    enum read0 = Element.binding_entry(0, ElementAccess.read);
    enum read1 = Element.binding_entry(1, ElementAccess.read);
    enum read2 = Element.binding_entry(2, ElementAccess.read);
    enum read3 = Element.binding_entry(3, ElementAccess.read);
    enum write1 = Element.binding_entry(1, ElementAccess.write);
    enum read_write1 = Element.binding_entry(1, ElementAccess.read_write);
    assert(Element.binding_index(read_write1) == 1);
    assert(Element.binding_access(read_write1) == ElementAccess.read_write);
    foreach (index, binding; test_bindings)
        assert(binding_device.bindings[index] is binding);
    assert(!binding_device.binding_is_peer(0) && binding_device.binding_is_peer(3));
    assert(binding_element1.binding_entries[] == [read0, read1, read2, read3]);
    assert(binding_element2.binding_entries[] == [read_write1, read3, ubyte.max, ubyte.max]);
    assert(binding_element2.access == ElementAccess.read_write);
    binding_device.set_binding_access(test_bindings[1], binding_element2, ElementAccess.read);
    assert(binding_element2.access == ElementAccess.read);
    binding_device.set_binding_access(test_bindings[3], binding_element2, ElementAccess.read_write);
    binding_device.set_binding_access(test_bindings[1], binding_element2, ElementAccess.read);
    assert(binding_element2.access == ElementAccess.read_write);
    binding_device.set_binding_access(test_bindings[3], binding_element2, ElementAccess.read);
    assert(binding_element2.access == ElementAccess.read);
    binding_device.set_binding_access(test_bindings[1], binding_element2, ElementAccess.read_write);
    binding_device.detach_binding(test_bindings[1]);
    assert(binding_device.bindings.length == 4 && !binding_device.bindings[1]);
    assert(binding_element1.binding_entries[] == [read0, Element.binding_destroyed, read2, read3]);
    assert(binding_element2.binding_entries[] == [Element.binding_destroyed, read3, ubyte.max, ubyte.max]);
    assert(binding_element2.access == ElementAccess.read);
    assert(unbound_element.access == ElementAccess.write);
    binding_device.attach_binding(test_bindings[1], binding_element3, manager.element.Access.read);
    binding_device.attach_binding(test_bindings[1], binding_element1, manager.element.Access.write);
    assert(binding_device.bindings[1] is test_bindings[1]);
    assert(binding_element1.binding_entries[] == [read0, write1, read2, read3]);
    assert(binding_element1.access == ElementAccess.read_write);
    foreach (binding; test_bindings)
        binding_device.detach_binding(binding);
    foreach (binding; binding_device.bindings)
        assert(!binding);
    assert(!binding_device.binding_is_peer(3));
    ubyte[Element.max_bindings] destroyed_bindings = Element.binding_destroyed;
    assert(binding_element1.binding_entries[] == destroyed_bindings[]);
    assert(binding_element1.access == ElementAccess.none);
    assert(unbound_element.access == ElementAccess.write);
    binding_device.attach_binding(test_bindings[0], binding_element1, ElementAccess.read, true);
    assert(binding_device.binding_is_peer(0));
    binding_device.detach_binding(test_bindings[0]);
    assert(!binding_device.binding_is_peer(0));

    // A committed batch reaches an accumulator as every sample, not only the tip.
    static immutable DataFormat f64_sampled = DataFormat(ValueType.f64, SeriesKind.sampled);
    Element source;
    Element target;
    source.format = register_format(f64_sampled);
    target.format = source.format;
    Computation sum;
    sum.kind = ComputationKind.accumulator;
    sum.source = &source;
    sum.target = &target;
    sum.sum_type = SumType.sum;
    source.subscribe(&sum.element_updated);
    double[3] values = [1.0, 2.0, 3.0];
    SysTime[3] times = [from_unix_time_ns(100_000), from_unix_time_ns(200_000),
                        from_unix_time_ns(300_000)];
    source.write_samples(values[], times[]);
    assert(target.value.asDouble == 6.0);
    source.unsubscribe(&sum.element_updated);
    source.teardown();

    Element power, integral;
    power.format = register_value_format!double();
    Computation right;
    right.kind = ComputationKind.accumulator;
    right.sum_type = SumType.right;
    right.source = &power;
    right.target = &integral;
    integral.format = right.infer_accumulator_format(&power);
    power.subscribe(&right.element_updated);
    power.force_update(from_unix_time_ns(1_000_000_000));
    assert(!power.has_value && power.last_update == SysTime());
    power.write_sample(3.0, from_unix_time_ns(2_000_000_000));
    assert(!integral.has_value);
    power.write_sample(2.0, from_unix_time_ns(3_000_000_000));
    assert(integral.value.asQuantity().value == 2.0);
    power.unsubscribe(&right.element_updated);
    power.teardown();
    integral.teardown();

    DeviceTable devices;
    DeviceBuilder lb = devices.create("liveness-test");
    Device ld = lb.device;
    lb.commit();
    Element* online = ld.find_element("status.online");
    assert(online && online.access == manager.element.Access.read && online.sampling_mode == SamplingMode.report);
    assert(ld.online_status == OnlineStatus.unknown);
    int src_a, src_b;
    ld.set_online(&src_a, true);
    assert(ld.online_status == OnlineStatus.online && online.value.asBool());
    ld.set_online(&src_b, false);
    assert(ld.online_status == OnlineStatus.online);
    ld.set_online(&src_a, false);
    assert(ld.online_status == OnlineStatus.offline && !online.value.asBool());
    ld.remove_online_source(&src_a);
    assert(ld.online_status == OnlineStatus.offline);
    ld.remove_online_source(&src_b);
    assert(ld.online_status == OnlineStatus.offline && !online.value.asBool());

    // home is a session with the device's own node, relay repeats what it heard with the origin's time
    Device rd = devices.create("relayed", 0xF993).device;
    Element* status = rd.find_element("status.online");
    int home, relay, other;
    SysTime at(uint s) => from_unix_time_ns(1_800_000_000_000_000_000 + s * 1_000_000_000L);
    rd.set_online(&home, true, at(1), true);
    rd.set_online(&relay, true, at(2));
    rd.set_online(&relay, false, at(2));
    assert(status.value.asBool(), "a relay that lost its source refutes nothing");
    rd.set_online(&relay, true, at(2));
    rd.set_online(&home, false, at(5), true);
    rd.remove_online_source(&home);
    rd.update(getTime() + 3.seconds);
    assert(!status.value.asBool() && status.last_update == at(5), "a relay's older true never undoes the origin's false");
    rd.set_online(&home, true, at(9), true);
    rd.set_online(&relay, false, at(5));
    assert(status.value.asBool() && status.last_update == at(9));
    rd.remove_online_source(&home);
    assert(!status.value.asBool() && status.last_update == at(9), "a loss carries the last time heard");

    // an equal true after a loss may be an echo
    rd.set_online(&relay, true, at(9));
    rd.update();
    assert(!status.value.asBool());
    rd.set_online(&relay, false, at(9));
    rd.update(getTime() + 3.seconds);
    assert(!status.value.asBool(), "a true that turned false while it waited never shows");
    rd.set_online(&relay, true, at(9));
    rd.remove_online_source(&relay);
    rd.update(getTime() + 3.seconds);
    assert(!status.value.asBool(), "nor does one whose source was lost while it waited");
    rd.set_online(&relay, true, at(9));
    rd.update(getTime() + 3.seconds);
    assert(status.value.asBool() && status.last_update == at(9));
    rd.remove_online_source(&relay);
    rd.set_online(&relay, true, at(13));
    assert(status.value.asBool(), "a newer true is believed at once");

    rd.set_online(&other, true, at(11));
    rd.set_online(&other, false, at(12));
    assert(status.value.asBool(), "a relay's false older than the true shown is an echo too");
    rd.set_online(&home, true, at(14), true);
    rd.set_online(&home, false, at(15), true);
    rd.set_online(&home, true, at(3), true);
    assert(status.value.asBool(), "the device's own node is believed though its clock went back");
    rd.set_online(&home, false, at(4), true);
    rd.update(getTime() + 3.seconds);
    assert(!status.value.asBool() && status.last_update == at(15) + 1.msecs);

    // nobody owns a global device, so one node's false does not hide another node's source for good
    Device gd = devices.create("shared").device;
    gd.set_online(&relay, true, at(1));
    gd.set_online(&other, true, at(2));
    gd.set_online(&other, false, at(5));
    assert(gd.online_status == OnlineStatus.offline, "it may be an echo");
    gd.update(getTime() + 3.seconds);
    assert(gd.online_status == OnlineStatus.online);
    gd.remove_online_source(&other);
    assert(gd.online_status == OnlineStatus.online);
    gd.remove_online_source(&relay);
    assert(gd.online_status == OnlineStatus.offline, "a source that had nothing new to say still withdraws");
    gd.set_online(&other, true, at(9));
    gd.set_online(&other, false, at(12));
    gd.remove_online_source(&other);
    gd.set_online(&other, true, at(3));
    gd.update(getTime() + 3.seconds);
    assert(gd.online_status == OnlineStatus.online, "a node may restart with an unset clock");
    gd.remove_online_source(&other);
    assert(gd.online_status == OnlineStatus.offline);

    // a local source outlives a peer's newer false, which is passed on by its time alone
    Device md = devices.create("mixed").device;
    status = md.find_element("status.online");
    md.set_online(&src_a, true);
    SysTime shown = status.last_update;
    md.set_online(&relay, true, shown);
    md.set_online(&relay, false, shown + 1.seconds);
    assert(md.online_status == OnlineStatus.online && status.value.asBool() && status.last_update == shown + 1.seconds);
    md.remove_online_source(&src_a);
    assert(md.online_status == OnlineStatus.offline && !status.value.asBool());
    md.update(getTime() + 3.seconds);
    assert(md.online_status == OnlineStatus.offline);

    // each true waits for itself
    void later(Duration time)
    {
        foreach (ref s; gd._online_sources)
        {
            if (s.counts_at != MonoTime())
                s.counts_at -= time;
        }
        if (gd._regain_at != MonoTime())
            gd._regain_at -= time;
        gd.update();
    }
    foreach (genuine; 0 .. 2)
    {
        gd.set_online(&relay, true, at(4));
        later(1800.msecs);
        gd.set_online(&other, true, at(3));
        gd.remove_online_source(&relay);
        later(300.msecs);
        assert(gd.online_status == OnlineStatus.offline, "a true borrowed another's wait");
        if (!genuine)
            gd.set_online(&other, false, at(5));
        later(1800.msecs);
        assert(gd.online_status == (genuine ? OnlineStatus.online : OnlineStatus.offline));
        gd.remove_online_source(&other);
        assert(gd.online_status == OnlineStatus.offline);
    }
    gd.set_online(&home, true, at(14));
    gd.set_online(&relay, true, at(3));
    gd.remove_online_source(&home);
    assert(gd.online_status == OnlineStatus.offline, "nor does a stale true borrow another's newer one");
    later(2.seconds);
    assert(gd.online_status == OnlineStatus.online);
    gd.remove_online_source(&relay);
}
