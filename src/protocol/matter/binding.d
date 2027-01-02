module protocol.matter.binding;

version (matter):

import urt.array;
import urt.mem;
import urt.mem.temp : tconcat;
import urt.meta : AliasSeq;
import urt.si.unit;
import urt.string;
import urt.time;
import urt.variant;

import manager : g_app;
import manager.base;
import manager.binding;
import manager.collection;
import manager.component;
import manager.device;
import manager.element;
import manager.series;

import protocol.matter.channel : IMOpcode, Message;
import protocol.matter.controller;
import protocol.matter.im;
import protocol.matter.tlv;

nothrow @nogc:


// Presents a node as a device: subscribes to all its attributes, and makes elements of the ones it knows.
final class MatterBinding : ProtocolBinding
{
    alias Properties = AliasSeq!(Prop!("node", node));
nothrow @nogc:

    ~this() {}

    enum type_name = "matter-binding";
    enum path = "/binding/matter";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!MatterBinding, id, flags);
    }

    // Properties...

    final inout(MatterNode) node() inout pure
        => _node.get;
    final void node(MatterNode value)
    {
        if (_node.get is value)
            return;
        detach_node();
        _node = value;
        mark_set!(typeof(this), "node")();
        restart();
    }

protected:

    override bool validate() const pure
        => _node.get !is null && !_device.empty;

    override CompletionStatus startup()
    {
        if (_stage != Stage.idle)
            return _stage == Stage.live ? CompletionStatus.complete : _stage == Stage.refused ? CompletionStatus.error : CompletionStatus.continue_;
        MatterNode n = _node.get;
        if (!n || !n.running)
            return CompletionStatus.continue_;
        if (!n.watch(&on_reply))
        {
            _fail_reason = "The node has another binding";
            return CompletionStatus.error;
        }
        n.subscribe(&node_state);
        _stage = Stage.types;

        DeviceBuilder builder = g_app.devices.open(_device[]);
        _bound_device = builder.device;
        builder.component("info", "DeviceInfo");

        // the types of the endpoints say what the attributes are for, so they come first
        ubyte[64] payload = void;
        Path types = Path(any_endpoint, Cluster.descriptor, 0);
        n.request(IMOpcode.read, payload[0 .. write_read(payload, types)], &on_types);
        return CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        detach_node();
        foreach (ref item; _items[])
        {
            if (known[item.known].access & Access.write)
                item.element.unsubscribe(&on_samples);
        }
        _items.clear();
        _endpoints.clear();
        return super.shutdown();
    }

