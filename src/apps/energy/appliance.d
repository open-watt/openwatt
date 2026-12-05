module apps.energy.appliance;

version (energy):

import urt.array;
import urt.lifetime;
import urt.log : writeError;
import urt.mem;
import urt.mem.temp : tconcat;
import urt.meta : AliasSeq;
import urt.result;
import urt.si.unit : KilowattHour, Percent, ScaledUnit, ScaledUnits;
import urt.string;
import urt.time : dur, Duration, getSysTime, SysTime;
import urt.variant;

import apps.energy : EnergyAppModule;
import apps.energy.meter;
import apps.energy.model;
import apps.energy.reference;

import manager;
import manager.base;
import manager.collection;
import manager.component;
import manager.device : Device, DeviceBuilder, DeviceTable, OnlineStatus;
import manager.element;

nothrow @nogc:


struct PortCircuitBinding
{
    String port;
    String circuit;
}

final class Appliance : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("kind", kind),
                                 Prop!("vin", vin),
                                 Prop!("capacity", capacity),
                                 Prop!("root", root),
                                 Prop!("device", device),
                                 Prop!("meter", meter),
                                 Prop!("meter-sign", meter_sign),
                                 Prop!("state", state));
nothrow @nogc:

    ~this() {}

    enum type_name = "appliance";
    enum path = "/apps/energy/appliance";
    enum collection_id = CollectionType.appliance;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!Appliance, id, flags);
    }

    const(char)[] kind() const pure
    {
        if (_kind.length != 0)
            return _kind[];
        if (_device)
            if (auto e = _device.find_element("info.type"))
                return e.text_value;
        return null;
    }
    void kind(const(char)[] value)
    {
        if (_kind[] == value)
            return;
        _kind = value.make_string();
        mark_set!(typeof(this), "kind")();
        restart();
    }

    const(char)[] vin() const pure { return _vin[]; }
    void vin(const(char)[] value)
    {
        if (_vin[] == value)
            return;
        _vin = value.make_string();
        if (_device_path.length == 0)
        {
            _device = null;
            _mark_dirty(prop_mask!(typeof(this), [ "kind" ]));
        }
        mark_set!(typeof(this), "vin")();
        restart();
    }

    float capacity() const pure { return _capacity; }
    void capacity(float value)
    {
        _capacity = value;
        mark_set!(typeof(this), "capacity")();
    }

    bool root() const pure { return _root; }
    void root(bool value)
    {
        if (_root == value)
            return;
        _root = value;
        mark_set!(typeof(this), "root")();
        restart();
    }

    ref const(Array!PortCircuitBinding) port_bindings() const pure
    {
        return _port_bindings;
    }

    const(char)[] port_circuit(const(char)[] port) const pure
    {
        foreach (ref binding; _port_bindings[])
            if (binding.port[] == port)
                return binding.circuit[];
        return null;
    }

    const(char)[] device() const pure { return _device_path[]; }
    const(char)[] device(const(char)[] value)
    {
        if (value.length == 0)
        {
            _device_path = String();
            _device = null;
            mark_set!(typeof(this), [ "device", "kind" ])();
            restart();
            return null;
        }
        _device_path = value.make_string();
        _device = resolve_component_path(value);
        mark_set!(typeof(this), [ "device", "kind" ])();
        restart();
        return null;
    }

    const(char)[] meter() const pure { return _meter_path[]; }
    const(char)[] meter(const(char)[] value)
    {
        if (value.length == 0)
        {
            _meter_path = String();
            _meter = null;
            mark_set!(typeof(this), "meter")();
            restart();
            return null;
        }
        _meter_path = value.make_string();
        _meter = resolve_component_path(value);
        mark_set!(typeof(this), "meter")();
        restart();
        return null;
    }

    MeterSign meter_sign() const pure { return _meter_sign; }
    void meter_sign(MeterSign value)
    {
        if (_meter_sign_set && _meter_sign == value)
            return;
        _meter_sign = value;
        _meter_sign_set = true;
        mark_set!(typeof(this), "meter-sign")();
        restart();
    }

    bool meter_sign_set() const pure { return _meter_sign_set; }

    const(char)[] state() const pure { return _state_path[]; }
    const(char)[] state(const(char)[] value)
    {
        if (value.length == 0)
        {
            _state_path = String();
            _state = null;
            mark_set!(typeof(this), "state")();
            restart();
            return null;
        }
        _state_path = value.make_string();
        _state = resolve_component_path(value);
        mark_set!(typeof(this), "state")();
        restart();
        return null;
    }

    Component device_ref() pure { return _device; }
    Component meter_ref() pure { return _meter; }
    Component state_ref() pure { return _state; }

    bool resolve_refs(ref DeviceTable devices)
    {
        bool bound = false;
        const(char)[] device_path = _device_path.length ? _device_path[] : _vin[];
        if (_device is null && device_path.length && (_device = resolve_component_path(device_path, devices)) !is null)
        {
            _mark_dirty(prop_mask!(typeof(this), [ "kind" ]));
            bound = true;
        }
        if (_meter is null && _meter_path.length && (_meter = resolve_component_path(_meter_path[], devices)) !is null)
            bound = true;
        if (_state is null && _state_path.length && (_state = resolve_component_path(_state_path[], devices)) !is null)
            bound = true;
        return bound;
    }

    MeterData meter_data;

