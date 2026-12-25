module protocol.esphome.binding;

version (esphome):

import urt.array;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem.temp : tconcat;
import urt.meta : AliasSeq;
import urt.si.unit;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.base;
import manager.binding;
import manager.collection;
import manager.component;
import manager.device;
import manager.element;
import manager.profile;
import manager.sample;
import manager.series;

import protocol.esphome;
import protocol.esphome.client;

import tools.protobuf;

import router.iface.mac;

//version = DebugESPHomeBinding;

nothrow @nogc:


final class ESPHomeBinding : ProfileBinding
{
    alias Properties = AliasSeq!(Prop!("client", client),
                                 Prop!("profile", profile),
                                 Prop!("model", model));
nothrow @nogc:

    ~this() {}

    enum type_name = "esphome-binding";
    enum path = "/binding/esphome";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ESPHomeBinding, id, flags);
    }

    final inout(ESPHomeClient) client() inout pure
        => _client.get;
    final void client(ESPHomeClient value)
    {
        if (_client.refers_to(value))
            return;
        if (_subscribed)
        {
            _client.unsubscribe(&state_change);
            _client.unsubscribe(&message_handler);
            _subscribed = false;
        }
        _client = value;
        mark_set!(typeof(this), "client")();
        restart();
    }

    final ref const(String) profile() const pure
        => _profile_name;
    final void profile(String value)
    {
        if (value == _profile_name)
            return;
        _profile_name = value.move;
        mark_set!(typeof(this), "profile")();
        restart();
    }

    final ref const(String) model() const pure
        => _model_name;
    final void model(String value)
    {
        if (value == _model_name)
            return;
        _model_name = value.move;
        mark_set!(typeof(this), "model")();
        restart();
    }

    final override bool validate() const pure
    {
        return _client.get !is null && !_profile_name.empty && !_device.empty;
    }

    override CompletionStatus startup()
    {
        CompletionStatus materialised = materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;

        ESPHomeClient c = _client.get;
        if (!c || !c.running)
            return CompletionStatus.continue_;

        c.subscribe(&state_change);
        c.subscribe(&message_handler);
        _subscribed = true;

        c.send_message(DeviceInfoRequest());
        _init_state = 1;
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            _client.unsubscribe(&state_change);
            _client.unsubscribe(&message_handler);
            _subscribed = false;
        }
        _elements.clear();
        _dev = null;
        _init_state = 0;
        return super.shutdown();
    }

protected:
    final override const(char)[] profile_name() const pure
        => _profile_name[];
    final override const(char)[] model_name() const pure
        => _model_name[];

    final override CompletionStatus materialise()
    {
        CompletionStatus materialised = super.materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;
        if (!_dev)
        {
            Device* p = _device[] in g_app.devices;
            if (!p)
                return CompletionStatus.error;
            _dev = *p;
        }
        _bound_device = _dev;
        return CompletionStatus.complete;
    }

    final override FormatId add_handler(Device, Element* e, ref const ElementDesc, ubyte)
    {
        log.warning("element-map is not supported in ESPHome profiles (sensors are discovered at runtime); ignoring '", e.id, '\'');
        return FormatId.invalid;
    }

