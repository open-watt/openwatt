module protocol.mqtt.ha_discovery;

version (mqtt):

import urt.array;
import urt.conv : parse_float;
import urt.format.json;
import urt.hash : fnv1;
import urt.lifetime : move;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.temp : tconcat;
import urt.meta.enuminfo : make_enum_info, VoidEnumInfo;
import urt.si.quantity : VarQuantity;
import urt.si.unit : ScaledUnit;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.component;
import manager.device;
import manager.element;
import manager.expression : EvalContext, Expression, free_expression;
import manager.sample : register_constraint, register_enum_info;
import manager.series : format_info, register_format;
import manager.series : Constraint, DataFormat, Scalar, SeriesKind, ValueType;

import protocol.mqtt.ha_jinja : compile_jinja_template;

nothrow @nogc:


alias DiscoveryPublish = void delegate(const(char)[] topic, const(ubyte)[] payload, MonoTime timestamp) nothrow @nogc;

// TODO: Revisit MQTT discovery as a synthesized dynamic profile/binding once MQTT
// element descriptors can carry value and command transforms.

struct HADiscoveryTopic
{
    const(char)[] domain;
    const(char)[] node_id;
    const(char)[] object_id;
    bool bundled;
}

bool parse_ha_discovery_topic(const(char)[] prefix, const(char)[] topic, out HADiscoveryTopic result) pure
{
    result = HADiscoveryTopic.init;
    if (prefix.empty || topic.length <= prefix.length || !topic.startsWith(prefix) || topic[prefix.length] != '/')
        return false;

    const(char)[] tail = topic[prefix.length + 1 .. $];
    const(char)[] first = tail.split!'/';
    const(char)[] second = tail.split!'/';
    const(char)[] third = tail.split!'/';
    if (first.empty || second.empty || third.empty)
        return false;

    if (tail.empty)
    {
        if (third != "config")
            return false;
        result.domain = first;
        result.object_id = second;
        result.bundled = first == "device";
        return true;
    }

    const(char)[] fourth = tail.split!'/';
    if (!tail.empty || fourth != "config" || first == "device")
        return false;
    result.domain = first;
    result.node_id = second;
    result.object_id = third;
    return true;
}

struct HADiscovery
{
nothrow @nogc:

    @disable this(this);

    ~this()
    {
        clear_entities();
    }

    void configure(const(char)[][] prefixes, DiscoveryPublish publisher = null)
    {
        suspend();
        clear_entities();
        _prefixes.clear();
        foreach (prefix; prefixes)
        {
            const(char)[] normalised = normalise_prefix(prefix);
            if (!normalised.empty)
                _prefixes ~= normalised.make_string();
        }
        if (publisher)
            resume(publisher);
    }

    void resume(DiscoveryPublish publisher)
    {
        if (_active)
            return;
        _publisher = publisher;
        _active = publisher !is null;
        if (!_active)
            return;
        foreach (ref entity; _entities)
            attach_writer(entity);
    }

    // the transport is gone, so every availability observation is stale and every vote retracts
    void suspend()
    {
        if (!_active)
            return;
        foreach (ref entity; _entities)
            detach_writer(entity);
        _publisher = null;
        _active = false;
        forget_availability();
    }

    bool handle_publish(const(char)[] topic, const(ubyte)[] payload, MonoTime timestamp)
    {
        if (_prefixes.empty)
            return false;

        HADiscoveryTopic discovery_topic;
        foreach (ref prefix; _prefixes)
        {
            if (parse_ha_discovery_topic(prefix[], topic, discovery_topic))
            {
                handle_config(discovery_topic, topic, payload);
                return true;
            }
        }

        handle_state_publish(topic, payload, timestamp);
        return false;
    }

    // a retained replay only seeds availability nobody has observed yet; live observations are newer
    void handle_state_publish(const(char)[] topic, const(ubyte)[] payload, MonoTime timestamp, bool replay = false)
    {
        if (_prefixes.empty || payload.empty)
            return;
        foreach (ref entity; _entities)
        {
            if (entity.state_topic[] == topic)
                write_state(entity, payload, cast(SysTime)timestamp);
            foreach (i; 0 .. entity.availability.length)
                if (entity.availability[i].topic[] == topic && !(replay && entity.availability[i].state))
                    apply_availability(entity, i, payload, replay);
        }
    }

    size_t entity_count() const pure
        => _entities.length;

private:
    alias log = Log!"mqtt.discovery";

    struct HADevice
    {
        String identity;
        Device device;
        bool announced;
    }

    struct HAAvailability
    {
        String topic;
        String payload_available;
        String payload_not_available;
        String expression_source;
        Expression* expression;
        ubyte state;
    }

    struct HAEntity
    {
        @disable this(this);

        String config_topic;
        String component_key;
        String domain;
        String object_id;
        String state_topic;
        String command_topic;
        String value_template;
        String command_template;
        String value_expression_source;
        String command_expression_source;
        String payload_on;
        String payload_off;
        String unit;
        String state_class;
        const(VoidEnumInfo)* select_info;
        Element* state;
        Device device;
        Expression* value_expression;
        Expression* command_expression;
        Array!HAAvailability availability;
        ubyte availability_mode;
        ubyte available;
        bool live_verdict;
        bool value_template_valid;
        bool command_template_valid;
        bool writable;
    }

    struct HAEntityId
    {
        String identity;
        String id;
        Device device;
    }

    Array!String _prefixes;
    Array!HADevice _devices;
    Array!HAEntity _entities;
    Array!HAEntityId _entity_ids;
    DiscoveryPublish _publisher;
    bool _active;
    bool _observing;

    static const(char)[] normalise_prefix(const(char)[] prefix) pure
    {
        while (!prefix.empty && prefix[$ - 1] == '/')
            prefix = prefix[0 .. $ - 1];
        while (!prefix.empty && prefix[0] == '/')
            prefix = prefix[1 .. $];
        return prefix;
    }

    void clear_entities()
    {
        foreach (ref entity; _entities)
            release_entity(entity);
        _entities.clear();
        forget_availability();
    }

    void forget_availability()
    {
        foreach (ref entity; _entities)
        {
            foreach (ref a; entity.availability)
                a.state = 0;
            entity.available = 0;
            entity.live_verdict = false;
        }
        if (g_app)
            foreach (ref record; _devices)
                record.device.remove_online_source(&this);
    }

    void release_entity(ref HAEntity entity)
    {
        if (_active)
            detach_writer(entity);
        if (entity.value_expression)
            entity.value_expression.free_expression();
        entity.value_expression = null;
        if (entity.command_expression)
            entity.command_expression.free_expression();
        entity.command_expression = null;
        foreach (ref a; entity.availability)
            if (a.expression)
                a.expression.free_expression();
        entity.availability.clear();
    }

    // a deleted entity's value is no longer known; a reconfigured one keeps its element
    void remove_entities(const(char)[] config_topic, bool deleted)
    {
        Device device;
        for (size_t i = 0; i < _entities.length; )
        {
            if (_entities[i].config_topic[] != config_topic)
            {
                ++i;
                continue;
            }
            release_entity(_entities[i]);
            if (deleted && _entities[i].state)
                _entities[i].state.invalidate();
            device = _entities[i].device;
            _entities.removeSwapLast(i);
        }
        if (device)
            refresh_device_online(device);
    }

    void handle_config(ref const HADiscoveryTopic topic, const(char)[] config_topic, const(ubyte)[] payload)
    {
        bool deleted = payload.empty || !g_app;
        remove_entities(config_topic, deleted);
        if (deleted || topic.domain == "device_automation" || topic.domain == "tag")
            return;

        JsonWalk root_walk = JsonWalk(cast(const(char)[])payload);
        HAConfig root;
        bool valid = root.read(root_walk, topic.bundled ? bundle_texts : entity_texts);
        JsonWalk device_walk = JsonWalk(root.container(HAKey.device, JsonEvent.begin_object));
        HAConfig device;
        String device_id;
        const(char)[] fault = root_walk.fault;
        if (valid && device_walk.reader.event == JsonEvent.begin_object)
        {
            valid = device.read(device_walk, device_texts);
            fault = device_walk.fault;
            if (valid)
                valid = device_identity(device, device_id, fault);
        }
        if (!valid)
        {
            log_invalid("discovery payload", null, config_topic, fault);
            return;
        }

        if (topic.bundled)
        {
            JsonWalk components = JsonWalk(root.container(HAKey.components, JsonEvent.begin_object));
            if (components.reader.event != JsonEvent.begin_object)
            {
                log.warning("Home Assistant device discovery payload has no components on ", config_topic);
                return;
            }
            while (components.next_item())
            {
                Array!char key_text;
                const(char)[] raw_key = components.reader.text;
                const(char)[] component_key = decode(raw_key, key_text);
                if (components.reader.next() != JsonEvent.begin_object)
                    continue;
                HAConfig config;
                components.fault = component_key.ptr ? null : "its name";
                if (!component_key.ptr || !config.read(components, component_texts))
                {
                    log_invalid("component ", raw_key, config_topic, components.fault);
                    continue;
                }
                const(char)[] domain = config.text(HAKey.platform);
                if (domain.empty)
                    continue;
                add_entity(config_topic, component_key, domain, component_key, topic.node_id, root, config, device, device_id[]);
            }
            return;
        }

        add_entity(config_topic, null, topic.domain, topic.object_id, topic.node_id, root, root, device, device_id[]);
    }