protected:
    // TODO: validate port names against an authoritative namespace (see TODO.md).
    override StringResult set_unknown_property(scope const(char)[] property, ref const Variant value)
    {
        if (!value.isString)
            return StringResult(tconcat("Port binding '", property, "' must be a circuit string"));
        set_port_circuit(property, value.asString);
        return StringResult.success;
    }

    override bool validate() const
    {
        return true;
    }

    override CompletionStatus startup()
    {
        get_module!EnergyAppModule.request_topology_rebuild();
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        get_module!EnergyAppModule.request_topology_rebuild();
        return CompletionStatus.complete;
    }

    override void update() {}

private:
    void set_port_circuit(const(char)[] port, const(char)[] circuit)
    {
        foreach (ref binding; _port_bindings[])
        {
            if (binding.port[] != port)
                continue;
            if (binding.circuit[] == circuit)
                return;
            binding.circuit = circuit.make_string();
            restart();
            return;
        }

        PortCircuitBinding binding;
        binding.port = port.make_string();
        binding.circuit = circuit.make_string();
        _port_bindings ~= binding.move;
        restart();
    }

    String _kind;
    String _vin;
    float _capacity = float.nan;
    bool _root;
    Array!PortCircuitBinding _port_bindings;
    String _device_path;
    Component _device;
    String _meter_path;
    Component _meter;
    MeterSign _meter_sign;
    bool _meter_sign_set;
    String _state_path;
    Component _state;

}

// a global Vehicle's id is its VIN; safe to repeat as the vehicle's shape fills in
void adopt_vehicle(Device d)
{
    if (!g_app || !d.global || d.template_[] != "Vehicle")
        return;
    // lifecycle signals are process-wide; only the live application's table is adopted from
    Device* live = d.id[] in g_app.devices;
    if (!live || *live !is d)
        return;
    const(char)[] vin = d.id[];

    capacity_for(vin).watch(d);

    auto appliances = Collection!Appliance();
    Appliance appliance = appliances.get(vin);
    if (!appliance)
    {
        // TODO: remove compatibility lookup after configured vehicle appliances migrate to VIN IDs.
        foreach (Appliance candidate; appliances.values)
        {
            if (candidate.vin == vin)
            {
                appliance = candidate;
                Element* friendly_name = d.find_element("info.name");
                if (friendly_name && friendly_name.record_update() == SysTime())
                    friendly_name.value(candidate.name[]);
                break;
            }
        }
    }
    if (!appliance)
    {
        appliance = appliances.alloc(vin, ObjectFlags.dynamic);
        if (!appliance)
        {
            writeError("could not create vehicle appliance for VIN '", vin, "'");
            return;
        }
        appliances.add(appliance);
    }

    appliance.vin(vin);
    appliance.resolve_refs(g_app.devices);
}


private:

// Capacity from 5%-SOC windows of the charge-session import counter, inside the BMS's linear region.
struct CapacityEstimate
{
nothrow @nogc:
    float sum_weighted = 0;
    float weight_total = 0;
    float soc_anchor;
    float energy_anchor;
    float energy_last = float.nan;
    uint sample_count;
    bool anchored;