private:
    enum max_endpoints = 256;

    enum Stage : ubyte
    {
        idle,
        types,
        subscribing,
        refused,
        live,
    }

    struct Endpoint
    {
        ushort id;
        Kind kind;
    }

    struct Item
    {
        Element* element;
        ushort endpoint;
        ubyte known;
    }

    ObjectRef!MatterNode _node;
    Stage _stage;
    Array!Endpoint _endpoints;
    Array!Item _items;

    void detach_node()
    {
        if (_stage == Stage.idle)
            return;
        _stage = Stage.idle;
        if (MatterNode n = _node.get)
        {
            n.unsubscribe(&node_state);
            n.forget(&on_types);
            n.forget(&on_written);
            n.unwatch(&on_reply);
        }
    }

    void node_state(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            set_device_online(false);
            restart();
        }
    }

    void on_types(const(Message)* message, bool done)
    {
        if (message && message.opcode == IMOpcode.report)
            read_report(message.payload, &on_type);
        MatterNode n = _node.get;
        if (!done || !message || !n || !n.running)
            return;
        if (message.opcode != IMOpcode.report)
            return refuse();
        Kind kind = Kind.other;
        foreach (ref e; _endpoints[])
        {
            if (kind == Kind.other)
                kind = e.kind;
        }
        DeviceBuilder builder = _bound_device.edit();
        if (!_bound_device.find_element("info.type"))
            builder.constant("info.type", kind == Kind.light ? StringLit!"light" : kind == Kind.contact ? StringLit!"contact-sensor" :
                                          kind == Kind.plug ? StringLit!"smart-switch" : StringLit!"matter-device");
        builder.commit();
        if (_stage != Stage.types || !n.running)
            return;
        _stage = Stage.subscribing;
        ubyte[64] payload = void;
        const Path all;
        n.request(IMOpcode.subscribe, payload[0 .. write_subscribe(payload, all, 0, 60)], &on_reply);
    }

    void on_type(ref const Path path, const(TLVReader)* value, ubyte)
    {
        if (!value)
            return;
        Endpoint* endpoint = find_endpoint(path.endpoint);
        if (!endpoint)
        {
            if (_endpoints.length == max_endpoints)
                return;
            endpoint = &_endpoints.pushBack(Endpoint(path.endpoint));
        }
        // a long list comes in parts, each with one item
        if (value.type == TLVType.structure)
            return add_type(*endpoint, value.bytes);
        TLVReader types = TLVReader(value.bytes);
        while (types.next())
            add_type(*endpoint, types.bytes);
    }

    void add_type(ref Endpoint endpoint, const(ubyte)[] encoded)
    {
        TLVReader type = TLVReader(encoded);
        if (!type.next() || type.tag != 0 || endpoint.kind != Kind.other)
            return;
        switch (type.value)
        {
            // lights, and outputs that dim
            case 0x0100, 0x0101, 0x010B, 0x010C, 0x010D, 0x0110:
                endpoint.kind = Kind.light;
                break;
            case 0x010A, 0x010F:
                endpoint.kind = Kind.plug;
                break;
            case 0x0015:
                endpoint.kind = Kind.contact;
                break;
            default:
                break;
        }
    }

    Endpoint* find_endpoint(ushort id)
    {
        foreach (ref e; _endpoints[])
        {
            if (e.id == id)
                return &e;
        }
        return null;
    }

    void on_reply(const(Message)* message, bool done)
    {
        // an earlier subscription may still report before we know the endpoints
        if (!message || _stage < Stage.subscribing)
            return;
        if (message.opcode == IMOpcode.report)
        {
            note_activity();
            read_report(message.payload, &on_value);
        }
        if (!done || _stage != Stage.subscribing)
            return;
        if (message.opcode != IMOpcode.subscribe_response)
            return refuse();
        _stage = Stage.live;
    }

    void refuse()
    {
        _stage = Stage.refused;
        _fail_reason = "The device refused to report";
        set_device_online(false);
    }

    void on_value(ref const Path path, const(TLVReader)* value, ubyte)
    {
        // whoever hears of the last value may have stopped us
        if (!value || !_bound_device)
            return;
        if (path.cluster == Cluster.basic_information && path.endpoint == 0)
            return on_information(path.id, *value);
        if (path.cluster == Cluster.electrical_power && path.id == 0)
            return on_power_mode(path.endpoint, value.value == 1);

        foreach (i, ref k; known)
        {
            if (k.cluster != path.cluster || k.attribute != path.id)
                continue;
            float number = void;
            if (Element* e = find_or_create(path.endpoint, cast(ubyte)i))
            {
                if (value.type == TLVType.null_)
                {
                    if (e.has_value)
                        e.invalidate(getSysTime(), &on_samples);
                    return;
                }
                if (k.form == Form.flag)
                    e.value((value.value & 1) != (k.scale < 0), getSysTime(), &on_samples);
                else if (to_number(k, *value, number))
                    write_number(e, number_format(k), number);
            }
            return;
        }
    }

    void on_information(uint attribute, ref const TLVReader value)
    {
        static immutable string[16] names = [1: "info.manufacturer_name", 3: "info.model_name", 5: "info.name",
                                             8: "info.hardware_version", 10: "info.software_version", 15: "info.serial_number"];
        if (attribute >= names.length || !names[attribute] || value.type != TLVType.text || !value.bytes.length)
            return;
        DeviceBuilder builder = _bound_device.edit();
        const text = cast(const(char)[])value.bytes;
        builder.constant(names[attribute], text.make_string());
        if (attribute == 3 && !builder.device.find_element("info.name"))
            builder.constant("info.name", text.make_string());
    }

    void on_power_mode(ushort endpoint, bool direct)
    {
        DeviceBuilder builder = _bound_device.edit();
        builder.component(component_name("meter", endpoint), "EnergyMeter");
        builder.constant(tconcat(component_name("meter", endpoint), ".type"), direct ? StringLit!"dc" : StringLit!"single-phase");
    }

    // The first endpoint after the root is usually the only one.
    static const(char)[] component_name(string name, ushort endpoint)
        => endpoint < 2 ? name : tconcat(name, endpoint);

    Element* find_or_create(ushort endpoint, ubyte index)
    {
        foreach (ref item; _items[])
        {
            if (item.endpoint == endpoint && item.known == index)
                return item.element;
        }

        ref const Known k = known[index];
        const Endpoint* known_endpoint = find_endpoint(endpoint);
        if (!known_endpoint)
            return null;
        const Kind kind = known_endpoint.kind;
        string component = k.component, template_ = k.template_, element = k.element;
        if (k.cluster == Cluster.on_off && kind != Kind.light)
            component = "switch", template_ = "Switch";
        else if (k.cluster == Cluster.level && kind != Kind.light)
            return null;            // of a fan, a pump or a speaker
        else if (k.cluster == Cluster.boolean_state && kind != Kind.contact)
            return null;            // leak, rain or frost, with the opposite sense

        DeviceBuilder builder = _bound_device.edit();
        Component c = builder.component(component_name(component, endpoint), template_);
        if (k.component == "meter" && !c.find_element("type"))
            builder.constant(tconcat(c.id, ".type"), StringLit!"single-phase");
        Element* e = bind_element(builder, c, element, k.form == Form.flag ? register_value_format!bool() : number_format(k), k.access);
        if (k.access & Access.write)
            e.subscribe(&on_samples);
        _items ~= Item(e, endpoint, index);
        return e;
    }

    void on_samples(ref const SampleUpdate update)
    {
        MatterNode n = _node.get;
        if (!update.value_ready || !n || !n.running)
            return;
        foreach (ref item; _items[])
        {
            if (item.element !is update.element)
                continue;
            ref const Known k = known[item.known];
            const double value = k.form == Form.flag ? update.value.as!bool : update.element.scaled_value(k.unit);
            ubyte[96] payload = void;
            IMOpcode opcode;
            const size_t length = write_change(payload, item.endpoint, k, value, opcode);
            if (length)
                return n.request(opcode, payload[0 .. length], &on_written);
            log.warning(item.element.id, " is out of range");
            return read_back(n);
        }
    }

    // The element already has the value that was asked for. If the device refuses it, get back the one that it has.
    void on_written(const(Message)* message, bool done)
    {
        if (!done || !message)
            return;
        Path path;
        const(ubyte)[] fields;
        const ubyte status = message.opcode == IMOpcode.status ? read_status(message.payload)
                           : read_response(message.payload, message.opcode == IMOpcode.invoke_response, path, fields);
        MatterNode n = _node.get;
        if (!status || !n || !n.running)
            return;
        log.warning("the device refused a change, with status ", status);
        read_back(n);
    }

    void read_back(MatterNode n)
    {
        ubyte[64] payload = void;
        const Path all;
        n.request(IMOpcode.read, payload[0 .. write_read(payload, all)], &on_reply);
    }

    void write_number(Element* e, FormatId format, float number)
    {
        if (e.format == format)
            e.write_record((cast(const(void)*)&number)[0 .. float.sizeof], getSysTime(), &on_samples);
        else
            e.value(box_record(&number, *format_info(format)), getSysTime(), &on_samples);
    }
}