    void add_entity(const(char)[] config_topic, const(char)[] component_key, const(char)[] domain, const(char)[] topic_object_id, const(char)[] node_id, ref HAConfig root, ref HAConfig config, ref HAConfig device, const(char)[] identity)
    {
        const(char)[] object_id = config.text(HAKey.object_id);
        if (object_id.empty)
            object_id = topic_object_id;
        const(char)[] unique_id = config.text(HAKey.unique_id);

        if (identity.empty)
            identity = unique_id;
        if (identity.empty)
            identity = !node_id.empty ? node_id : object_id;
        if (identity.empty)
            identity = config_topic;

        HADevice* record = find_or_create_device(identity);
        if (!record)
            return;
        DeviceBuilder builder = record.device.edit();
        apply_device_info(builder, *record, device, identity);

        const(char)[] base_topic = config.text(HAKey.base_topic);
        if (base_topic.empty)
            base_topic = root.text(HAKey.base_topic);

        String state_topic = resolve_topic(config.text(HAKey.state_topic), base_topic);
        String command_topic = resolve_topic(config.text(HAKey.command_topic), base_topic);
        const(char)[] entity_name = config.text(HAKey.name);
        const(char)[] device_class = config.text(HAKey.device_class);
        const(char)[] unit = config.text(HAKey.unit_of_measurement);
        const(char)[] state_class = config.text(HAKey.state_class);

        const(char)[] entity_identity = unique_id.empty
            ? tconcat(domain, ":", object_id)
            : unique_id;
        const(char)[] entity_id = find_or_create_entity_id(record.device, entity_identity, object_id, record.identity[]);
        if (entity_id.empty)
            return;

        const(VoidEnumInfo)* select_info;
        if (domain == "select")
        {
            const(char)[] enum_name = tconcat(record.device.id[], ".ha.", entity_id);
            select_info = synth_select_enum(config, enum_name);
            if (!select_info)
            {
                log.warning("invalid Home Assistant select options on ", config_topic);
                return;
            }
        }

        const(char)[] path = tconcat("ha.", entity_id);
        Element* prior_state = record.device.find_element(path);
        FormatId state_format;
        if (select_info)
        {
            if (prior_state)
            {
                const(DataFormat)* prior_format = prior_state.data_format;
                if (prior_format.type != ValueType.u16 ||
                    prior_format.desc != DataFormat.Desc.enum_)
                {
                    log.warning("Home Assistant select changed an existing non-select element: ", path);
                    return;
                }
            }
            state_format = register_format(DataFormat(ValueType.u16, SeriesKind.held, select_info));
            // changed options rebind the enum NAME to new info; the element takes the new
            // format, prior formats and their records stay valid under the old definition
            if (prior_state && prior_state.format != state_format)
                prior_state.format = state_format;
        }
        else
            state_format = make_state_format(config, domain, unit, state_class);
        Element* state = builder.element(path, state_format);
        Component ha_component = record.device.find_component("ha");
        if (ha_component && ha_component.name.empty)
            ha_component.name = StringLit!"Home Assistant";

        state.name = (entity_name.empty ? object_id : entity_name).make_string();
        state.desc = device_class.make_string();
        state.display_unit = unit.make_string();
        state.sampling_mode = SamplingMode.report;
        if (select_info)
        {
            if (state.value.is_enum)
            {
                const(char)[] prior = select_info.key_for_raw(state.value.asLong);
                state.value(prior.ptr ? select_info.value_for(prior) : Variant());
            }
        }

        HAEntity* entity = &_entities.pushBack();
        entity.config_topic = config_topic.make_string();
        entity.component_key = component_key.make_string();
        entity.domain = domain.make_string();
        entity.object_id = object_id.make_string();
        entity.state_topic = state_topic.move;
        entity.command_topic = command_topic.move;
        entity.value_template = config.text(HAKey.value_template).make_string();
        entity.command_template = config.text(HAKey.command_template).make_string();
        entity.value_template_valid = compile_jinja_template(entity.value_template[], entity.value_expression_source, entity.value_expression);
        entity.command_template_valid = compile_jinja_template(entity.command_template[], entity.command_expression_source, entity.command_expression);
        entity.payload_on = state_payload(config, true).make_string();
        entity.payload_off = state_payload(config, false).make_string();
        entity.unit = unit.make_string();
        entity.state_class = state_class.make_string();
        entity.select_info = select_info;
        entity.state = state;
        entity.device = record.device;
        parse_availability(*entity, config, root, base_topic);
        entity.writable = supports_write(domain, entity.command_topic[], entity.command_template_valid);
        state.access = entity.writable ? Access.read_write : Access.read;
        mount_status_alias(builder, record.device, *state, entity_id);
        if (_active)
            attach_writer(*entity);

        builder.commit();
        if (!record.announced)
        {
            record.announced = true;
            record.device.notify(ComponentEvent.materialised);
        }
    }

    HADevice* find_or_create_device(const(char)[] identity)
    {
        foreach (ref record; _devices)
            if (record.identity[] == identity)
                return &record;

        String base_id = safe_id(identity);
        String id;
        if (!(base_id[] in g_app.devices))
            id = base_id.move;
        else
        {
            for (size_t suffix = 2; suffix < ushort.max; ++suffix)
            {
                const(char)[] candidate = tconcat(base_id[], suffix);
                if (!(candidate in g_app.devices))
                {
                    id = candidate.make_string();
                    break;
                }
            }
        }
        if (id.empty)
            return null;

        DeviceBuilder builder = g_app.devices.create(id[]);
        Device device = builder.device;
        builder.commit();

        HADevice* record = &_devices.pushBack();
        record.identity = identity.make_string();
        record.device = device;
        return record;
    }

    const(char)[] find_or_create_entity_id(Device device, const(char)[] identity, const(char)[] object_id, const(char)[] device_identity)
    {
        foreach (ref entry; _entity_ids)
            if (entry.device is device && entry.identity[] == identity)
                return entry.id[];

        String base_id = safe_id(object_id);
        String device_id = safe_id(device_identity);
        if (base_id.length > device_id.length &&
            base_id[].startsWith(device_id[]) &&
            base_id[device_id.length] == '_')
        {
            String local_id = base_id[device_id.length + 1 .. $].make_string();
            base_id = local_id.move;
        }

        String id;
        for (size_t suffix = 1; suffix < ushort.max; ++suffix)
        {
            const(char)[] candidate = suffix == 1 ? base_id[] : tconcat(base_id[], suffix);
            bool occupied = device.find_element(tconcat("ha.", candidate)) !is null;
            if (!occupied)
            {
                foreach (ref entry; _entity_ids)
                {
                    if (entry.device is device && entry.id[] == candidate)
                    {
                        occupied = true;
                        break;
                    }
                }
            }
            if (!occupied)
            {
                id = candidate.make_string();
                break;
            }
        }
        if (id.empty)
            return null;

        HAEntityId* entry = &_entity_ids.pushBack();
        entry.identity = identity.make_string();
        entry.id = id.move;
        entry.device = device;
        return entry.id[];
    }