    float mean_kwh() const pure
        => weight_total > 0 ? sum_weighted / weight_total : float.nan;

    float confidence() const pure
        => sample_count >= 10 ? 1.0f : sample_count / 10.0f;

    // an SOC belongs to an energy reading only if it was recorded shortly before it
    static bool paired(SysTime soc_time, SysTime energy_time)
        => soc_time != SysTime() && soc_time <= energy_time && energy_time - soc_time <= dur!"seconds"(10);

    // every reading of the counter, in order; the window survives only an unbroken climb
    void observe(float energy_added) pure
    {
        if (!(energy_added >= energy_last))
            anchored = false;
        energy_last = energy_added;
    }

    void interrupt() pure
    {
        anchored = false;
        energy_last = float.nan;
    }

    bool sample(float soc, float energy_added) pure
    {
        if (soc != soc || energy_added != energy_added)
            return false;

        if (!anchored)
        {
            // the top and bottom BMS buffers produce noisy estimates
            if (soc >= 15 && soc <= 85)
            {
                soc_anchor = soc;
                energy_anchor = energy_added;
                anchored = true;
            }
            return false;
        }

        if (soc > 85)
        {
            anchored = false;
            return false;
        }

        float delta_soc = soc - soc_anchor;
        float delta_energy = energy_added - energy_anchor;
        if (delta_soc < 5 || delta_energy <= 0)
            return false;

        float estimate_kwh = delta_energy / (delta_soc / 100.0f);
        soc_anchor = soc;
        energy_anchor = energy_added;
        if (!(estimate_kwh >= 40.0f && estimate_kwh <= 150.0f))
            return false;

        sum_weighted += estimate_kwh * delta_soc;
        weight_total += delta_soc;
        ++sample_count;
        return true;
    }
}

// lives for the process, so accumulation survives the vehicle device being recreated
final class VehicleCapacity
{
nothrow @nogc:
    String vin;
    CapacityEstimate estimate;
    Device watched;
    Element* power_watched;
    SysTime resumed;
    SysTime power_mark;
    bool charging;

    void watch(Device vehicle)
    {
        if (watched !is vehicle)
        {
            vehicle.subscribe(&presence_change);
            watched = vehicle;
        }
        if (Element* energy_added = vehicle.find_element("charge.session.import"))
            energy_added.subscribe(&this.energy_added);
        Element* power = vehicle.find_element("charge.meter.power");
        if (power && power !is power_watched)
        {
            power.subscribe(&charge_power);
            power_watched = power;
            charging = read_in_unit(power, ScaledUnits.watt) > 0;
            resumed = power.record_update();
        }
    }

    // readings are continuous only while a source on this node keeps the vehicle online
    void presence_change(Component c, ComponentEvent event)
    {
        if (event == ComponentEvent.offline || event == ComponentEvent.destroyed)
        {
            estimate.interrupt();
            // power from before the outage counts again only once the source has reported it since
            power_mark = power_watched ? power_watched.record_update() : SysTime();
        }
        if (event == ComponentEvent.destroyed)
        {
            watched = null;
            power_watched = null;
        }
    }

    // followed in delivery order: inside a commit frame the element already holds the frame's last write
    void charge_power(ref const SampleUpdate update)
    {
        if (update.count == 0)
        {
            charging = false;
            estimate.interrupt();
        }
        foreach (i; 0 .. update.count)
        {
            bool positive = in_unit(update.box(i), ScaledUnits.watt) > 0;
            if (positive && !charging)
                resumed = update.time(i);
            charging = positive;
            if (!charging)
                estimate.interrupt();
        }
    }

    // power reported since the outage, and no later than the reading it vouches for
    bool power_reported(SysTime reading) const
    {
        SysTime t = power_watched.record_update();
        return t > power_mark && t <= reading;
    }

