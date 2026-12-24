module protocol.mqtt;

version (mqtt):

import urt.mem;
import urt.mem.reclaim;
import urt.meta.nullable;
import urt.string;

import manager;
import manager.collection;
import manager.config : ConfItem;
import manager.console;
import manager.plugin;
import manager.profile;
import manager.sample.spec : stream_le_context;

import protocol.mqtt.binding;
import protocol.mqtt.broker;
import protocol.mqtt.client;
import protocol.mqtt.codec;
import protocol.mqtt.topic : validate_topic_name;

nothrow @nogc:


struct MQTTModule
{
    mixin DeclareStaticModule!"protocol.mqtt";
    static __gshared MQTTModule module_state;
nothrow @nogc:

    void init()
    {
        register_profile_handlers(&this);

        g_app.register_enum!ProtocolLevel();

        g_app.console.register_collection!MQTTClient();
        g_app.console.register_collection!MQTTBinding();
        g_app.console.register_command!(client_publish, "publish")("/protocol/mqtt/client", &this);

        version (mqtt_broker)
        {
            g_app.console.register_collection!MQTTBroker();
            g_app.console.register_command!(retained, "retained")("/protocol/mqtt/broker", &this);
            static if (has_message_cache)
                g_app.console.register_command!(cache, "cache")("/protocol/mqtt/broker", &this);
            g_app.console.register_command!(read, "read")("/protocol/mqtt/broker", &this);
            g_app.console.register_command!(sessions, "sessions")("/protocol/mqtt/broker", &this);
            g_app.console.register_command!(subscriptions, "subscriptions")("/protocol/mqtt/broker", &this);
            g_app.console.register_command!(local_publish, "publish")("/protocol/mqtt/broker", &this);

            static if (has_message_cache)
            {
                bool registered = register_reclaimer(&reclaim_cache, 160, false);
                debug assert(registered, "MQTT cache reclaimer registration failed");
            }
        }
    }

    version (mqtt_broker)
    static if (has_message_cache)
    void deinit()
    {
        unregister_reclaimer(&reclaim_cache);
    }

    uint element_size(uint)
        => cast(uint)ElementDesc_MQTT.sizeof;

    void count_element(uint, ref const ConfItem item, ref ProfileSize size)
    {
        const(char)[] tail = item.value;
        size.add_string(tail.split!','.unQuote);
        foreach (ref sub; item.sub_items)
        {
            if (sub.name == "write")
            {
                tail = sub.value;
                size.add_string(tail.split!','.unQuote);
                break;
            }
        }
    }

    bool parse_element(uint, ref const ConfItem item, void[] slot, ref ProfileBuilder b)
    {
        ElementDesc_MQTT* mqtt = cast(ElementDesc_MQTT*)slot.ptr;
        *mqtt = ElementDesc_MQTT.init;

        const(char)[] tail = item.value;
        const(char)[] topic = tail.split!','.unQuote;
        const(char)[] type = tail.split!','.unQuote;
        const(char)[] following = tail.split!','.unQuote;
        mqtt.read_topic = b.add_string(topic);

        foreach (ref sub; item.sub_items)
        {
            if (sub.name != "write")
                continue;
            const(char)[] write_tail = sub.value;
            mqtt.write_topic = b.add_string(write_tail.split!','.unQuote);
            break;
        }

        const(char)[] value_type = type;
        const(char)[] access = value_type.split_access();
        switch (value_type)
        {
            case "num":      value_type = "f64"; break;
            case "enum":     value_type = "enum64"; break;
            case "bf":       value_type = "bf64"; break;
            case "macaddr":  value_type = "mac"; break;
            case "ipaddr":   value_type = "ipv4"; break;
            case "ip6addr":  value_type = "ipv6"; break;
            default: break;
        }

        ubyte ignored_span;
        if (!b.compile_value(value_type, following, stream_le_context, mqtt.desc, ignored_span))
            return false;

        bool following_access = following == "R" || following == "W" || following == "RW";
        if (!access.empty)
        {
            if (access == "RW")
                b.access(Access.read_write);
            else if (access == "W")
                b.access(Access.write);
            else
                b.access(Access.read);
        }
        else if (!following_access && mqtt.write_topic)
            b.access(mqtt.read_topic ? Access.read_write : Access.write);
        return true;
    }