private:

enum Kind : ubyte
{
    other,
    light,
    plug,
    contact,
}

enum Cluster : ushort
{
    on_off = 0x0006,
    level = 0x0008,
    descriptor = 0x001D,
    basic_information = 0x0028,
    power_source = 0x002F,
    boolean_state = 0x0045,
    electrical_power = 0x0090,
    electrical_energy = 0x0091,
    window_covering = 0x0102,
    thermostat = 0x0201,
    colour = 0x0300,
    illuminance = 0x0400,
    temperature = 0x0402,
    humidity = 0x0405,
    occupancy = 0x0406,
}

enum Form : ubyte
{
    flag,           // inverted when the scale is negative
    number,
    mireds,         // the reciprocal of a colour temperature
    logarithm,      // illuminance: 10000 log10(lux) + 1
    energy,         // in the first member of a structure
}

struct Known
{
    ushort cluster;
    ushort attribute;
    Form form;
    Access access;
    float scale;
    ScaledUnit unit;
    string component;
    string template_;
    string element;
}

static immutable Known[19] known = [
    Known(Cluster.on_off, 0, Form.flag, Access.read_write, 1, ScaledUnit(), "light", "Light", "switch"),
    Known(Cluster.level, 0, Form.number, Access.read_write, 100.0f / 254, Percent, "light", "Light", "level"),
    Known(Cluster.colour, 7, Form.mireds, Access.read_write, 1, ScaledUnit(Kelvin), "light", "Light", "cct"),
    Known(Cluster.power_source, 12, Form.number, Access.read, 0.5, Percent, "battery", "Battery", "soc"),
    Known(Cluster.boolean_state, 0, Form.flag, Access.read, -1, ScaledUnit(), "contact", "ContactSensor", "open"),
    Known(Cluster.electrical_power, 4, Form.number, Access.read, 0.001, ScaledUnit(Volt), "meter", "EnergyMeter", "voltage"),
    Known(Cluster.electrical_power, 5, Form.number, Access.read, 0.001, ScaledUnit(Ampere), "meter", "EnergyMeter", "current"),
    Known(Cluster.electrical_power, 8, Form.number, Access.read, 0.001, ScaledUnit(Watt), "meter", "EnergyMeter", "power"),
    Known(Cluster.electrical_power, 14, Form.number, Access.read, 0.001, Hertz, "meter", "EnergyMeter", "frequency"),
    Known(Cluster.electrical_energy, 1, Form.energy, Access.read, 1e-6, KilowattHour, "meter", "EnergyMeter", "import"),
    Known(Cluster.electrical_energy, 2, Form.energy, Access.read, 1e-6, KilowattHour, "meter", "EnergyMeter", "export"),
    Known(Cluster.window_covering, 11, Form.number, Access.read_write, 0.01, Percent, "shutter", "Shutter", "target_position"),
    Known(Cluster.window_covering, 14, Form.number, Access.read, 0.01, Percent, "shutter", "Shutter", "position"),
    Known(Cluster.thermostat, 0, Form.number, Access.read, 0.01, Celsius, "hvac", "HVAC", "temperature"),
    Known(Cluster.thermostat, 18, Form.number, Access.read_write, 0.01, Celsius, "hvac", "HVAC", "target_temperature"),
    Known(Cluster.illuminance, 0, Form.logarithm, Access.read, 1, ScaledUnit(Lux), "sensor", null, "illuminance"),
    Known(Cluster.temperature, 0, Form.number, Access.read, 0.01, Celsius, "sensor", null, "temperature"),
    Known(Cluster.humidity, 0, Form.number, Access.read, 0.01, Percent, "sensor", null, "humidity"),
    Known(Cluster.occupancy, 0, Form.flag, Access.read, 1, ScaledUnit(), "sensor", null, "occupied"),
];

