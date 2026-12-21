module apps.energy.control;

version (energy):

import urt.array;
import urt.lifetime;
import urt.map;
import urt.meta.enuminfo;
import urt.si.quantity : VarQuantity;
import urt.si.unit : ScaledUnit, Second;
import urt.string;
import urt.time;

import apps.energy.appliance;
import apps.energy.model : read_in_unit;
import apps.energy.session : ChargeSessionTracker;
import apps.energy.topology;

import manager.collection;
import manager.component;
import manager.device;
import manager.element;

nothrow @nogc:


enum ControlKind : ubyte
{
    unknown,
    autonomous,
    discrete,
    continuous,
    staged,
}

enum ControlDirection : ubyte
{
    unknown,
    consume,
    produce,
    bidirectional,
}

enum ControlUnit : ubyte
{
    unknown,
    boolean,
    A,
    W,
    percent,
    nameplate_fraction,
}


struct Control
{
nothrow @nogc:

    ObjectRef!Appliance owner;

    // Composite controls target owner through an actuator-bearing partner.
    ObjectRef!Appliance partner;

    Device device;
    Component source;

    Element* kind_e;
    Element* direction_e;
    Element* unit_e;

    Element* setpoint_e;

    Element* min_e;
    Element* max_e;
    Element* step_e;
    Element* nameplate_power_e;

    Element* min_on_time_e;
    Element* min_off_time_e;
    Element* min_dwell_e;

    Element* max_cycles_per_hour_e;
    Element* can_disable_e;

    // A composite may expose on/off independently from its scalar setpoint.
    Element* enable_e;

    // Policy witness selected from explicit state or the owner's device.
    Element* state_e;

    MonoTime last_transition;
    MonoTime last_on;
    float current_setpoint = float.nan;

    ControlKind kind() const
    {
        if (kind_e)
            if (const(ControlKind)* p = enum_from_key!ControlKind(kind_e.text_value()))
                return *p;
        if (source && is_switch(source))
            return ControlKind.discrete;
        return ControlKind.unknown;
    }

    ControlDirection direction() const
    {
        if (direction_e)
            if (const(ControlDirection)* p = enum_from_key!ControlDirection(direction_e.text_value()))
                return *p;
        if (source && is_switch(source))
            return ControlDirection.consume;
        return ControlDirection.unknown;
    }

    ControlUnit unit() const
    {
        if (unit_e)
            if (const(ControlUnit)* p = enum_from_key!ControlUnit(unit_e.text_value()))
                return *p;
        if (source && is_switch(source))
            return ControlUnit.boolean;
        return ControlUnit.unknown;
    }

    float min()             const => read_float(min_e);
    float max()             const => read_float(max_e);
    float step()            const => read_float(step_e);
    float nameplate_power() const => read_float(nameplate_power_e);

    VarQuantity min_q()       const => read_quantity(min_e);
    VarQuantity max_q()       const => read_quantity(max_e);
    VarQuantity nameplate_q() const => read_quantity(nameplate_power_e);

    Duration min_on_time()      const => read_duration(min_on_time_e);
    Duration min_off_time()     const => read_duration(min_off_time_e);
    Duration min_dwell()        const => read_duration(min_dwell_e);

    int max_cycles_per_hour() const
    {
        if (max_cycles_per_hour_e && max_cycles_per_hour_e.value.isNumber)
            return cast(int)max_cycles_per_hour_e.value.asFloat();
        return 0;
    }

    // can_disable defaults to true when there's no explicit element. Composite
    // graph controls may later add a separate enable_e to bridge split actuators.
    bool can_disable() const
    {
        if (can_disable_e)
        {
            if (can_disable_e.value.isBool)
                return can_disable_e.value.asBool || enable_e !is null;
            const(char)[] s = can_disable_e.text_value();
            if (s.ieq("false") || s[] == "0")
                return enable_e !is null;
        }
        return true;
    }
}


// Maps policy targets to direct or graph-projected control surfaces.
final class ControlRegistry
{
nothrow @nogc:

    Map!(CID, Control) by_owner;
    Map!(CID, Control) by_target;

    Control* lookup(Appliance a)
    {
        if (a is null)
            return null;
        if (Control* c = a.id in by_owner)
            return c;
        if (Control* c = a.id in by_target)
            return c;
        return null;
    }