    void apply_device_info(ref DeviceBuilder builder, ref HADevice record, ref HAConfig config, const(char)[] identity)
    {
        Device device = record.device;
        const(char)[] name = config.text(HAKey.name);
        if (name.empty)
            name = identity;
        device.name = name.make_string();

        set_info(builder, "name", name, "Device Name");
        set_info(builder, "manufacturer_name", config.text(HAKey.manufacturer), "Manufacturer");
        set_info(builder, "model_name", config.text(HAKey.model), "Model");
        set_info(builder, "model_id", config.text(HAKey.model_id), "Model ID");
        set_info(builder, "serial_number", config.text(HAKey.serial_number), "Serial Number");
        set_info(builder, "software_version", config.text(HAKey.sw_version), "Software Version");
        set_info(builder, "hardware_version", config.text(HAKey.hw_version), "Hardware Version");
        Component info = device.find_component("info");
        if (info)
            info.template_ = StringLit!"DeviceInfo";
    }

    static void set_info(ref DeviceBuilder builder, const(char)[] id, const(char)[] value, const(char)[] name)
    {
        if (value.empty)
            return;
        Element* element = builder.constant(tconcat("info.", id), value);
        element.name = name.make_string();
        element.sampling_mode = SamplingMode.constant;
        element.access = Access.read;
    }

    static void parse_availability(ref HAEntity entity, ref HAConfig config, ref HAConfig root, const(char)[] base_topic)
    {
        // a list entry names its topic and template directly; the single form uses the prefixed keys
        static void add(ref HAEntity entity, const(char)[] base_topic, ref HAConfig object, HAConfig* fallback, bool list_item)
        {
            const(char)[] get(HAKey key)
            {
                const(char)[] value = object.text(key);
                return value.ptr || !fallback ? value : fallback.text(key);
            }

            HAAvailability a;
            a.topic = resolve_topic(list_item ? get(HAKey.topic) : get(HAKey.availability_topic), base_topic);
            if (a.topic.empty)
                return;
            const(char)[] template_ = list_item ? get(HAKey.value_template) : get(HAKey.availability_template);
            if (!template_.empty)
            {
                if (!compile_jinja_template(template_, a.expression_source, a.expression))
                    return;
            }
            const(char)[] available = get(HAKey.payload_available);
            const(char)[] not_available = get(HAKey.payload_not_available);
            a.payload_available = (available.ptr ? available : "online").make_string();
            a.payload_not_available = (not_available.ptr ? not_available : "offline").make_string();
            entity.availability.pushBack(a.move);
        }

        const(char)[] mode = config.text(HAKey.availability_mode);
        if (!mode.ptr)
            mode = root.text(HAKey.availability_mode);
        entity.availability_mode = mode == "all" ? 1 : mode == "any" ? 2 : 0;

        JsonValue list = config.values[HAKey.availability];
        if (list.type == JsonEvent.none)
            list = root.values[HAKey.availability];
        if (list.type == JsonEvent.none)
            add(entity, base_topic, config, &root, false);
        else if (list.type == JsonEvent.begin_object || list.type == JsonEvent.begin_array)
        {
            JsonWalk walk = JsonWalk(list.text);
            do
            {
                HAConfig item;
                if (item.read(walk, availability_entry_texts))
                    add(entity, base_topic, item, null, true);
                else if (walk.reader.event == JsonEvent.end_object)
                    log_invalid("availability of ", entity.object_id[], entity.config_topic[], walk.fault);
            }
            while (walk.next_item());
        }
    }

    void apply_availability(ref HAEntity entity, size_t index, const(ubyte)[] payload, bool replay)
    {
        HAAvailability* a = &entity.availability[index];
        const(char)[] token = (cast(const(char)[])payload).trim();
        Variant rendered;
        if (a.expression)
        {
            Variant raw = Variant(token);
            rendered = evaluate_template(a.expression, raw, token);
            if (!rendered.isString)
                return;
            token = rendered.asString().trim();
        }
        ubyte state = token == a.payload_available[] ? 1 : token == a.payload_not_available[] ? 2 : 0;
        if (state == 0)
            return;
        a.state = state;

        // availability_mode: latest follows the topic last heard, all needs every topic up, any needs one
        ubyte verdict = state;
        if (entity.availability_mode == 0)
        {
            if (replay && entity.live_verdict)
                return;
        }
        else
        {
            bool any_up, any_down, all_up = true;
            foreach (ref other; entity.availability)
            {
                any_up |= other.state == 1;
                any_down |= other.state == 2;
                all_up &= other.state == 1;
            }
            if (entity.availability_mode == 1)
                verdict = any_down ? 2 : all_up ? 1 : 0;
            else
                verdict = any_up ? 1 : any_down ? 2 : 0;
        }
        entity.live_verdict = !replay;
        if (verdict == entity.available)
            return;
        entity.available = verdict;
        refresh_device_online(entity.device);
    }

    // a device is reachable while any of its entities says so; entities without availability never vote
    void refresh_device_online(Device device)
    {
        bool any_up, any_down;
        foreach (ref entity; _entities)
        {
            if (entity.device !is device)
                continue;
            any_up |= entity.available == 1;
            any_down |= entity.available == 2;
        }
        if (any_up || any_down)
            device.set_online(&this, any_up);
        else
            device.remove_online_source(&this);
    }

    static void log_invalid(const(char)[] what, const(char)[] name, const(char)[] config_topic, const(char)[] fault)
    {
        log.warning("invalid Home Assistant ", what, name, " on ", config_topic, fault.empty ? "" : ": bad escape in ", fault);
    }

    static bool device_identity(ref HAConfig device, out String identity, ref const(char)[] fault)
    {
        const(char)[] id = device.text(HAKey.identifiers);
        if (!id.empty)
        {
            identity = id.make_string();
            return true;
        }

        static immutable HAKey[2] lists = [ HAKey.identifiers, HAKey.connections ];
        foreach (key; lists)
        {
            JsonWalk walk = JsonWalk(device.container(key, JsonEvent.begin_array));
            while (walk.next_item())
            {
                if (key == HAKey.connections)
                {
                    if (walk.reader.event != JsonEvent.begin_array || walk.reader.next() == JsonEvent.end_array)
                        continue;
                    walk.reader.skip();
                    walk.reader.next();
                }
                if (walk.reader.event == JsonEvent.text && !walk.reader.text.empty)
                {
                    Array!char decoded;
                    id = decode(walk.reader.text, decoded);
                    identity = id.make_string();
                    if (!id.ptr)
                        fault = key == HAKey.identifiers ? "identifiers" : "connections";
                    return id.ptr !is null;
                }
            }
        }
        return true;
    }

    static String resolve_topic(const(char)[] topic, const(char)[] base)
    {
        if (topic.empty)
            return String();
        if (base.empty || topic.findFirst('~') == topic.length)
            return topic.make_string();
        if (topic == "~")
            return base.make_string();
        if (topic.startsWith("~/"))
            return tconcat(base, topic[1 .. $]).make_string();
        if (topic.length >= 2 && topic[$ - 2 .. $] == "/~")
            return tconcat(topic[0 .. $ - 1], base).make_string();
        return topic.make_string();
    }

    static const(char)[] state_payload(ref HAConfig config, bool on)
    {
        const(char)[] value = on
            ? config.text(HAKey.state_on)
            : config.text(HAKey.state_off);
        if (value.empty)
            value = on
                ? config.text(HAKey.payload_on)
                : config.text(HAKey.payload_off);
        return value.empty ? (on ? "ON" : "OFF") : value;
    }

    static bool supports_write(const(char)[] domain, const(char)[] command_topic, bool command_template_valid) pure
    {
        if (command_topic.empty || !command_template_valid)
            return false;
        return domain == "switch" || domain == "number" || domain == "select" || domain == "text";
    }

    void attach_writer(ref HAEntity entity)
    {
        if (entity.writable && entity.state)
            entity.state.subscribe(&on_element_change);
    }

    void detach_writer(ref HAEntity entity)
    {
        if (entity.writable && entity.state)
            entity.state.unsubscribe(&on_element_change);
    }

    void on_element_change(ref const SampleUpdate update)
    {
        if (_observing || !_publisher || !update.value_ready)
            return;
        publish_element(update);
    }