FormatId number_format(ref const Known k)
    => register_format(DataFormat(ValueType.f32, SeriesKind.held, k.unit));

bool to_number(ref const Known k, ref const TLVReader value, out float number)
{
    import urt.math : pow;

    TLVReader r = value;
    if (k.form == Form.energy)
    {
        r = TLVReader(value.bytes);
        if (!r.next() || r.tag != 0)
            return false;
    }
    if (r.type != TLVType.unsigned && r.type != TLVType.signed)
        return false;
    const float raw = r.type == TLVType.signed ? float(long(r.value)) : float(r.value);
    if (k.form == Form.mireds)
    {
        if (!r.value)
            return false;
        number = 1e6f / raw;
    }
    else if (k.form == Form.logarithm)
        number = r.value ? pow(10.0f, (raw - 1) * 1e-4f) : 0;
    else
        number = raw * k.scale;
    return true;
}

// The request that makes the change, or 0 when the value is out of range.
size_t write_change(ubyte[] output, ushort endpoint, ref const Known k, double value, out IMOpcode opcode)
{
    ubyte[24] buffer = void;
    TLVWriter w = TLVWriter(buffer);
    opcode = IMOpcode.invoke;
    uint command;
    if (k.form == Form.flag)
        command = value != 0;
    else
    {
        const double raw = k.form == Form.mireds ? 1e6 / value : value / k.scale;
        if (!(raw > -32768 && raw < 65535))
            return 0;
        const int whole = cast(int)(raw < 0 ? raw - 0.5 : raw + 0.5);
        if (k.cluster == Cluster.thermostat)
        {
            opcode = IMOpcode.write;
            if (whole > short.max)
                return 0;
            w.signed(2, whole);
            return write_write(output, Path(endpoint, k.cluster, k.attribute), buffer[0 .. w.length]);
        }
        if (whole < 0 || (k.cluster == Cluster.level && whole > 254))
            return 0;
        w.unsigned(0, whole);
        command = 5;                // go to a position
        if (k.cluster != Cluster.window_covering)
        {
            command = k.cluster == Cluster.level ? 4 : 10;
            const uint while_off = k.cluster == Cluster.colour;
            w.unsigned(1, 0);       // at once
            w.unsigned(2, while_off);
            w.unsigned(3, while_off);
        }
    }
    return write_invoke(output, Path(endpoint, k.cluster, command), buffer[0 .. w.length]);
}