    // TODO: replace the per-tick scan with appliance and component-tree dirtiness.
    void resync_all(ref TopologyGraph graph, ref ChargeSessionTracker sessions)
    {
        auto col = Collection!Appliance();

        Array!CID survivors;
        Array!CID composite_survivors;

        foreach (Appliance a; col.values)
        {
            Component source = find_actuator_in(a.device_ref);
            if (source is null)
                continue;

            Control synth;
            synthesize(a, source, sessions, synth);

            if (Control* existing = a.id in by_owner)
            {
                synth.last_transition = existing.last_transition;
                synth.last_on = existing.last_on;
                synth.current_setpoint = existing.current_setpoint;
            }

            by_owner.replace(a.id, synth.move);
            survivors ~= a.id;
        }

        synthesize_graph_controls(graph, sessions, composite_survivors);

        // TODO: O(N*M). Fine at our scale; revisit if appliance count explodes.
        Array!CID to_remove;
        foreach (key; by_owner.keys)
        {
            bool kept = false;
            foreach (s; survivors)
                if (s == key) { kept = true; break; }
            if (!kept)
                to_remove ~= key;
        }
        foreach (key; to_remove)
            by_owner.remove(key);

        to_remove.clear();
        foreach (key; by_target.keys)
        {
            bool kept = false;
            foreach (s; composite_survivors)
                if (s == key) { kept = true; break; }
            if (!kept)
                to_remove ~= key;
        }
        foreach (key; to_remove)
        {
            // Preserve allocator ownership so a departed car's actuator is released.
            if (Control* dying = key in by_target)
            {
                if (dying.current_setpoint == dying.current_setpoint && dying.partner !is null)
                {
                    if (Control* actuator = dying.partner.get.id in by_owner)
                    {
                        if (actuator.current_setpoint != actuator.current_setpoint)
                        {
                            actuator.current_setpoint = dying.current_setpoint;
                            actuator.last_transition = dying.last_transition;
                            actuator.last_on = dying.last_on;
                        }
                    }
                }
            }
            by_target.remove(key);
        }
    }

private:
    void synthesize_graph_controls(ref TopologyGraph graph, ref ChargeSessionTracker sessions, ref Array!CID survivors)
    {
        foreach (link; graph.links[])
        {
            if (link.owner is null)
                continue;
            Control* actuator = link.owner ? link.owner.id in by_owner : null;
            if (actuator is null)
                continue;

            // Only the delivery side identifies the vehicle controlled by this actuator.
            Bus* far;
            if (link.port_b !is null && link.port_b.role == PortRole.car)
                far = link.b;
            else if (link.port_a !is null && link.port_a.role == PortRole.car)
                far = link.a;
            if (far is null)
                continue;

            foreach (p; far.ports[])
            {
                Appliance target = p.owner;
                if (target is null || target is link.owner)
                    continue;
                if (!is_vehicle_target(target))
                    continue;
                if (target.id in by_owner)
                    continue;

                Control synth = *actuator;
                synth.owner = target;
                synth.partner = link.owner;
                synth.state_e = null;
                synth.enable_e = null;

                Component target_state = target.state_ref;
                if (target_state is null)
                    target_state = target.device_ref;

                if (target_state !is null)
                {
                    synth.state_e = pick_state_element(target_state);
                    synth.enable_e = pick_enable_element(target_state);
                }
                if (synth.state_e is null)
                    synth.state_e = sessions.soc_floor_element(target);
                if (synth.state_e is null)
                    synth.state_e = actuator.state_e;
                if (synth.enable_e is null)
                    synth.enable_e = actuator.enable_e;

                if (Control* existing = target.id in by_target)
                {
                    synth.last_transition = existing.last_transition;
                    synth.current_setpoint = existing.current_setpoint;
                }

                by_target.replace(target.id, synth.move);
                survivors ~= target.id;
            }
        }
    }

    bool is_vehicle_target(Appliance a)
    {
        return a.kind == "car" || a.kind == "vehicle" || a.vin.length != 0;
    }

    Component find_actuator_in(Component root)
    {
        if (root is null)
            return null;
        if (root.template_[] == "PowerControl" || is_switch(root))
            return root;
        if (Component pc = root.find_first_component_by_template_recursive("PowerControl"))
            return pc;
        if (Component sw = root.find_first_component_by_template_recursive("Switch"))
            return sw;
        return root.find_first_component_by_template_recursive("Light");
    }

    void synthesize(Appliance owner, Component source, ref ChargeSessionTracker sessions, ref Control ctl)
    {
        ctl.owner = owner;
        ctl.source = source;

        Component c = source;
        while (c !is null && !c.is_device)
            c = c.parent;
        ctl.device = cast(Device)c;

        if (is_switch(source))
            populate_from_switch(ctl, source);
        else
            populate_from_power_control(ctl, source);

        if (owner.state_ref !is null)
            ctl.state_e = pick_state_element(owner.state_ref);
        if (ctl.state_e is null && owner.device_ref !is null)
            ctl.state_e = pick_state_element(owner.device_ref);
        if (ctl.state_e is null)
            ctl.state_e = sessions.soc_floor_element(owner);
    }