private:
    struct SampleElement
    {
        uint key;
        Element* element;
        FormatId format;
        float pre_scale = 1;
    }

    ObjectRef!ESPHomeClient _client;
    String _profile_name;
    String _model_name;

    Device _dev;
    bool _subscribed;
    ubyte _init_state;

    Map!(uint, SampleElement) _elements;

    void state_change(ActiveObject obj, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            set_device_online(false);
            restart();
        }
        else if (signal == StateSignal.destroyed)
            _subscribed = false;
    }

    void message_handler(uint msg_type, const(ubyte)[] frame)
    {
        note_activity();

        switch (msg_type)
        {
            case DeviceInfoResponse.id:
                DeviceInfoResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }

                // TODO: id should be `res.name`...

                DeviceBuilder builder = _dev.edit();
                if (res.friendly_name)
                    _dev.name = res.friendly_name;
                else
                    _dev.name = res.name;

                if (res.friendly_name)
                    builder.constant("info.name", res.friendly_name.move);
                else
                    builder.constant("info.name", res.name.move);
                builder.constant("info.esphome_ver", res.esphome_version.move);
                SysTime comp_time;
                ptrdiff_t taken = comp_time.fromString(res.compilation_time[]);
                if (taken == res.compilation_time.length)
                    builder.constant("info.compilation_time", comp_time);
                if (res.manufacturer)
                    builder.constant("info.manufacturer_name", res.manufacturer.move);
                if (res.model)
                    builder.constant("info.model_id", res.model.move);
                if (res.friendly_name)
                    builder.constant("info.model_name", res.friendly_name.move);

                // client name/info...
//                if (_client.server_name[])
//                {
//                    e = builder.element("status.name");
//                    e.value(Variant(_client.server_name[]));
//                }
//                if (_client.server_info[])
//                {
//                    e = builder.element("status.info");
//                    e.value(Variant(_client.server_info[]));
//                }

                // do we know if it's wifi or not?
                builder.constant("status.network.mode", StringLit!"wifi");
                builder.element("status.network.ip.address", register_value_format!(const(char)[])()).value = _client.get_address();

                if (res.webserver_port)
                    builder.constant("status.network.webserver_port", res.webserver_port);
                if (res.mac_address)
                {
                    MACAddress addr;
                    taken = addr.fromString(res.mac_address[]);
                    if (taken == res.mac_address.length)
                        builder.constant("status.network.wifi.mac_address", addr);
                }
                if (res.bluetooth_mac_address)
                {
                    MACAddress addr;
                    taken = addr.fromString(res.bluetooth_mac_address[]);
                    if (taken == res.bluetooth_mac_address.length)
                        builder.constant("status.network.bluetooth.mac_address", addr);
                }

                Component c = _dev.find_component("info");
                c.template_ = StringLit!"DeviceInfo";
                c = _dev.find_component("status");
                if (c)
                    c.template_ = StringLit!"DeviceStatus";
                c = _dev.find_component("status.network");
                if (c)
                    c.template_ = StringLit!"Network";
                c = _dev.find_component("status.network.wifi");
                if (c)
                    c.template_ = StringLit!"Wifi";
                c = _dev.find_component("status.network.bluetooth");
                if (c)
                    c.template_ = StringLit!"Bluetooth";

                _client.send_message(ListEntitiesRequest());
                _init_state = 2;
                break;

            case ListEntitiesDoneResponse.id:
                _client.send_message(SubscribeStatesRequest());
                _init_state = 3;
                break;

            case ListEntitiesBinarySensorResponse.id:
                ListEntitiesBinarySensorResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has BinarySensor: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesCoverResponse.id:
                ListEntitiesCoverResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Cover: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesFanResponse.id:
                ListEntitiesFanResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Fan: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesLightResponse.id:
                ListEntitiesLightResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Light: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesSensorResponse.id:
                ListEntitiesSensorResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }

                char[256] tmp = void;
                if (res.name.length > tmp.length)
                    break; // name too long!
                foreach (i, char c; res.name[])
                {
                    if (c.is_alpha)
                        c |= 0x20;
                    if (c == ' ')
                        c = '_';
                    tmp[i] = c;
                }
                const(char)[] id = tmp[0 .. res.name.length];

                SampleElement entry;
                entry.key = res.key;
                bool known_unit;
                entry.format = sensor_format(res.unit_of_measurement[], entry.pre_scale, known_unit);
                DeviceBuilder builder = _dev.edit();
                Element* e = bind_element(builder, _dev, tconcat("sensors.", id), entry.format);
                e.name = res.name.move;
                entry.element = e;
                if (!known_unit)
                    e.display_unit = res.unit_of_measurement.move;
                SampleElement* el = _elements.insert(res.key, entry);
                if (!el)
                {
                    // TODO: what went wrong?!
                    break;
                }

                // TODO: assert device_class (ie: "voltage") is matching to the units and/or is respected?

                break;

            case ListEntitiesSwitchResponse.id:
                ListEntitiesSwitchResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Switch: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesTextSensorResponse.id:
                ListEntitiesTextSensorResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has TextSensor: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesServicesResponse.id:
                ListEntitiesServicesResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Services: ", res.name);
                break;

            case ListEntitiesCameraResponse.id:
                ListEntitiesCameraResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Camera: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesClimateResponse.id:
                ListEntitiesClimateResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Climate: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesWaterHeaterResponse.id:
                ListEntitiesWaterHeaterResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has WaterHeater: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesNumberResponse.id:
                ListEntitiesNumberResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Number: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesSelectResponse.id:
                ListEntitiesSelectResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Select: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesSirenResponse.id:
                ListEntitiesSirenResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Siren: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesLockResponse.id:
                ListEntitiesLockResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Lock: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesButtonResponse.id:
                ListEntitiesButtonResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Button: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesMediaPlayerResponse.id:
                ListEntitiesMediaPlayerResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has MediaPlayer: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesAlarmControlPanelResponse.id:
                ListEntitiesAlarmControlPanelResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has AlarmControlPanel: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesTextResponse.id:
                ListEntitiesTextResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Text: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesDateResponse.id:
                ListEntitiesDateResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Date: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesTimeResponse.id:
                ListEntitiesTimeResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Time: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesEventResponse.id:
                ListEntitiesEventResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Event: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesValveResponse.id:
                ListEntitiesValveResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Valve: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesDateTimeResponse.id:
                ListEntitiesDateTimeResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has DateTime: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesUpdateResponse.id:
                ListEntitiesUpdateResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Update: ", res.object_id, " (", res.device_id, ")");
                break;

            case ListEntitiesInfraredResponse.id:
                ListEntitiesInfraredResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                log.debug_("has Infrared: ", res.object_id, " (", res.device_id, ")");
                break;

            case SensorStateResponse.id:
                SensorStateResponse res;
                if (proto_deserialise(frame, res) != frame.length)
                {
                    log.warning("dropping malformed ESPHome message ", msg_type);
                    break;
                }
                if (res.missing_state)
                    break;
                if (SampleElement* el = res.key in _elements)
                {
                    write_sensor_sample(el.element, el.format, el.pre_scale, res.state, getSysTime());
                    version (DebugESPHomeBinding)
                        log.trace("sample: ", el.element.id, " = ", el.element.value);
                }
                break;

            default:
                break;
        }
    }
}