    void publish_element(ref const SampleUpdate update)
    {
        foreach (ref entity; _entities)
        {
            if (entity.state != update.element || !entity.writable)
                continue;

            const(char)[] payload;
            char[128] buffer = void;
            Variant selected;
            Variant transformed;
            const(Variant)* command_value = &update.value;
            if (entity.select_info)
            {
                const(char)[] option;
                if (!select_option(entity.select_info, update.value, option))
                    return;
                selected = Variant(option);
                command_value = &selected;
            }
            if (entity.command_expression)
            {
                transformed = evaluate_template(entity.command_expression, *command_value, null);
                if (transformed.isNull)
                    return;
                command_value = &transformed;
            }

            if (!entity.command_expression && entity.domain[] == "switch" && command_value.isBool)
                payload = command_value.asBool ? entity.payload_on[] : entity.payload_off[];
            else if (command_value.isString)
                payload = command_value.asString();
            else
            {
                ptrdiff_t len = write_json(*command_value, buffer[], true);
                if (len <= 0)
                    return;
                payload = buffer[0 .. len];
            }
            _publisher(entity.command_topic[], cast(const(ubyte)[])payload, getTime());
            return;
        }
    }

    void write_state(ref HAEntity entity, const(ubyte)[] payload, SysTime timestamp)
    {
        const(char)[] text = cast(const(char)[])payload;
        Variant transformed;
        const(Variant)* value;
        if (!entity.value_template.empty)
        {
            if (!entity.value_template_valid || !entity.value_expression)
                return;
            Variant raw = Variant(text.trim());
            transformed = evaluate_template(entity.value_expression, raw, text);
            if (transformed.isNull)
                return;
            value = &transformed;
        }

        _observing = true;
        scope(exit) _observing = false;

        if (entity.domain[] == "binary_sensor" || entity.domain[] == "switch")
        {
            if (value && value.isBool)
                entity.state.value(value.asBool, timestamp);
            else
            {
                const(char)[] token = value && value.isString ? value.asString() : text.trim();
                if (token == entity.payload_on[])
                    entity.state.value(true, timestamp);
                else if (token == entity.payload_off[])
                    entity.state.value(false, timestamp);
            }
            return;
        }

        if (entity.select_info)
        {
            const(char)[] option;
            if (value)
            {
                if (!value.isString)
                    return;
                option = value.asString();
            }
            else
                option = text.trim();

            if (option == "unknown" || option == "unavailable")
            {
                entity.state.value(Variant(), timestamp);
                return;
            }

            Variant selected = entity.select_info.value_for(option);
            if (!selected.isNull)
                entity.state.value(selected, timestamp);
            return;
        }

        if (value)
        {
            if (value.isNumber)
            {
                write_number(entity, value.asDouble, timestamp);
                return;
            }
            if (value.isBool)
            {
                entity.state.value(value.asBool, timestamp);
                return;
            }
            if (value.isString)
                text = value.asString();
            else
                return;
        }

        text = text.trim();
        if (text == "unknown" || text == "unavailable")
        {
            entity.state.value(Variant(), timestamp);
            return;
        }

        bool numeric = entity.domain[] == "number" || !entity.unit.empty || !entity.state_class.empty;
        if (numeric)
        {
            size_t taken;
            double number = parse_float(text, &taken);
            if (taken == text.length)
            {
                write_number(entity, number, timestamp);
                return;
            }
        }
        entity.state.value(text, timestamp);
    }

    static void write_number(ref HAEntity entity, double value, SysTime timestamp)
    {
        if (!entity.unit.empty)
        {
            ScaledUnit unit;
            float pre_scale;
            ptrdiff_t taken = unit.parse_unit(entity.unit[], pre_scale, false);
            if (taken == entity.unit.length)
            {
                entity.state.value(VarQuantity(value * pre_scale, unit), timestamp);
                return;
            }
        }
        entity.state.value(value, timestamp);
    }

    static Variant evaluate_template(Expression* expression, ref const Variant value, const(char)[] json)
    {
        TemplateVariables variables = TemplateVariables(&value, json);
        EvalContext context;
        context.variable = &variables.get;
        return expression.evaluate(context);
    }

    static FormatId make_state_format(ref HAConfig config, const(char)[] domain, const(char)[] unit_text, const(char)[] state_class)
    {
        if (domain == "binary_sensor" || domain == "switch")
            return register_format(DataFormat(ValueType.bool_, SeriesKind.held));

        if (domain != "number" && unit_text.empty && state_class.empty)
        {
            DataFormat text = DataFormat(ValueType.char_, SeriesKind.held);
            text.count = 0;
            return register_format(text);
        }

        ScaledUnit unit;
        float pre_scale = 1;
        if (!unit_text.empty && unit.parse_unit(unit_text, pre_scale, false) != unit_text.length)
        {
            unit = ScaledUnit();
            pre_scale = 1;
        }

        DataFormat format = DataFormat(ValueType.f64, SeriesKind.held, unit);
        Constraint constraint;
        double number;
        if (config.number(HAKey.min_value, number))
        {
            constraint.min = Scalar.of(number * pre_scale);
            constraint.has |= Constraint.Has.min;
        }
        if (config.number(HAKey.max_value, number))
        {
            constraint.max = Scalar.of(number * pre_scale);
            constraint.has |= Constraint.Has.max;
        }
        if (config.number(HAKey.step, number))
        {
            constraint.step = Scalar.of(number * pre_scale);
            constraint.has |= Constraint.Has.step;
        }
        if (constraint.has)
            format.constraint = register_constraint(constraint);
        return register_format(format);
    }

    static const(VoidEnumInfo)* synth_select_enum(ref HAConfig config, const(char)[] enum_name)
    {
        Array!(const(char)[]) keys;
        Array!ushort values;
        const(char)[] list = config.container(HAKey.options, JsonEvent.begin_array);
        size_t escaped;
        for (JsonWalk options = JsonWalk(list); options.next_item(); )
            escaped += options.reader.escaped ? options.reader.text.length : 0;
        Array!char decoded = Array!char(Reserve, escaped);
        for (JsonWalk options = JsonWalk(list); options.next_item(); )
        {
            const(char)[] key = options.reader.event == JsonEvent.text ? decode(options.reader.text, decoded) : null;
            if (key.empty || keys.length == ubyte.max)
                return null;
            foreach (prior; keys)
                if (prior == key)
                    return null;
            ushort value = fnv1!(ushort, true)(cast(const(ubyte)[])key);
            foreach (prior; values)
                if (prior == value)
                    return null;
            keys ~= key;
            values ~= value;
        }
        if (keys.empty)
            return null;

        VoidEnumInfo* created = make_enum_info(enum_name, keys[], values[]);
        return register_enum_info(enum_name, created);
    }

    static bool select_option(const(VoidEnumInfo)* info, ref const Variant value, out const(char)[] option)
    {
        if (value.isString)
        {
            option = value.asString();
            return info.contains(option);
        }
        if (!value.is_enum)
            return false;
        option = info.key_for_raw(value.asLong);
        return option.ptr !is null;
    }

    static void mount_status_alias(ref DeviceBuilder builder, Device device, ref Element source, const(char)[] source_id)
    {
        const(char)[] target_path = status_alias_path(source_id);
        if (target_path.empty)
            return;

        Element* target = device.find_element(target_path);
        bool created = target is null;
        if (created)
            target = builder.element(target_path, source.format);
        else
        {
            bool ours;
            foreach (ref computation; device.computations)
            {
                if (computation.kind == ComputationKind.alias_ && computation.target == target)
                {
                    ours = true;
                    break;
                }
            }
            if (!ours)
                return;
        }

        Component status = device.find_component("status");
        if (status && status.template_.empty)
            status.template_ = StringLit!"DeviceStatus";
        Component network = device.find_component("status.network");
        if (network && network.template_.empty)
            network.template_ = StringLit!"Network";
        Component wifi = device.find_component("status.network.wifi");
        if (wifi && wifi.template_.empty)
            wifi.template_ = StringLit!"Wifi";

        target.name = source.name;
        target.desc = source.desc;
        target.display_unit = source.display_unit;
        target.access = source.access;
        target.sampling_mode = SamplingMode.dependent;
        if (!created)
            return;

        Computation computation;
        computation.kind = ComputationKind.alias_;
        computation.device = device;
        computation.target = target;
        computation.link = g_app.create_link(target, null, &source, null, true);
        computation.bound = true;
        device.computations ~= computation;
    }