    uint size_root(uint, ref const ConfItem item, ref ProfileSize size)
    {
        uint count;
        const(char)[] tail = item.value;
        while (!tail.empty)
        {
            const(char)[] subscription = tail.split!','.unQuote;
            if (subscription.empty)
                continue;
            size.add_string(subscription);
            ++count;
        }
        return cast(uint)((count + 1) * ushort.sizeof);
    }

    bool parse_root(uint, ref const ConfItem item, void[] slot, ref ProfileBuilder b)
    {
        ushort[] words = cast(ushort[])slot;
        words[0] = 0;
        const(char)[] tail = item.value;
        while (!tail.empty)
        {
            const(char)[] subscription = tail.split!','.unQuote;
            if (subscription.empty)
                continue;
            words[++words[0]] = b.add_string(subscription);
        }
        return true;
    }

    CommandState retained(Session session, Nullable!MQTTBroker broker, Nullable!String filter)
    {
        MQTTBroker b = resolve_broker(session, broker);
        if (!b)
            return null;

        return b.print_retained(session, filter ? filter.value[] : "#");
    }

    static if (has_message_cache)
    CommandState cache(Session session, Nullable!MQTTBroker broker, Nullable!String filter)
    {
        MQTTBroker b = resolve_broker(session, broker);
        if (!b)
            return null;

        return b.print_cache(session, filter ? filter.value[] : "#");
    }

    CommandState read(Session session, String topic, Nullable!MQTTBroker broker)
    {
        MQTTBroker b = resolve_broker(session, broker);
        if (!b)
            return null;

        static if (has_message_cache)
        {
            b.read_payload(session, topic[]);
            return null;
        }
        else
            return b.print_retained(session, topic[]);
    }

    CommandState sessions(Session session, Nullable!MQTTBroker broker)
    {
        MQTTBroker b = resolve_broker(session, broker);
        return b ? b.print_sessions(session) : null;
    }

    CommandState subscriptions(Session session, Nullable!MQTTBroker broker)
    {
        MQTTBroker b = resolve_broker(session, broker);
        return b ? b.print_subscriptions(session) : null;
    }

    void local_publish(Session session, String topic, String payload, Nullable!MQTTBroker broker, Nullable!bool retain, Nullable!String client_id)
    {
        MQTTBroker b = resolve_broker(session, broker);
        if (!b)
            return;
        if (!validate_topic_name(topic[]))
        {
            session.write_line("Invalid MQTT topic name");
            return;
        }

        bool retain_value = retain ? retain.value : false;
        const(char)[] publisher = client_id ? client_id.value[] : "console";
        b.publish(publisher, retain_value ? 0x01 : 0x00, topic[], cast(const(ubyte)[])(payload[]));
        session.write_line(retain_value ? "Published retained MQTT message" : "Published MQTT message");
    }

    void client_publish(Session session, String topic, String payload, Nullable!MQTTClient client, Nullable!bool retain)
    {
        MQTTClient c = resolve_client(session, client);
        if (!c)
            return;
        if (!c.running)
        {
            session.write_line("MQTT client is not running");
            return;
        }
        if (!validate_topic_name(topic[]))
        {
            session.write_line("Invalid MQTT topic name");
            return;
        }

        bool retain_value = retain ? retain.value : false;
        c.publish(topic[], cast(const(ubyte)[])(payload[]), 0, retain_value);
        session.write_line(retain_value ? "Published retained MQTT message via client" : "Published MQTT message via client");
    }

    void update()
    {
        version (mqtt_broker)
            Collection!MQTTBroker().update_all();
        Collection!MQTTClient().update_all();
    }

private:
    static if (has_message_cache)
    {
        ReclaimResult reclaim_cache(size_t bytes_needed)
        {
            foreach (broker; Collection!MQTTBroker().values)
            {
                bool reclaimed;
                ReclaimResult result = broker.reclaim_cache(bytes_needed, reclaimed);
                if (!reclaimed)
                    continue;
                if (result == ReclaimResult.more)
                    return result;
                foreach (remaining; Collection!MQTTBroker().values)
                    if (remaining.has_reclaimable_cache())
                        return ReclaimResult.more;
                return ReclaimResult.exhausted;
            }
            return ReclaimResult.exhausted;
        }
    }