unittest
{
    import urt.mem : alloc, free;
    import urt.si.unit : Ampere, ScaledUnit, Volt;
    import manager.device : DeviceTable;

    DeviceTable table;
    DeviceBuilder builder = table.create("esphome-first-sample");
    Device device = builder.device;
    builder.commit();
    scope(exit) free(device);
    ESPHomeBinding binding = alloc!ESPHomeBinding(CID(1));
    scope(exit) free(binding);
    binding._dev = device;

    ListEntitiesSensorResponse discovery;
    discovery.name = "voltage".make_string;
    discovery.key = 1;
    discovery.unit_of_measurement = "V".make_string;
    ubyte[64] wire;
    binding.message_handler(discovery.id, wire[0 .. proto_serialise(wire[], discovery)]);
    Element* discovered = device.find_element("sensors.voltage");
    assert(discovered && !discovered.has_value && discovered.record_update() == SysTime());

    SensorStateResponse state;
    state.key = discovery.key;
    state.missing_state = true;
    binding.message_handler(state.id, wire[0 .. proto_serialise(wire[], state)]);
    assert(!discovered.has_value && discovered.record_update() == SysTime());
    state.missing_state = false;
    state.state = 0;
    binding.message_handler(state.id, wire[0 .. proto_serialise(wire[], state)]);
    assert(discovered.has_value && discovered.scaled_value(ScaledUnit(Volt)) == 0);

    float pre_scale;
    bool known_unit;
    FormatId volts = sensor_format("V", pre_scale, known_unit);
    assert(known_unit && pre_scale == 1 && format_info(volts).type == ValueType.f32);

    Element voltage;
    voltage.format = volts;
    write_sensor_sample(&voltage, volts, pre_scale, 230.5f, getSysTime());
    double observed_volts = voltage.scaled_value(ScaledUnit(Volt));
    assert(observed_volts > 230.49 && observed_volts < 230.51);

    FormatId scaled = register_format(DataFormat(ValueType.f64, SeriesKind.held, ScaledUnit(Ampere)));
    Element current;
    current.format = scaled;
    write_sensor_sample(&current, scaled, 0.1f, 123, getSysTime());
    double observed_amps = current.scaled_value(ScaledUnit(Ampere));
    assert(observed_amps > 12.299 && observed_amps < 12.301);

    FormatId custom = sensor_format("dBm", pre_scale, known_unit);
    assert(!known_unit && pre_scale == 1 && format_info(custom).type == ValueType.f32);
    assert(format_info(custom).desc == DataFormat.Desc.none);
}

private:

FormatId sensor_format(const(char)[] unit_text, out float pre_scale, out bool known_unit)
{
    ScaledUnit unit;
    ptrdiff_t taken = unit.parse_unit(unit_text, pre_scale, false);
    known_unit = taken == unit_text.length;
    if (!known_unit)
    {
        unit = ScaledUnit();
        pre_scale = 1;
    }
    ValueType type = pre_scale == 1 ? ValueType.f32 : ValueType.f64;
    return register_format(DataFormat(type, SeriesKind.held, unit));
}

void write_sensor_sample(Element* element, FormatId format, float pre_scale, float state, SysTime timestamp)
{
    const(DataFormat)* fmt = format_info(format);
    if (fmt.type == ValueType.f32)
    {
        if (element.format == format)
            element.write_record((cast(const(void)*)&state)[0 .. float.sizeof], timestamp);
        else
            element.value(box_record(&state, *fmt), timestamp);
    }
    else
    {
        double value = state * pre_scale;
        if (element.format == format)
            element.write_record((cast(const(void)*)&value)[0 .. double.sizeof], timestamp);
        else
            element.value(box_record(&value, *fmt), timestamp);
    }
}