    static const(char)[] status_alias_path(const(char)[] source_id) pure
    {
        switch (source_id)
        {
            case "uptime":
            case "up_time":
            case "espuptime":
            case "esp_uptime":
                return "status.up_time";

            case "esptemp":
            case "esp_temp":
                return "status.temp";

            case "connected":
                return "status.connected";

            case "ssid":
            case "wifissid":
            case "wifi_ssid":
                return "status.network.wifi.ssid";

            case "bssid":
            case "wifibssid":
            case "wifi_bssid":
                return "status.network.wifi.bssid";

            case "rssi":
            case "wifirssi":
            case "wifi_rssi":
                return "status.network.wifi.rssi";

            case "wifistatus":
            case "wifi_status":
                return "status.network.wifi.status";

            case "wificonnected":
            case "wifi_connected":
                return "status.network.wifi.connected";

            case "wifichannel":
            case "wifi_channel":
                return "status.network.wifi.channel";

            case "wifimac":
            case "wifi_mac":
            case "wifimacaddress":
            case "wifi_mac_address":
                return "status.network.wifi.mac_address";

            case "wifiip":
            case "wifi_ip":
            case "wifiipaddress":
            case "wifi_ip_address":
                return "status.network.wifi.ip_address";

            default:
                return null;
        }
    }
}

private:

enum HAKey : ubyte
{
    availability,
    availability_mode,
    availability_template,
    availability_topic,
    base_topic,
    command_template,
    command_topic,
    components,
    connections,
    device,
    device_class,
    hw_version,
    identifiers,
    manufacturer,
    max_value,
    min_value,
    model,
    model_id,
    name,
    object_id,
    options,
    payload_available,
    payload_not_available,
    payload_off,
    payload_on,
    platform,
    serial_number,
    state_class,
    state_off,
    state_on,
    state_topic,
    step,
    sw_version,
    topic,
    unique_id,
    unit_of_measurement,
    value_template,
}

ulong key_mask(const(HAKey)[] keys...) pure
{
    ulong mask;
    foreach (key; keys)
        mask |= ulong(1) << key;
    return mask;
}

// the strings each kind of object uses; a bad escape in any other can't refuse it
enum ulong bundle_texts = key_mask(HAKey.availability_mode, HAKey.availability_template, HAKey.availability_topic, HAKey.base_topic,
                                   HAKey.payload_available, HAKey.payload_not_available);
enum ulong entity_texts = bundle_texts |
                          key_mask(HAKey.command_template, HAKey.command_topic, HAKey.device_class, HAKey.name, HAKey.object_id,
                                   HAKey.payload_off, HAKey.payload_on, HAKey.state_class, HAKey.state_off, HAKey.state_on,
                                   HAKey.state_topic, HAKey.unique_id, HAKey.unit_of_measurement, HAKey.value_template);
enum ulong component_texts = entity_texts | key_mask(HAKey.platform);
enum ulong device_texts = key_mask(HAKey.hw_version, HAKey.identifiers, HAKey.manufacturer, HAKey.model, HAKey.model_id, HAKey.name,
                                   HAKey.serial_number, HAKey.sw_version);
enum ulong availability_entry_texts = key_mask(HAKey.payload_available, HAKey.payload_not_available, HAKey.topic, HAKey.value_template);

// each HAKey in order: its full key, then its abbreviation
enum string ha_keys =
    "availability,avty," ~
    "availability_mode,avty_mode," ~
    "availability_template,avty_tpl," ~
    "availability_topic,avty_t," ~
    "~,," ~
    "command_template,cmd_tpl," ~
    "command_topic,cmd_t," ~
    "components,cmps," ~
    "connections,cns," ~
    "device,dev," ~
    "device_class,dev_cla," ~
    "hw_version,hw," ~
    "identifiers,ids," ~
    "manufacturer,mf," ~
    "max,," ~
    "min,," ~
    "model,mdl," ~
    "model_id,mdl_id," ~
    "name,," ~
    "object_id,obj_id," ~
    "options,ops," ~
    "payload_available,pl_avail," ~
    "payload_not_available,pl_not_avail," ~
    "payload_off,pl_off," ~
    "payload_on,pl_on," ~
    "platform,p," ~
    "serial_number,sn," ~
    "state_class,stat_cla," ~
    "state_off,stat_off," ~
    "state_on,stat_on," ~
    "state_topic,stat_t," ~
    "step,," ~
    "sw_version,sw," ~
    "topic,t," ~
    "unique_id,uniq_id," ~
    "unit_of_measurement,unit_of_meas," ~
    "value_template,val_tpl,";

// a string, a scalar's token, or a container from its opening bracket to the end of the document
struct JsonValue
{
nothrow @nogc:

    this(const(char)[] text, JsonEvent type) pure
    {
        _ptr = text.ptr;
        _length = cast(uint)text.length;
        _type = type;
    }

    const(char)[] text() const pure
        => _ptr[0 .. _length];
    JsonEvent type() const pure
        => cast(JsonEvent)_type;

private:
    const(char)* _ptr;
    uint _length : 28;      // the longest MQTT packet
    uint _type : 4;
}

struct JsonWalk
{
nothrow @nogc:

    JsonReader reader;
    const(char)[] fault;    // the member whose escape was malformed

    this(const(char)[] document)
    {
        _document = document;
        reader = JsonReader(document);
        reader.next();
    }

    bool next_item()
    {
        while (reader.depth > 1 && reader.event != JsonEvent.error)
            reader.next();
        switch (reader.next())
        {
            case JsonEvent.end_object, JsonEvent.end_array, JsonEvent.eof, JsonEvent.error:
                return false;
            default:
                return true;
        }
    }

    bool read_members(const(char)[] names, JsonValue[] values)
    {
        if (reader.event != JsonEvent.begin_object)
            return false;
        ulong full_keys;
        Array!char key_text;
        while (reader.next() == JsonEvent.key)
        {
            const(char)[] rest = _document[reader.text.ptr + reader.text.length + 1 - _document.ptr .. $].trimFront;
            key_text.clear();
            const(char)[] key = decode(reader.text, key_text);
            reader.next();
            const(char)[] remaining = names;
            foreach (i, ref value; values)
            {
                bool full = remaining.split!',' == key;
                const(char)[] abbreviation = remaining.split!',';
                if (full ? (full_keys >> i) & 1 : value.type != JsonEvent.none || key.empty || key != abbreviation)
                    continue;
                full_keys |= ulong(full) << i;
                bool container = reader.event == JsonEvent.begin_object || reader.event == JsonEvent.begin_array;
                value = JsonValue(container ? rest[1 .. $] : reader.text, reader.event);
            }
            reader.skip();
        }
        return reader.event == JsonEvent.end_object;
    }

private:
    const(char)[] _document;
}

// null for a malformed escape; earlier results stay valid while storage has room reserved
const(char)[] decode(const(char)[] raw, ref Array!char storage)
{
    if (!raw.contains('\\'))
        return raw;
    size_t offset = storage.length;
    char[] buffer = storage.extend!false(raw.length);
    ptrdiff_t length = decode_json_string(raw, buffer);
    if (length < 0)
        return null;
    storage.resize(offset + length);
    return buffer[0 .. length];
}

struct HAConfig
{
nothrow @nogc:

    JsonValue[HAKey.max + 1] values;
    Array!char decoded;

    bool read(ref JsonWalk walk, ulong texts)
    {
        if (!walk.read_members(ha_keys, values))
            return false;
        size_t escaped;
        foreach (i, ref value; values)
        {
            if (value.type != JsonEvent.text || !value.text.contains('\\'))
                texts &= ~(ulong(1) << i);
            else if ((texts >> i) & 1)
                escaped += value.text.length;
        }
        decoded.reserve(escaped);
        const(char)[] names = ha_keys;
        foreach (i, ref value; values)
        {
            const(char)[] name = names.split!',';
            names.split!',';
            if (!((texts >> i) & 1))
                continue;
            const(char)[] text = decode(value.text, decoded);
            if (!text.ptr)
            {
                walk.fault = name;
                return false;
            }
            value = JsonValue(text, JsonEvent.text);
        }
        return true;
    }

    const(char)[] text(HAKey key) const pure
        => values[key].type == JsonEvent.text && !values[key].text.empty ? values[key].text : null;

    const(char)[] container(HAKey key, JsonEvent type) const pure
        => values[key].type == type ? values[key].text : null;

    bool number(HAKey key, out double result) const
    {
        if (values[key].type != JsonEvent.text && values[key].type != JsonEvent.number)
            return false;
        Array!char storage;
        const(char)[] text = decode(values[key].text, storage).trim();
        size_t taken;
        result = parse_float(text, &taken);
        return !text.empty && taken == text.length;
    }
}

struct TemplateVariables
{
nothrow @nogc:

    const(Variant)* value;
    const(char)[] json;