    MQTTBroker resolve_broker(Session session, Nullable!MQTTBroker broker)
    {
        if (broker)
            return broker.value;

        MQTTBroker found;
        uint count;
        foreach (obj; Collection!MQTTBroker().values)
        {
            found = dyn_cast!MQTTBroker(obj);
            ++count;
            if (count > 1)
                break;
        }

        if (count == 0)
            session.write_line("No MQTT brokers exist");
        else if (count > 1)
            session.write_line("Multiple MQTT brokers exist; pass broker=<broker>");
        return count == 1 ? found : null;
    }

    MQTTClient resolve_client(Session session, Nullable!MQTTClient client)
    {
        if (client)
            return client.value;

        MQTTClient found;
        uint count;
        foreach (obj; Collection!MQTTClient().values)
        {
            found = dyn_cast!MQTTClient(obj);
            ++count;
            if (count > 1)
                break;
        }

        if (count == 0)
            session.write_line("No MQTT clients exist");
        else if (count > 1)
            session.write_line("Multiple MQTT clients exist; pass client=<client>");
        return count == 1 ? found : null;
    }
}

unittest
{
    import manager.sample : desc_by_index;
    import manager.series : ValueType;

    MQTTModule* module_ = alloc!MQTTModule();
    register_profile_handlers(module_);

    static immutable string conf =
        "parameters: device_id\n" ~
        "mqtt-subscribe: \"#\",,second/topic\n" ~
        "elements:\n" ~
        "\tmqtt: {device_id}/state/get, bool, RW\tdesc: state\n" ~
        "\t\twrite: {device_id}/state/set\n" ~
        "\tmqtt: {device_id}/wind, u16:0.01m/s\tdesc: wind\n" ~
        "\tmqtt: {device_id}/target, num/W, V\tdesc: target\n" ~
        "\t\twrite: {device_id}/target/set\n" ~
        "device-template:\n" ~
        "\tcomponent:\n" ~
        "\t\tid: status\n" ~
        "\t\telement-map: state, @state\n";

    Profile* profile = parse_profile(conf, "mqtt-test");
    assert(profile !is null && profile.find_element("state") == 0);

    DeviceTemplate* device = profile.get_model_template(null);
    assert(device !is null);
    auto components = device.components(*profile);
    assert(!components.empty);
    auto elements = components.front().elements(*profile);
    assert(!elements.empty);
    ref ElementTemplate element = elements.front();
    assert(element.access == manager.profile.Access.read_write);
    assert(element.get_element_desc(*profile).kind == mqtt_section_kind);

    ref const ElementDesc_MQTT mqtt = profile.get_section!ElementDesc_MQTT(mqtt_section_kind, 0);
    assert(mqtt.get_read_topic(*profile) == "{device_id}/state/get");
    assert(mqtt.get_write_topic(*profile) == "{device_id}/state/set");
    assert(desc_by_index(mqtt.desc).fmt.type == ValueType.bool_);

    import urt.si.unit : Metre, ScaledUnit, Second, Volt;

    ref const ElementDesc_MQTT wind = profile.get_section!ElementDesc_MQTT(mqtt_section_kind, 1);
    assert(desc_by_index(wind.desc).fmt.unit == ScaledUnit(Metre / Second, -2));
    assert(profile.element_desc(1).access == manager.profile.Access.read);

    ref const ElementDesc_MQTT target = profile.get_section!ElementDesc_MQTT(mqtt_section_kind, 2);
    auto fmt = desc_by_index(target.desc).fmt;
    assert(fmt.type == ValueType.f64 && fmt.unit == ScaledUnit(Volt));
    assert(profile.element_desc(2).access == manager.profile.Access.write);

    const(void)[] root = profile.get_root_section(mqtt_subscribe_kind);
    assert(root.length == ushort.sizeof * 3);
    const(ushort)[] words = (cast(const(ushort)*)root.ptr)[0 .. 3];
    assert(words[0] == 2);
    assert(profile.get_section_string(words[1]) == "#");
    assert(profile.get_section_string(words[2]) == "second/topic");
}

private:

void register_profile_handlers(MQTTModule* module_)
{
    if (!mqtt_section_kind)
        mqtt_section_kind = register_profile_section("mqtt", module_);
    if (!mqtt_subscribe_kind)
        mqtt_subscribe_kind = register_profile_root_section("mqtt-subscribe", module_);
}