    void energy_added(ref const SampleUpdate update)
    {
        Device vehicle = watched;
        if (!vehicle || vehicle.online_status != OnlineStatus.online || update.count == 0)
        {
            estimate.interrupt();
            return;
        }
        Element* soc = vehicle.find_element("battery.soc");
        bool learned;
        foreach (i; 0 .. update.count)
        {
            float kwh = in_unit(update.box(i), KilowattHour);
            estimate.observe(kwh);
            // a batch may carry a pause and its resumption past this reading
            if (!charging || update.time(i) <= resumed || !power_reported(update.time(i)))
                estimate.interrupt();
            else if (soc && CapacityEstimate.paired(soc.record_update(), update.time(i)))
                learned |= estimate.sample(read_in_unit(soc, Percent), kwh);
        }
        if (!learned)
            return;
        vehicle.write_element("battery.full_capacity", estimate.mean_kwh);
        vehicle.write_element("battery.capacity_confidence", estimate.confidence);
    }
}

float in_unit(const Variant v, ScaledUnit unit)
{
    if (!v.isNumber || v.asQuantity().unit.unit != unit.unit)
        return float.nan;
    return cast(float)v.asQuantity().adjust_scale(unit).value;
}

__gshared Array!VehicleCapacity g_vehicle_capacities;

VehicleCapacity capacity_for(const(char)[] vin)
{
    foreach (c; g_vehicle_capacities[])
        if (c.vin[] == vin)
            return c;
    VehicleCapacity c = alloc!VehicleCapacity();
    c.vin = vin.make_string();
    g_vehicle_capacities ~= c;
    return c;
}