    void populate_from_power_control(ref Control ctl, Component pc)
    {
        ctl.kind_e              = pc.find_element("kind");
        ctl.direction_e         = pc.find_element("direction");
        ctl.unit_e              = pc.find_element("unit");

        ctl.setpoint_e              = pc.find_element("setpoint");
        ctl.enable_e              = pc.find_element("enable");

        ctl.min_e               = pc.find_element("min");
        ctl.max_e               = pc.find_element("max");
        ctl.step_e              = pc.find_element("step");
        ctl.nameplate_power_e   = pc.find_element("nameplate_power");

        ctl.min_on_time_e       = pc.find_element("min_on_time");
        ctl.min_off_time_e      = pc.find_element("min_off_time");
        ctl.min_dwell_e         = pc.find_element("min_dwell");

        ctl.max_cycles_per_hour_e = pc.find_element("max_cycles_per_hour");
        ctl.can_disable_e         = pc.find_element("can_disable");
    }

    void populate_from_switch(ref Control ctl, Component sw)
    {
        ctl.direction_e         = sw.find_element("direction");
        ctl.nameplate_power_e   = sw.find_element("nameplate_power");

        ctl.min_on_time_e       = sw.find_element("min_on_time");
        ctl.min_off_time_e      = sw.find_element("min_off_time");
        ctl.min_dwell_e         = sw.find_element("min_dwell");

        ctl.max_cycles_per_hour_e = sw.find_element("max_cycles_per_hour");
        ctl.can_disable_e         = sw.find_element("can_disable");

        ctl.enable_e = sw.find_element("switch");
    }

    Element* pick_state_element(Component c)
    {
        if (c is null)
            return null;
        if (Element* e = template_state_element(c))
            return e;
        foreach (name; ["soc", "state", "temperature", "temp"])
            if (Element* e = c.find_element(name))
                return e;
        foreach (name; ["Battery", "WaterHeater"])
            if (Component t = c.find_first_component_by_template_recursive(name))
                if (Element* e = template_state_element(t))
                    return e;
        return null;
    }

    Element* template_state_element(Component c)
    {
        if (c.template_[] == "Battery")
        {
            if (Element* e = c.find_element("soc"))
                return e;
            return c.find_element("state");
        }
        if (c.template_[] == "WaterHeater")
            return c.find_element("temperature");
        return null;
    }

    Element* pick_enable_element(Component c)
    {
        if (c is null)
            return null;
        foreach (name; ["charging", "enable", "enabled", "switch", "on"])
            if (Element* e = c.find_element(name))
                return e;
        return null;
    }
}


private:

bool is_switch(const Component c)
    => c.template_[] == "Switch" || c.template_[] == "Light";

// Scalar comparisons use SI base units regardless of device storage scale.
float read_float(const(Element)* e)
{
    if (e is null || !e.value.isNumber)
        return float.nan;
    return cast(float)e.normalised_value();
}

VarQuantity read_quantity(const(Element)* e)
{
    if (e is null || !e.value.isNumber)
        return VarQuantity.nan;
    return e.value.asQuantity();
}

Duration read_duration(const(Element)* e)
{
    if (e is null || !e.value.isNumber)
        return Duration.zero;
    // Bare duration constants are already seconds; typed values normalise to them.
    return seconds(cast(long)e.normalised_value());
}