    Variant get(const(char)[] path)
    {
        const(char)[] name = path.split!'.';
        if (name == "value" && path.empty)
            return Variant(*value);
        if (name != "value_json")
            return Variant();

        const(char)[] document = json;
        while (!path.empty)
        {
            name = path.split!'.';
            JsonValue[1] member;
            JsonWalk walk = JsonWalk(document);
            if (!walk.read_members(name, member[]))
                return Variant();
            if (member[0].type == JsonEvent.text)
            {
                Array!char decoded;
                return path.empty ? Variant(decode(member[0].text, decoded)) : Variant();
            }
            document = member[0].text;
        }
        return parse_json(document);
    }
}

String safe_id(const(char)[] value)
{
    MutableString!0 result;
    bool separator;
    foreach (char c; value)
    {
        if (c.is_alpha || c.is_numeric || c == '_')
        {
            if (separator && !result.empty && result[$ - 1] != '_')
                result ~= '_';
            separator = false;
            result ~= c.is_alpha ? cast(char)(c | 0x20) : c;
        }
        else
            separator = true;
    }
    while (!result.empty && result[$ - 1] == '_')
        result.erase(-1, 1);
    if (result.empty)
        result ~= "entity";
    return result[].make_string();
}

version (unittest)
{
    struct DiscoveryTestSink
    {
        String topic;
        String payload;

        void publish(const(char)[] topic_value, const(ubyte)[] payload_value, MonoTime) nothrow @nogc
        {
            topic = topic_value.make_string();
            payload = (cast(const(char)[])payload_value).make_string();
        }
    }
}

unittest
{
    HADiscoveryTopic topic;
    assert(parse_ha_discovery_topic("homeassistant", "homeassistant/sensor/node/power/config", topic));
    assert(topic.domain == "sensor" && topic.node_id == "node" && topic.object_id == "power" && !topic.bundled);
    assert(parse_ha_discovery_topic("homeassistant", "homeassistant/device/meter/config", topic));
    assert(topic.bundled && topic.object_id == "meter");
    assert(!parse_ha_discovery_topic("homeassistant", "homeassistant/sensor/power/state", topic));
    assert(HADiscovery.status_alias_path("espuptime") == "status.up_time");
    assert(HADiscovery.status_alias_path("esptemp") == "status.temp");
    assert(HADiscovery.status_alias_path("wifissid") == "status.network.wifi.ssid");
    assert(HADiscovery.status_alias_path("wifibssid") == "status.network.wifi.bssid");
    assert(HADiscovery.status_alias_path("wifirssi") == "status.network.wifi.rssi");
    assert(HADiscovery.status_alias_path("unrecognised").empty);
}

unittest
{
    enum string padding = () { char[2000] spaces = ' '; return spaces.idup; }();
    HAConfig config;
    JsonWalk walk = JsonWalk(`{"name":"a\nb","uniq_id":"\u0063d","stat_t":"loses\t","state_topic":"plain","unread":"\t\t\t"` ~ padding ~ `}`);
    assert(config.read(walk, entity_texts));
    assert(config.text(HAKey.name) == "a\nb" && config.text(HAKey.unique_id) == "cd" && config.text(HAKey.state_topic) == "plain");
    assert(config.decoded.length == 5);

    JsonWalk bad_walk = JsonWalk(`{"dev_cla":"x","mf":"\q"}`);
    HAConfig bad;
    assert(bad.read(bad_walk, entity_texts) && !bad_walk.fault);
    bad_walk = JsonWalk(`{"dev_cla":"x","mf":"\q"}`);
    assert(!bad.read(bad_walk, device_texts) && bad_walk.fault == "manufacturer");

    Variant value;
    TemplateVariables variables = TemplateVariables(&value, `{"a":{"b\u0063":"a decoded string too long to embed\n"}}`);
    Variant kept = variables.get("value_json.a.bc");
    Variant other = variables.get("value_json.a");
    assert(kept.asString == "a decoded string too long to embed\n" && other.isObject);
}