unittest
{
    DeviceTable devices;
    Appliance appliance = alloc!Appliance(CID(1));
    scope(exit) free(appliance);
    appliance._device_path = StringLit!"late.battery";
    appliance._meter_path = StringLit!"late.battery.meter";
    appliance._state_path = StringLit!"late.battery.state";
    assert(!appliance.resolve_refs(devices));

    Device device;
    {
        DeviceBuilder builder = devices.create("late");
        device = builder.device;
    }
    scope(exit) free(device);
    assert(!appliance.resolve_refs(devices));

    Component battery;
    {
        DeviceBuilder builder = device.edit();
        battery = builder.component("battery");
    }
    scope(exit) free(battery);
    assert(appliance.resolve_refs(devices));
    assert(appliance.device_ref is battery);
    assert(appliance.meter_ref is null && appliance.state_ref is null);
    assert(!appliance.resolve_refs(devices));

    Component meter, state;
    {
        DeviceBuilder builder = device.edit();
        meter = builder.component(battery, "meter");
        state = builder.component(battery, "state");
    }
    scope(exit) free(meter);
    scope(exit) free(state);
    assert(appliance.resolve_refs(devices));
    assert(appliance.device_ref is battery);
    assert(appliance.meter_ref is meter && appliance.state_ref is state);
    assert(!appliance.resolve_refs(devices));
    assert(appliance.device == "late.battery");
    assert(appliance.meter == "late.battery.meter");
    assert(appliance.state == "late.battery.state");

    assert(appliance.device("") is null);
    appliance.vin("late");
    assert(appliance.resolve_refs(devices));
    assert(appliance.device_ref is device);
    assert(appliance.device.length == 0);

    Device other;
    {
        DeviceBuilder builder = devices.create("other");
        other = builder.device;
    }
    scope(exit) free(other);
    appliance.vin("other");
    assert(appliance.device_ref is null);
    assert(appliance.resolve_refs(devices));
    assert(appliance.device_ref is other);
    assert(appliance.device.length == 0);
    appliance.vin("");
    assert(!appliance.resolve_refs(devices));
    assert(appliance.device_ref is null);

    appliance._device_path = StringLit!"late.battery";
    assert(appliance.resolve_refs(devices));
    appliance.vin("other");
    assert(!appliance.resolve_refs(devices));
    assert(appliance.device_ref is battery);
    assert(appliance.device == "late.battery");
    assert(appliance.device("") is null);
    assert(appliance.resolve_refs(devices));
    assert(appliance.device_ref is other);
    appliance.vin("missing");
    assert(!appliance.resolve_refs(devices));
    assert(appliance.device_ref is null);
    assert(appliance.device.length == 0);

    CapacityEstimate e;
    bool feed(float soc, float kwh) { e.observe(kwh); return e.sample(soc, kwh); }
    assert(!feed(10, 0));
    assert(!e.anchored);
    assert(!feed(20, 0));
    assert(e.anchored);
    assert(!feed(24, 3));
    assert(feed(25, 3.75f));
    assert(e.mean_kwh == 75);
    // x87 holds an unstored float quotient at extended precision
    float confidence = e.confidence;
    assert(e.sample_count == 1 && confidence == 0.1f);

    assert(!feed(35, 30));
    assert(e.sample_count == 1 && e.soc_anchor == 35);

    assert(!feed(40, 1));
    assert(e.anchored && e.soc_anchor == 40);
    assert(!feed(50, 2));
    assert(feed(60, 9.5f));
    assert(e.sample_count == 2 && e.mean_kwh == 75);

    assert(!feed(90, 30));
    assert(!e.anchored);
    assert(!feed(float.nan, 31));
    assert(!e.anchored);

    assert(!feed(20, 2));
    assert(e.anchored);

    e.observe(0.5f);
    assert(!e.anchored);
    assert(!feed(30, 8));
    assert(e.anchored && e.soc_anchor == 30 && e.sample_count == 2);

    {
        import urt.si.quantity : Quantity;
        import manager.series : register_value_format;
        alias Energy = Quantity!(float, KilowattHour);
        alias Soc = Quantity!(float, Percent);
        alias Power = Quantity!(float, ScaledUnits.watt);

        Device vehicle;
        {
            DeviceBuilder builder = devices.create("capacity-vehicle");
            vehicle = builder.device;
            builder.element("battery.soc", register_value_format!Soc());
            builder.element("battery.full_capacity", register_value_format!float());
            builder.element("battery.capacity_confidence", register_value_format!float());
            builder.element("charge.session.import", register_value_format!Energy());
            builder.element("charge.meter.power", register_value_format!Power());
        }
        scope(exit) free(vehicle);
        VehicleCapacity capacity = alloc!VehicleCapacity();
        scope(exit) free(capacity);
        capacity.watch(vehicle);
        scope(exit)
        {
            vehicle.unsubscribe(&capacity.presence_change);
            vehicle.find_element("charge.session.import").unsubscribe(&capacity.energy_added);
            vehicle.find_element("charge.meter.power").unsubscribe(&capacity.charge_power);
        }

        SysTime at = getSysTime();
        void reading(float soc, float kwh)
        {
            at = at + dur!"seconds"(2);
            vehicle.write_element("battery.soc", Soc(soc), at);
            vehicle.write_element("charge.session.import", Energy(kwh), at);
        }

        reading(20, 2);
        assert(!capacity.estimate.anchored);
        int source;
        vehicle.set_online(&source, true);
        reading(20, 2.25f);
        assert(!capacity.estimate.anchored);
        vehicle.write_element("charge.meter.power", Power(7000), at);
        reading(20, 2.5f);
        assert(capacity.estimate.anchored);
        reading(30, 10);
        assert(capacity.estimate.sample_count == 1 && vehicle.find_element("battery.full_capacity").value.asFloat == 75);

        vehicle.find_element("charge.session.import").invalidate(at);
        assert(!capacity.estimate.anchored);
        reading(40, 0.5f);
        assert(capacity.estimate.anchored && capacity.estimate.soc_anchor == 40);

        vehicle.set_online(&source, false);
        assert(!capacity.estimate.anchored && capacity.charging);
        vehicle.set_online(&source, true);
        reading(45, 4);
        reading(51, 8.5f);
        assert(!capacity.estimate.anchored && capacity.estimate.sample_count == 1);
        {
            auto frame = open_commit();
            vehicle.write_element("battery.soc", Soc(52), at + dur!"seconds"(2));
            vehicle.write_element("charge.session.import", Energy(9.25f), at + dur!"seconds"(2));
            vehicle.write_element("charge.meter.power", Power(7000), at + dur!"seconds"(3));
        }
        assert(!capacity.estimate.anchored);
        at = at + dur!"seconds"(3);
        reading(53, 10);
        assert(capacity.estimate.anchored);
        vehicle.write_element("charge.meter.power", Power(0), at);
        assert(!capacity.estimate.anchored && !capacity.charging);
        vehicle.write_element("charge.meter.power", Power(7000), at);
        vehicle.set_online(&source, false);
        vehicle.find_element("charge.meter.power").invalidate(at);
        vehicle.set_online(&source, true);
        reading(50, 8);
        assert(!capacity.estimate.anchored);
        vehicle.write_element("charge.meter.power", Power(7000), at);
        reading(51, 8.75f);
        assert(capacity.estimate.anchored && capacity.estimate.soc_anchor == 51 && capacity.estimate.sample_count == 1);

        vehicle.write_element("charge.meter.power", Power(0), at);
        assert(!capacity.estimate.anchored);
        reading(49, 8.25f);
        assert(!capacity.estimate.anchored);
        at = at + dur!"hours"(8);
        vehicle.write_element("charge.meter.power", Power(7000), at);
        reading(49, 8.5f);
        assert(capacity.estimate.anchored && capacity.estimate.soc_anchor == 49);
        reading(55, 13);
        assert(capacity.estimate.sample_count == 2 && vehicle.find_element("battery.full_capacity").value.asFloat == 75);

        void paused_frame(SysTime stop, SysTime read, SysTime resume, float soc, float kwh)
        {
            auto frame = open_commit();
            vehicle.write_element("charge.meter.power", Power(0), stop);
            vehicle.write_element("battery.soc", Soc(soc), read);
            vehicle.write_element("charge.session.import", Energy(kwh), read);
            vehicle.write_element("charge.meter.power", Power(7000), resume);
        }
        assert(capacity.estimate.anchored);
        paused_frame(at + dur!"seconds"(1), at + dur!"seconds"(2), at + dur!"seconds"(3), 62, 17.5f);
        assert(!capacity.estimate.anchored && capacity.estimate.sample_count == 2);
        at = at + dur!"seconds"(3);
        reading(63, 18.25f);
        assert(capacity.estimate.anchored && capacity.estimate.soc_anchor == 63);
        paused_frame(at + dur!"seconds"(2), at + dur!"seconds"(2), at + dur!"seconds"(2), 70, 23.5f);
        assert(!capacity.estimate.anchored && capacity.estimate.sample_count == 2);

        at = at + dur!"seconds"(2);
        reading(71, 24.25f);
        assert(capacity.estimate.anchored);
        float[2] watts = [0, 7000];
        SysTime[2] watt_times = [at + dur!"seconds"(1), at + dur!"seconds"(3)];
        vehicle.find_element("charge.meter.power").write_samples(watts[], watt_times[]);
        vehicle.write_element("battery.soc", Soc(78), at + dur!"seconds"(2));
        vehicle.write_element("charge.session.import", Energy(29.5f), at + dur!"seconds"(2));
        assert(!capacity.estimate.anchored && capacity.estimate.sample_count == 2);

        Device late;
        {
            DeviceBuilder builder = devices.create("capacity-late");
            late = builder.device;
            builder.element("charge.session.import", register_value_format!Energy());
        }
        scope(exit) free(late);
        VehicleCapacity late_capacity = alloc!VehicleCapacity();
        scope(exit) free(late_capacity);
        late_capacity.watch(late);
        assert(!late_capacity.charging);
        {
            DeviceBuilder builder = late.edit();
            builder.element("charge.meter.power", register_value_format!Power());
        }
        late.write_element("charge.meter.power", Power(7000), at);
        late_capacity.watch(late);
        assert(late_capacity.charging && late_capacity.resumed == at);
        late.unsubscribe(&late_capacity.presence_change);
        late.find_element("charge.session.import").unsubscribe(&late_capacity.energy_added);
        late.find_element("charge.meter.power").unsubscribe(&late_capacity.charge_power);
    }

    SysTime t = getSysTime();
    assert(CapacityEstimate.paired(t, t));
    assert(CapacityEstimate.paired(t, t + dur!"seconds"(10)));
    assert(!CapacityEstimate.paired(t + dur!"seconds"(1), t));
    assert(!CapacityEstimate.paired(t, t + dur!"seconds"(11)));
    assert(!CapacityEstimate.paired(t + dur!"minutes"(5), t));
    assert(!CapacityEstimate.paired(SysTime(), t));
}