unittest
{
    import urt.mem : alloc, free;
    import urt.si.quantity : Quantity;
    import urt.si.unit : KilowattHour, Percent;
    import manager.series : register_value_format;
    import apps.energy.model : absf;

    alias Energy = Quantity!(float, KilowattHour);

    DeviceTable devices;
    Device energy, evse_device, car_device;
    Element* counter;
    {
        DeviceBuilder b = devices.create("session-energy");
        energy = b.device;
        b.component("vehicle");
    }
    scope(exit) free(energy);
    {
        DeviceBuilder b = devices.create("session-evse");
        evse_device = b.device;
        Component meter = b.component("grid", "EnergyMeter");
        counter = b.element(meter, "import", register_value_format!Energy());
        counter.value(Energy(100));
        b.element(b.component("control", "PowerControl"), "setpoint", register_value_format!float());
    }
    scope(exit) free(evse_device);

    Appliance evse = Collection!Appliance().alloc("session-evse");
    Collection!Appliance().add(evse);
    Appliance car = Collection!Appliance().alloc("session-car");
    Collection!Appliance().add(car);
    scope(exit)
    {
        Collection!Appliance().remove(car);
        free(car);
        Collection!Appliance().remove(evse);
        free(evse);
    }
    // device= resolves through g_app; vin= binds by id against the local table
    evse.kind("evse");
    evse.vin("session-evse");
    assert(evse.resolve_refs(devices));
    car.kind("car");
    car.vin("SESSIONVIN");
    car.capacity(50);

    TopologyGraph graph;
    scope(exit) graph.clear();
    Bus* site = graph.ensure_bus("site");
    Bus* plug = graph.ensure_bus("plug");
    Port* grid_side = graph.add_port(evse, site, PortRole.grid, FlowDomain.consume, evse_device.find_component("grid"), 0);
    Port* car_side = graph.add_port(evse, plug, PortRole.car, FlowDomain.supply, null, 0);
    graph.add_link(evse, site, plug, grid_side, car_side, 32);
    graph.add_port(car, plug, PortRole.connection, FlowDomain.consume, null, 0);
    graph.refresh();

    ChargeSessionTracker sessions;
    sessions.tick(energy, graph);
    counter.value(Energy(110));
    graph.refresh();
    sessions.tick(energy, graph);

    Element* floor = sessions.soc_floor_element(car);
    assert(floor && floor is energy.find_element("vehicle.SESSIONVIN.soc_floor"));
    assert(absf(read_in_unit(floor, Percent) - 17.6f) < 0.01f);
    assert(read_in_unit(energy.find_element("vehicle.SESSIONVIN.session_delivered"), KilowattHour) == 10);

    ControlRegistry registry = alloc!ControlRegistry();
    scope(exit) free(registry);
    registry.resync_all(graph, sessions);
    Control* composite = car.id in registry.by_target;
    assert(composite && composite.state_e is floor);

    {
        DeviceBuilder b = devices.create("SESSIONVIN");
        car_device = b.device;
        b.element(b.component(b.component("charge"), "control", "PowerControl"), "setpoint", register_value_format!float());
    }
    scope(exit) free(car_device);
    assert(car.resolve_refs(devices));
    registry.resync_all(graph, sessions);
    Control* direct = car.id in registry.by_owner;
    assert(direct && direct.state_e is floor);
}

unittest
{
    import urt.mem : alloc, free;
    import urt.si.quantity : Quantity;
    import urt.si.unit : Celsius, Percent;
    import manager.series : register_value_format;
    import apps.energy.policy : Goal, GoalKind, witness_element;

    alias Temp = Quantity!(float, Celsius);
    alias Soc = Quantity!(float, Percent);

    DeviceTable devices;
    Element*[3] temperature;
    Element* relay_switch;
    Element* soc;
    Device[4] dev;
    static immutable string[4] ids = ["witness-relay-hws", "witness-pc-hws", "witness-state-hws", "witness-bms"];
    foreach (i, id; ids[0 .. 3])
    {
        DeviceBuilder b = devices.create(id);
        dev[i] = b.device;
        Component tank = b.component("tank", "WaterHeater");
        b.element(tank, "state", register_value_format!float());
        temperature[i] = b.element(tank, "temperature", register_value_format!Temp());
        temperature[i].value(Temp(55));
        if (i == 1)
            b.element(b.component("control", "PowerControl"), "setpoint", register_value_format!float());
        else
        {
            Element* e = b.element(b.component("relay", "Switch"), "switch", register_value_format!bool());
            if (i == 0)
                relay_switch = e;
        }
    }
    {
        DeviceBuilder b = devices.create(ids[3]);
        dev[3] = b.device;
        soc = b.element(b.component(b.component("battery", "Port"), "store", "Battery"), "soc", register_value_format!Soc());
        soc.value(Soc(60));
        b.element(b.component("control", "PowerControl"), "setpoint", register_value_format!float());
    }
    scope(exit) foreach (d; dev) free(d);

    Appliance[4] app;
    foreach (i, id; ids)
    {
        app[i] = Collection!Appliance().alloc(id);
        Collection!Appliance().add(app[i]);
        app[i].vin(id);
    }
    scope(exit) foreach (a; app)
    {
        Collection!Appliance().remove(a);
        free(a);
    }
    app[2].state("witness-state-hws.tank");
    foreach (a; app)
        assert(a.resolve_refs(devices));

    TopologyGraph graph;
    ChargeSessionTracker sessions;
    ControlRegistry registry = alloc!ControlRegistry();
    scope(exit) free(registry);
    registry.resync_all(graph, sessions);

    Goal on = Goal(GoalKind.on);
    Goal temp = Goal(GoalKind.temp);
    Control* relay = app[0].id in registry.by_owner;
    assert(relay && relay.enable_e is relay_switch);
    assert(witness_element(on, relay) is relay_switch);
    assert(witness_element(temp, relay) is temperature[0]);
    foreach (i; 1 .. 3)
    {
        Control* c = app[i].id in registry.by_owner;
        assert(c && c.state_e is temperature[i]);
    }
    Control* bms = app[3].id in registry.by_owner;
    assert(bms && bms.state_e is soc);
}