version (unittest)
public void test_ha_discovery(Application app)
{
    String translated_source;
    Expression* translated_expression;
    assert(compile_jinja_template("{{ value | int / 10 if value | is_number else none }}", translated_source, translated_expression));
    scope(exit) translated_expression.free_expression();
    assert(translated_source[] == "$select($is_number($value), $to_int($value) / 10, null)");
    Map!(String, Variant) template_locals;
    String template_value_key = StringLit!"value";
    template_locals[template_value_key] = Variant("250");
    EvalContext template_context;
    template_context.locals = &template_locals;
    Variant translated_value = translated_expression.evaluate(template_context);
    assert(translated_value.isNumber && translated_value.asDouble == 25);

    String chained_source;
    Expression* chained_expression;
    assert(compile_jinja_template("{{ value | float(0) | round(1) }}", chained_source, chained_expression));
    template_locals[template_value_key] = Variant("21.25");
    Variant chained_value = chained_expression.evaluate(template_context);
    assert(chained_value.isNumber && chained_value.asDouble == 21.2);
    chained_expression.free_expression();

    assert(compile_jinja_template("{{ value | float(0) | round(0, 'half') }}", chained_source, chained_expression));
    template_locals[template_value_key] = Variant("21.3");
    chained_value = chained_expression.evaluate(template_context);
    assert(chained_value.isNumber && chained_value.asDouble == 21.5);
    chained_expression.free_expression();

    DiscoveryTestSink sink;
    HADiscovery discovery;
    const(char)[][2] prefixes = [ "homeassistant", "alternate" ];
    discovery.configure(prefixes[], &sink.publish);

    static immutable string sensor_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter","mf":"Acme","mdl":"M1"},` ~
        `"name":"Power","uniq_id":"meter_power","stat_t":"meter/state",` ~
        `"unit_of_meas":"W","val_tpl":"{{ value_json.power }}"}`;
    static immutable string frequency_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter","mf":"Acme","mdl":"M1"},` ~
        `"name":"Frequency","obj_id":"meter_01_frequency","uniq_id":"meter_frequency","stat_t":"meter/state",` ~
        `"unit_of_meas":"Hz","val_tpl":"{{ value_json.frequency }}"}`;
    assert(discovery.handle_publish("homeassistant/sensor/meter/power/config", cast(const(ubyte)[])sensor_config, getTime()));
    assert(discovery.entity_count == 1);
    assert(discovery.handle_publish("alternate/sensor/meter/frequency/config", cast(const(ubyte)[])frequency_config, getTime()));
    assert(discovery.entity_count == 2);

    static immutable string current_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter"},"name":"Current",` ~
        `"obj_id":"meter_01_current","uniq_id":"meter_current","stat_t":"meter/current",` ~
        `"cmd_t":"meter/current/set","unit_of_meas":"A","min":"0","max":"25",` ~
        `"mode":"slider","val_tpl":"{{ value | int / 10 if value | is_number else none }}",` ~
        `"cmd_tpl":"{{ value | int * 10 }}"}`;
    assert(discovery.handle_publish("homeassistant/number/meter/current/config", cast(const(ubyte)[])current_config, getTime()));
    assert(discovery.entity_count == 3);

    static immutable string colliding_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter"},"name":"Power Switch",` ~
        `"uniq_id":"meter_power_switch","stat_t":"meter/power-switch",` ~
        `"cmd_t":"meter/power-switch/set"}`;
    assert(discovery.handle_publish("homeassistant/switch/meter/power/config", cast(const(ubyte)[])colliding_config, getTime()));
    assert(discovery.entity_count == 4);

    static immutable string mode_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter"},"name":"Mode",` ~
        `"uniq_id":"meter_mode","stat_t":"meter/mode","cmd_t":"meter/mode/set",` ~
        `"ops":["Normal","Eco","Boost"]}`;
    assert(discovery.handle_publish("homeassistant/select/meter/mode/config", cast(const(ubyte)[])mode_config, getTime()));
    assert(discovery.entity_count == 5);

    static immutable string wifi_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter"},"name":"WiFi SSID",` ~
        `"obj_id":"meter_01_wifi_ssid","uniq_id":"meter_wifi_ssid",` ~
        `"stat_t":"meter/wifi/ssid"}`;
    assert(discovery.handle_publish("homeassistant/sensor/meter/wifi_ssid/config", cast(const(ubyte)[])wifi_config, getTime()));
    assert(discovery.entity_count == 6);

    Device* device_slot = "meter_01" in app.devices;
    assert(device_slot && (*device_slot).name[] == "Main Meter");
    Device device = *device_slot;
    Element* manufacturer = device.find_element("info.manufacturer_name");
    assert(manufacturer && manufacturer.value.asString == "Acme");
    Element* power = device.find_element("ha.power");
    assert(power && power.name[] == "Power" && power.display_unit[] == "W");
    assert(!power.has_value && power.record_count == 0);
    assert(device.find_element("ha.power2"));
    assert(device.find_element("ha.frequency"));
    Element* wifi_ssid = device.find_element("status.network.wifi.ssid");
    assert(wifi_ssid && wifi_ssid.sampling_mode == SamplingMode.dependent);
    assert(device.find_component("status").template_[] == "DeviceStatus");
    assert(device.find_component("status.network").template_[] == "Network");
    assert(device.find_component("status.network.wifi").template_[] == "Wifi");
    discovery.handle_publish("meter/wifi/ssid", cast(const(ubyte)[])"Test Network", getTime());
    assert(wifi_ssid.value.isString && wifi_ssid.value.asString == "Test Network");
    assert(!device.find_element("ha.meter_01_frequency"));
    assert(device.find_component("ha.sensor") is null);
    discovery.handle_publish("meter/current", cast(const(ubyte)[])"250", getTime());
    Element* current = device.find_element("ha.current");
    assert(current && current.value.isQuantity &&
           current.normalised_value > 24.99 && current.normalised_value < 25.01);
    assert(current.access == Access.read_write && current.data_format.constraint);
    assert((current.data_format.constraint.has & Constraint.Has.min) &&
           current.data_format.constraint.min.f64_ == 0);
    assert((current.data_format.constraint.has & Constraint.Has.max) &&
           current.data_format.constraint.max.f64_ == 25);
    discovery.handle_publish("meter/current", cast(const(ubyte)[])"not-a-number", getTime());
    assert(current.normalised_value > 24.99 && current.normalised_value < 25.01);
    current.value(20.0);
    assert(sink.topic[] == "meter/current/set" && sink.payload[] == "200");

    Element* mode = device.find_element("ha.mode");
    assert(mode && mode.access == Access.read_write);
    assert(mode.data_format.desc == DataFormat.Desc.enum_);
    const(VoidEnumInfo)* mode_info = mode.data_format.enum_info;
    assert(mode_info && mode_info.count == 3);
    discovery.handle_publish("meter/mode", cast(const(ubyte)[])"Eco", getTime());
    long eco_value = mode_info.value_for("Eco").asLong;
    assert(mode.value.is_enum && mode.value.get_enum_info() is mode_info &&
           mode.value.asLong == eco_value);
    discovery.handle_publish("meter/mode", cast(const(ubyte)[])"Invalid", getTime());
    assert(mode.value.is_enum && mode.value.asLong == eco_value);
    mode.value(mode_info.value_for("Boost"));
    assert(sink.topic[] == "meter/mode/set" && sink.payload[] == "Boost");

    static immutable string updated_mode_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter"},"name":"Mode",` ~
        `"uniq_id":"meter_mode","stat_t":"meter/mode","cmd_t":"meter/mode/set",` ~
        `"options":["Boost","Eco","Normal","Away"]}`;
    assert(discovery.handle_publish("homeassistant/select/meter/mode/config", cast(const(ubyte)[])updated_mode_config, getTime()));
    assert(discovery.entity_count == 6);
    const(VoidEnumInfo)* updated_mode_info = mode.data_format.enum_info;
    assert(updated_mode_info && updated_mode_info.count == 4);
    assert(updated_mode_info.value_for("Eco").asLong == eco_value);
    assert(!mode.has_value);    // a new format discards the value; the next state restores it
    discovery.handle_publish("meter/mode", cast(const(ubyte)[])"Eco", getTime());
    assert(mode.value.is_enum && mode.value.get_enum_info() is updated_mode_info && mode.value.asLong == eco_value);

    static immutable string bundled_config =
        `{"dev":{"ids":["meter-01"],"name":"Main Meter"},"o":{"name":"meter-fw"},"cmps":{` ~
        `"voltage":{"p":"sensor","name":"Voltage","stat_t":"meter/state",` ~
        `"unit_of_meas":"V","val_tpl":"{{ value_json.voltage }}"},` ~
        `"relay":{"p":"switch","name":"Relay","stat_t":"meter/relay",` ~
        `"cmd_t":"meter/relay/set"}}}`;
    assert(discovery.handle_publish("homeassistant/device/meter/config", cast(const(ubyte)[])bundled_config, getTime()));
    assert(discovery.entity_count == 8);

    static immutable string meter_state = `{"power":123.5,"voltage":231.2}`;
    discovery.handle_publish("meter/state", cast(const(ubyte)[])meter_state, getTime());
    Element* voltage = device.find_element("ha.voltage");
    assert(power.value.isQuantity && power.normalised_value > 123.49 && power.normalised_value < 123.51);
    assert(voltage && voltage.value.isQuantity && voltage.normalised_value > 231.19 && voltage.normalised_value < 231.21);

    Element* relay = device.find_element("ha.relay");
    assert(relay && relay.access == Access.read_write && !relay.has_value);
    assert(relay.record_update == SysTime());
    discovery.handle_publish("meter/relay", cast(const(ubyte)[])"OFF", getTime());
    assert(relay.value.isBool && !relay.value.asBool);
    relay.value(true);
    assert(sink.topic[] == "meter/relay/set" && sink.payload[] == "ON");

    assert(device.online_status == OnlineStatus.unknown);
    static immutable string link_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter"},"name":"Link","uniq_id":"meter_link","stat_t":"meter/link",` ~
        `"avty_t":"meter/status","pl_avail":"up","pl_not_avail":"down"}`;
    assert(discovery.handle_publish("homeassistant/sensor/meter/link/config", cast(const(ubyte)[])link_config, getTime()));
    assert(device.online_status == OnlineStatus.unknown);
    discovery.handle_publish("meter/status", cast(const(ubyte)[])"up", getTime());
    assert(device.online_status == OnlineStatus.online);
    discovery.handle_publish("meter/status", cast(const(ubyte)[])"down", getTime());
    assert(device.online_status == OnlineStatus.offline);

    static immutable string radio_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter"},"name":"Radio","uniq_id":"meter_radio","stat_t":"meter/radio",` ~
        `"avty_mode":"all","avty":[{"t":"meter/status","pl_avail":"up","pl_not_avail":"down"},` ~
        `{"t":"meter/lwt","val_tpl":"{{ value_json.state }}"}]}`;
    assert(discovery.handle_publish("homeassistant/sensor/meter/radio/config", cast(const(ubyte)[])radio_config, getTime()));
    discovery.handle_publish("meter/lwt", cast(const(ubyte)[])`{"state":"online"}`, getTime());
    assert(device.online_status == OnlineStatus.offline);
    discovery.handle_publish("meter/status", cast(const(ubyte)[])"up", getTime());
    assert(device.online_status == OnlineStatus.online);
    discovery.handle_publish("meter/lwt", cast(const(ubyte)[])`{"state":"offline"}`, getTime());
    assert(device.online_status == OnlineStatus.online);
    assert(discovery.handle_publish("homeassistant/sensor/meter/link/config", cast(const(ubyte)[])"", getTime()));
    assert(device.online_status == OnlineStatus.offline);
    discovery.handle_publish("meter/lwt", cast(const(ubyte)[])`{"state":"online"}`, getTime());
    assert(device.online_status == OnlineStatus.online);
    assert(discovery.handle_publish("homeassistant/sensor/meter/radio/config", cast(const(ubyte)[])"", getTime()));
    assert(device.online_status == OnlineStatus.offline);

    assert(discovery.handle_publish("homeassistant/sensor/meter/link/config", cast(const(ubyte)[])link_config, getTime()));
    discovery.handle_state_publish("meter/status", cast(const(ubyte)[])"down", getTime(), true);
    assert(device.online_status == OnlineStatus.offline);
    discovery.handle_publish("meter/status", cast(const(ubyte)[])"up", getTime());
    assert(device.online_status == OnlineStatus.online);
    discovery.handle_state_publish("meter/status", cast(const(ubyte)[])"down", getTime(), true);
    assert(device.online_status == OnlineStatus.online);
    discovery.suspend();
    assert(device.online_status == OnlineStatus.offline);
    discovery.resume(&sink.publish);
    assert(device.online_status == OnlineStatus.offline);
    discovery.handle_state_publish("meter/status", cast(const(ubyte)[])"up", getTime(), true);
    assert(device.online_status == OnlineStatus.online);
    assert(discovery.handle_publish("homeassistant/sensor/meter/link/config", cast(const(ubyte)[])"", getTime()));

    static immutable string latest_config =
        `{"dev":{"ids":"meter-01","name":"Main Meter"},"name":"Latest","uniq_id":"meter_latest","stat_t":"meter/latest",` ~
        `"avty":[{"t":"meter/status","pl_avail":"up","pl_not_avail":"down"},{"t":"meter/lwt"}]}`;
    assert(discovery.handle_publish("homeassistant/sensor/meter/latest/config", cast(const(ubyte)[])latest_config, getTime()));
    discovery.handle_state_publish("meter/status", cast(const(ubyte)[])"up", getTime(), true);
    assert(device.online_status == OnlineStatus.online);
    discovery.handle_state_publish("meter/lwt", cast(const(ubyte)[])"offline", getTime(), true);
    assert(device.online_status == OnlineStatus.offline);
    discovery.handle_publish("meter/status", cast(const(ubyte)[])"up", getTime());
    assert(device.online_status == OnlineStatus.online);
    discovery.handle_state_publish("meter/lwt", cast(const(ubyte)[])"offline", getTime(), true);
    assert(device.online_status == OnlineStatus.online);
    discovery.handle_publish("meter/lwt", cast(const(ubyte)[])"offline", getTime());
    assert(device.online_status == OnlineStatus.offline);
    assert(discovery.handle_publish("homeassistant/sensor/meter/latest/config", cast(const(ubyte)[])"", getTime()));

    static immutable string late_base_config =
        `{"extra":{"~":"wrong","stat_t":"wrong","deep":[{"name":"wrong"},[1,{"dev":null}]]},` ~
        `"stat_t":"~/state","cmd_t":"set/~","name":"L\u00e4te","uniq_id":"late","obj_id":"late","unit_of_meas":"A",` ~
        `"val_tpl":"{{ value_json.out.level }}","cmd_tpl":"{{ value | int | default(\"none\") }}","min":-1.5,"max":2e1,"step":"0.5",` ~
        `"availability":{"future":{"t":"wrong"},"t":"late/lwt"},` ~
        `"device":{"cns":[["mac"],["mac","aa:bb"]],"via":{"ids":"wrong"},"name":"abbreviated"},"\u007e":"late"}`;
    assert(discovery.handle_publish("homeassistant/number/late/config", cast(const(ubyte)[])late_base_config, getTime()));
    Device* late_slot = "aa_bb" in app.devices;
    assert(late_slot && (*late_slot).name[] == "abbreviated");
    Element* late = (*late_slot).find_element("ha.late");
    assert(late && late.name[] == "L\xC3\xA4te" && late.access == Access.read_write);
    assert(late.data_format.constraint.min.f64_ == -1.5 && late.data_format.constraint.max.f64_ == 20 &&
           late.data_format.constraint.step.f64_ == 0.5);
    discovery.handle_publish("late/state", cast(const(ubyte)[])`{"in":{"level":1},"out":{"other":[2],"l\u0065vel":7}}`, getTime());
    assert(late.normalised_value > 6.99 && late.normalised_value < 7.01);
    discovery.handle_publish("late/state", cast(const(ubyte)[])`{"out":{"level":9}`, getTime());
    assert(late.normalised_value > 6.99 && late.normalised_value < 7.01);
    late.value(3.0);
    assert(sink.topic[] == "set/late" && sink.payload[] == "3");
    discovery.handle_publish("late/lwt", cast(const(ubyte)[])"online", getTime());
    assert((*late_slot).online_status == OnlineStatus.online);

    static immutable string shared_base_config =
        `{"cmps":{"one":{"p":"sensor","stat_t":"~/one","state_topic":"one/~"},"none":null,"two":{"p":"sensor","stat_t":"~/two","~":"own"}},` ~
        `"dev":{"ids":[7,"","shared"]},"avty_t":"~/lwt","~":"shared"}`;
    assert(discovery.handle_publish("homeassistant/device/shared/config", cast(const(ubyte)[])shared_base_config, getTime()));
    Device* shared_slot = "shared" in app.devices;
    assert(shared_slot);
    discovery.handle_publish("one/shared", cast(const(ubyte)[])"first", getTime());
    discovery.handle_publish("own/two", cast(const(ubyte)[])"second", getTime());
    assert((*shared_slot).find_element("ha.one").value.asString == "first");
    assert((*shared_slot).find_element("ha.two").value.asString == "second");
    discovery.handle_publish("shared/lwt", cast(const(ubyte)[])"online", getTime());
    assert((*shared_slot).online_status == OnlineStatus.online);

    static immutable string[6] bad_configs = [
        `[]`,
        `{"stat_t":"bad"`,
        `{"stat_t":"bad","x":[1,]}`,
        `{"stat_t":"\q"}`,
        `{"stat_t":"bad","dev":{"mf":"\q","ids":"bad"}}`,
        `{"stat_t":"bad","dev":{"ids":"bad","mf":"\q"}}`,
    ];
    size_t accepted_count = discovery.entity_count;
    foreach (bad; bad_configs)
        discovery.handle_publish("homeassistant/sensor/bad/config", cast(const(ubyte)[])bad, getTime());
    assert(discovery.entity_count == accepted_count);

    static immutable string[2] losing_escape_configs = [
        `{"dev":{"ids":"loser"},"stat_t":"bad\q","state_topic":"good/state"}`,
        `{"dev":{"ids":"loser"},"state_topic":"good/state","stat_t":"bad\q"}`,
    ];
    static immutable string[2] losing_escape_states = [ "first", "second" ];
    foreach (i, config; losing_escape_configs)
    {
        assert(discovery.handle_publish("homeassistant/sensor/loser/config", cast(const(ubyte)[])config, getTime()));
        discovery.handle_publish("good/state", cast(const(ubyte)[])losing_escape_states[i], getTime());
        Device* loser = "loser" in app.devices;
        assert(loser && (*loser).find_element("ha.loser").value.asString == losing_escape_states[i]);
    }

    static immutable string unused_escape_config =
        `{"dev":{"ids":"unused","uniq_id":"\q"},"stat_t":"lab/state","topic":"unused\q","p":"\q","unit_of_meas":"W","max":"\q","min":"\u0031"}`;
    assert(discovery.handle_publish("homeassistant/sensor/lab/config", cast(const(ubyte)[])unused_escape_config, getTime()));
    discovery.handle_publish("lab/state", cast(const(ubyte)[])"5", getTime());
    Device* unused = "unused" in app.devices;
    assert(unused);
    Element* lab = (*unused).find_element("ha.lab");
    assert(lab.normalised_value > 4.99 && lab.normalised_value < 5.01);
    assert(lab.data_format.constraint.has == Constraint.Has.min && lab.data_format.constraint.min.f64_ == 1);

    static immutable string partial_config =
        `{"dev":{"ids":"partial"},"cmps":{"bad":{"p":"sensor","stat_t":"\q"},"good":{"p":"sensor","stat_t":"partial/state",` ~
        `"avty":[{"t":"\q"},{"t":"partial/lwt"}]}}}`;
    assert(discovery.handle_publish("homeassistant/device/partial/config", cast(const(ubyte)[])partial_config, getTime()));
    Device* partial = "partial" in app.devices;
    assert(partial && (*partial).find_element("ha.good") && !(*partial).find_element("ha.bad"));
    discovery.handle_publish("partial/state", cast(const(ubyte)[])"delivered", getTime());
    assert((*partial).find_element("ha.good").value.asString == "delivered");
    discovery.handle_publish("partial/lwt", cast(const(ubyte)[])"online", getTime());
    assert((*partial).online_status == OnlineStatus.online);

    DiscoveryTestSink second_sink;
    HADiscovery second_discovery;
    second_discovery.configure(prefixes[0 .. 1], &second_sink.publish);
    assert(second_discovery.handle_publish("homeassistant/sensor/meter/power/config", cast(const(ubyte)[])sensor_config, getTime()));
    Device* second_device_slot = "meter_012" in app.devices;
    assert(second_device_slot && *second_device_slot !is device);
    assert((*second_device_slot).find_element("ha.power"));

    second_discovery.suspend();
    discovery.suspend();
}