unittest
{
    static ref const(Known) find(ushort cluster, ushort attribute)
    {
        foreach (ref k; known)
        {
            if (k.cluster == cluster && k.attribute == attribute)
                return k;
        }
        assert(false);
    }

    static float number(ref const Known k, long value, bool signed = false)
    {
        ubyte[16] buffer = void;
        TLVWriter w = TLVWriter(buffer);
        if (k.form == Form.energy)
        {
            w.structure();
            w.signed(0, value);
            w.end();
        }
        else if (signed)
            w.signed(tlv_anonymous, value);
        else
            w.unsigned(tlv_anonymous, value);
        TLVReader r = TLVReader(buffer[0 .. w.length]);
        float result;
        assert(r.next() && to_number(k, r, result));
        return result;
    }

    static bool near(float a, float b)
        => a > b * 0.9999f - 0.0001f && a < b * 1.0001f + 0.0001f || a < b * 0.9999f + 0.0001f && a > b * 1.0001f - 0.0001f;

    assert(near(number(find(Cluster.level, 0), 254), 100));
    assert(near(number(find(Cluster.colour, 7), 250), 4000));
    assert(near(number(find(Cluster.temperature, 0), -1050, true), -10.5));
    assert(near(number(find(Cluster.illuminance, 0), 20_001), 100));
    assert(near(number(find(Cluster.electrical_energy, 1), 1_500_000), 1.5));

    // each change, as the request that is sent for it
    ubyte[96] output = void;
    ubyte[96] expected = void;
    ubyte[24] fields = void;
    IMOpcode opcode;
    size_t n = write_change(output, 3, find(Cluster.on_off, 0), 1, opcode);
    size_t m = write_invoke(expected, Path(3, 6, 1), null);
    assert(n && output[0 .. n] == expected[0 .. m] && opcode == IMOpcode.invoke);

    TLVWriter w = TLVWriter(fields);
    w.unsigned(0, 127);
    w.unsigned(1, 0);
    w.unsigned(2, 0);
    w.unsigned(3, 0);
    n = write_change(output, 1, find(Cluster.level, 0), 50, opcode);
    m = write_invoke(expected, Path(1, 8, 4), fields[0 .. w.length]);
    assert(n && output[0 .. n] == expected[0 .. m]);

    w = TLVWriter(fields);
    w.unsigned(0, 250);
    w.unsigned(1, 0);
    w.unsigned(2, 1);
    w.unsigned(3, 1);
    n = write_change(output, 1, find(Cluster.colour, 7), 4000, opcode);
    m = write_invoke(expected, Path(1, 0x300, 10), fields[0 .. w.length]);
    assert(n && output[0 .. n] == expected[0 .. m], "the colour is set even while the light is off");

    w = TLVWriter(fields);
    w.signed(2, 2150);
    n = write_change(output, 1, find(Cluster.thermostat, 18), 21.5, opcode);
    m = write_write(expected, Path(1, 0x201, 18), fields[0 .. w.length]);
    assert(n && output[0 .. n] == expected[0 .. m] && opcode == IMOpcode.write);

    assert(!write_change(output, 1, find(Cluster.level, 0), 101, opcode));
    assert(!write_change(output, 1, find(Cluster.level, 0), -1, opcode));
    assert(!write_change(output, 1, find(Cluster.colour, 7), 0, opcode));
}
