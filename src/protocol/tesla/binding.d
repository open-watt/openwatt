module protocol.tesla.binding;

import urt.log;
import urt.mem;
import urt.meta : AliasSeq;
import urt.si;
import urt.si.quantity;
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
import manager.plugin;
import manager.sample;
import manager.series;
import manager.series : Scalar;

import protocol.tesla;
import protocol.tesla.master;
import protocol.tesla.twc;

//version = DebugTWCBinding;

nothrow @nogc:


class TeslaTWCBinding : ProtocolBinding
{
    alias Properties = AliasSeq!(Prop!("master", master),
                                 Prop!("slave_id", slave_id));
nothrow @nogc:

    ~this() {}

    enum type_name = "twc-binding";
    enum path = "/binding/tesla/twc";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!TeslaTWCBinding, id, flags);
        _quiet_limit = 30.seconds;
    }

    final inout(TeslaTWCMaster) master() inout pure
        => _master;
    final void master(TeslaTWCMaster value)
    {
        if (_master.get is value)
            return;
        detach();
        _master = value;
        mark_set!(typeof(this), "master")();
        restart();
    }

    final ushort slave_id() const pure
        => _slave_id;
    final void slave_id(ushort value)
    {
        if (_slave_id == value)
            return;
        detach();
        _slave_id = value;
        mark_set!(typeof(this), "slave_id")();
        restart();
    }

    final override bool validate() const pure
    {
        return !_device.empty && _slave_id != 0 && _master !is null;
    }

    override CompletionStatus startup()
    {
        TeslaTWCMaster m = _master.get;
        if (!m || !m.running)
            return CompletionStatus.continue_;

        CompletionStatus materialised = materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;

        TeslaTWCMaster.Charger* charger = m.adopt(_slave_id, this);
        if (!charger)
        {
            _fail_reason = "charger already has a binding";
            return CompletionStatus.error;
        }
        _master.subscribe(&master_state_change);
        foreach (i; controls)
            if (Element* e = _elements[i])
            {
                if (e.has_value)
                {
                    Variant value = e.record_value();
                    apply_control(e, value);
                }
                e.subscribe(&on_control_change);
            }
        _subscribed = true;

        // these are not sent again, so publish what arrived before we were bound
        Push known = Push.vehicle;
        if (charger.link_ready_at != SysTime())
            known |= Push.link_ready;
        if (charger.flags & 4)
            known |= Push.serial;
        push_samples(*charger, known);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        detach();
        _elements[] = null;
        _built = false;
        return super.shutdown();
    }

package:
    final void refresh_access(bool writable)
    {
        if (!_built)
            return;
        Access access = writable ? Access.read_write : Access.read;
        foreach (i; controls)
            _bound_device.set_binding_access(this, _elements[i], access);
    }

    // the elements a wire event can move; a push covers only the groups the master says changed
    enum Push : ubyte
    {
        none = 0,
        heartbeat = 1,
        charge_info = 2,
        link_ready = 4,
        serial = 8,
        vehicle = 16,
        offer = 32,
        accepted = 64,
        current = 128,
    }

    void heard()
        => note_activity();

    final void push_samples(ref TeslaTWCMaster.Charger charger, Push groups)
    {
        SysTime timestamp = getSysTime();
        CommitScope commit = open_commit();

        foreach (i, ref sample; samples)
        {
            Element* e = _elements[i];
            if (!e || !(sample.groups & groups))
                continue;

            const(void)[] record = (cast(const(void)*)&charger + sample.offset)[0 .. sample.size];
            if (sample.format == Format.text)
            {
                const(char)[] text = cast(const(char)[])record;
                if (sample.groups == Push.vehicle && (charger.flags & 0xF0) != 0xF0)
                {
                    if (!e.has_value)
                        continue;
                    text = "";
                }
                e.write_sample(text, timestamp);
                continue;
            }

            // what the charger announced is as old as the announcement
            SysTime sampled = sample.groups == Push.link_ready ? charger.link_ready_at : timestamp;
            Subscriber who;
            if (i == setpoint)
            {
                // only a starting point; from then on the setpoint belongs to whoever writes it
                if (e.record_update() != SysTime())
                    continue;
                who = &on_control_change;
            }
            FormatId format = _formats[sample.format];
            if (e.format == format)
                e.write_record(record, sampled, who);
            else
                e.value(box_record(record.ptr, *format_info(format)), sampled, who);
        }
    }

protected:
    override CompletionStatus materialise()
    {
        if (_built)
            return CompletionStatus.complete;

        DeviceBuilder builder = g_app.devices.open(_device[]);
        Device device = builder.device;
        _bound_device = device;

        static immutable components = make_table!([
            "info", "DeviceInfo",
            "status", "DeviceStatus",
            "evse", "EVSE",
            "grid", "Port",
            "car", "Port",
            "grid.control", "PowerControl",
            "grid.meter", "EnergyMeter",
        ]);
        static immutable constants = make_table!([
            "info.type", "evse",
            "info.name", "Tesla Wall Charger Gen2",
            "grid.role", "grid",
            "grid.flow", "consume",
            "car.role", "car",
            "car.flow", "supply",
            "grid.control.kind", "continuous",
            "grid.control.direction", "consume",
            "grid.control.unit", "A",
            "grid.meter.type", "three-phase",
        ]);
        foreach (i; 0 .. components.length / 2)
            builder.component(components[i * 2][], components[i * 2 + 1][]);
        foreach (i; 0 .. constants.length / 2)
            builder.constant(constants[i * 2][], constants[i * 2 + 1][]);
        builder.constant("status.address", slave_id);
        builder.constant("grid.control.step", CentiAmps(100));
        builder.constant("grid.control.min", CentiAmps(500));
        builder.constant("grid.control.can_disable", false);
        add_samples(builder);
        add_circuit_alias(builder, _elements[vin]);

        _built = true;
        refresh_access(_master && _master.has_agency);
        builder.commit();
        device.notify(ComponentEvent.materialised);
        return CompletionStatus.complete;
    }

    final void add_samples(ref DeviceBuilder builder)
    {
        register_formats();
        foreach (i, ref sample; samples)
            _elements[i] = bind_element(builder, builder.device, sample_paths[i][], _formats[sample.format], Access.read);
    }

private:

    alias Charger = TeslaTWCMaster.Charger;

    enum Format : ubyte
    {
        amps,
        limit,
        volts,
        watts,
        energy,
        charger_state,
        twc_state,
        text
    }

    // an element and the charger field it publishes
    struct Sample
    {
        Format format;
        Push groups;    // none for an element we only read
        ubyte offset;
        ubyte size;
    }

    static Sample sample(string field, size_t index = 0)(Format format, Push groups)
    {
        alias T = typeof(__traits(getMember, Charger, field));
        static if (is(T == ushort[3]))
            enum size = ushort.sizeof;
        else
            enum size = T.sizeof;
        enum offset = __traits(getMember, Charger, field).offsetof + index * size;
        static assert(offset <= ubyte.max && size <= ubyte.max);
        return Sample(format, groups, offset, size);
    }

    static immutable sample_paths = make_table!([
        "info.serial_number",
        "status.lifetime_energy",
        "status.vin",
        "evse.state",
        "evse.twc_state",
        "grid.control.setpoint",
        "grid.control.cap",
        "grid.control.max",
        "grid.control.allocated",
        "grid.control.accepted",
        "grid.meter.voltage1",
        "grid.meter.voltage2",
        "grid.meter.voltage3",
        "grid.meter.current",
        "grid.meter.power1",
        "grid.meter.power2",
        "grid.meter.power3",
        "grid.meter.power",
        "grid.meter.import",
    ]);

    // in the order of sample_paths
    static immutable Sample[sample_paths.length] samples = [
        sample!"serial_number"(Format.text, Push.serial),
        sample!"lifetime_energy"(Format.energy, Push.charge_info),
        sample!"vin"(Format.text, Push.vehicle),
        sample!"status"(Format.charger_state, Push.heartbeat),
        sample!"state"(Format.twc_state, Push.heartbeat),
        sample!"target_current"(Format.amps, Push.link_ready),
        Sample(Format.limit, Push.none),
        sample!"device_max_current"(Format.amps, Push.link_ready),
        sample!"offered_current"(Format.amps, Push.offer),
        sample!"charge_current_target"(Format.amps, Push.accepted),
        sample!("voltage", 0)(Format.volts, Push.charge_info),
        sample!("voltage", 1)(Format.volts, Push.charge_info),
        sample!("voltage", 2)(Format.volts, Push.charge_info),
        sample!"current"(Format.amps, Push.current),
        sample!("power", 0)(Format.watts, Push.charge_info),
        sample!("power", 1)(Format.watts, Push.charge_info),
        sample!("power", 2)(Format.watts, Push.charge_info),
        sample!"total_power"(Format.watts, Push.charge_info),
        sample!"lifetime_energy"(Format.energy, Push.charge_info),
    ];

    enum size_t vin = sample_paths.find_first("status.vin");
    enum size_t setpoint = sample_paths.find_first("grid.control.setpoint");
    enum size_t cap = sample_paths.find_first("grid.control.cap");
    static immutable ubyte[2] controls = [setpoint, cap];

    __gshared FormatId[Format.max + 1] _formats;

    ushort _slave_id;

    ObjectRef!TeslaTWCMaster _master;

    bool _subscribed;
    bool _built;

    Element*[samples.length] _elements;

    static void register_formats()
    {
        DataFormat limit = DataFormat(ValueType.u16, SeriesKind.held, ScaledUnit(Ampere, -2));
        Constraint constraint;
        constraint.check_fn = &check_current_limit;
        limit.constraint = register_constraint(constraint);

        _formats[Format.amps] = register_value_format!CentiAmps();
        _formats[Format.limit] = register_format(limit);
        _formats[Format.volts] = register_format(DataFormat(ValueType.u16, SeriesKind.held, ScaledUnit(Volt)));
        _formats[Format.watts] = register_format(DataFormat(ValueType.u16, SeriesKind.held, ScaledUnit(Watt)));
        _formats[Format.energy] = register_format(DataFormat(ValueType.u64, SeriesKind.held, WattHour));
        _formats[Format.charger_state] = register_value_format!(TeslaTWCMaster.ChargerState)();
        _formats[Format.twc_state] = register_value_format!TWCState();
        _formats[Format.text] = register_value_format!String();
    }

    static void add_circuit_alias(ref DeviceBuilder builder, Element* vin)
    {
        Element* circuit = builder.element("car.circuit", vin.format);
        circuit.access = Access.read;
        circuit.sampling_mode = SamplingMode.dependent;
        foreach (ref computation; builder.device.computations)
            if (computation.kind == ComputationKind.alias_ && computation.target is circuit)
                return;

        Computation computation;
        computation.kind = ComputationKind.alias_;
        computation.device = builder.device;
        computation.target = circuit;
        computation.link = g_app.create_link(circuit, null, vin, null, true);
        computation.bound = true;
        builder.device.computations ~= computation;
    }

    static const(char)[] check_current_limit(ref const Scalar value, ref const DataFormat format)
        => value.u != 0 && value.u < TeslaTWCMaster.Charger.min_current ? "TWC current limit must be zero (no cap) or at least 5A" : null;

    void detach()
    {
        if (_subscribed)
        {
            _master.unsubscribe(&master_state_change);
            foreach (i; controls)
                if (Element* e = _elements[i])
                    e.unsubscribe(&on_control_change);
            _subscribed = false;
        }
        if (TeslaTWCMaster m = _master.get)
            m.detach(_slave_id, this);
    }

    void master_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            set_device_online(false);
            restart();
        }
    }

    void on_control_change(ref const SampleUpdate update)
    {
        if (_master && _master.has_agency && update.value_ready)
            apply_control(update.element, update.value);
    }

    void apply_control(const(Element)* e, ref const Variant value)
    {
        ushort current = (cast(CentiAmps)value.asQuantity()).value;
        if (e is _elements[setpoint])
            _master.set_target_current(_slave_id, current);
        else
            _master.set_cap(_slave_id, current);
        version (DebugTWCBinding)
            log.trace("set ", e.id[], ": ", current);
    }
}

unittest
{
    import urt.endian;
    import urt.mem : free;

    import manager.system : node_id;

    import protocol.tesla.iface : TWCFrame;
    import router.iface : BaseInterface, MessageCallback;
    import router.iface.packet : Packet, QueuePolicy, StackPacket, packet_free;

    static class TestBinding : TeslaTWCBinding
    {
    nothrow @nogc:

        ~this() {}
        DeviceTable* fixtures;
        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(id, flags); }
        void attach_device(Device device) { _bound_device = device; }
        void step() { set_state(State.starting); }
        override CompletionStatus materialise()
        {
            DeviceBuilder builder = fixtures.open(_device[]);
            _bound_device = builder.device;
            add_samples(builder);
            _built = true;
            return CompletionStatus.complete;
        }
    }
    TestBinding binding = alloc!TestBinding(CID(1));
    scope(exit) free(binding);
    alias Format = TeslaTWCBinding.Format;
    TeslaTWCBinding.register_formats();
    foreach (i, ref sample; TeslaTWCBinding.samples)
        if (sample.groups && sample.format != Format.text)
            assert(sample.size == format_info(TeslaTWCBinding._formats[sample.format]).stride, TeslaTWCBinding.sample_paths[i][]);
    const(DataFormat)* format = format_info(TeslaTWCBinding._formats[Format.limit]);
    foreach (ushort current; [ushort(0), ushort(500), ushort(2500)])
    {
        Scalar value = Scalar.of(current);
        assert(format.constraint.check(value, *format) is null);
    }
    Scalar below_floor = Scalar.of(ushort(300));
    assert(format.constraint.check(below_floor, *format).length);

    alias Push = TeslaTWCBinding.Push;
    Element[6] elements;
    foreach (i, path; ["grid.control.setpoint", "grid.control.max", "grid.control.allocated",
                       "grid.control.accepted", "grid.meter.current", "status.vin"])
    {
        size_t sample = TeslaTWCBinding.sample_paths.find_first(path);
        elements[i].format = TeslaTWCBinding._formats[TeslaTWCBinding.samples[sample].format];
        binding._elements[sample] = &elements[i];
    }
    TeslaTWCMaster.Charger charger;
    binding.push_samples(charger, cast(Push)(Push.heartbeat | Push.vehicle));
    foreach (ref element; elements)
        assert(!element.has_value && element.record_update() == SysTime());

    charger.link_ready_at = from_unix_time_ns(1_000_000);
    charger.device_max_current = 3200;
    charger.target_current = 2800;
    binding.push_samples(charger, Push.link_ready);
    assert((cast(CentiAmps)elements[0].record_value().asQuantity()).value == 2800);
    assert((cast(CentiAmps)elements[1].record_value().asQuantity()).value == 3200);
    foreach (ref element; elements[2 .. $])
        assert(!element.has_value);

    binding.push_samples(charger, cast(Push)(Push.accepted | Push.current));
    assert(elements[3].has_value && (cast(CentiAmps)elements[3].record_value().asQuantity()).value == 0);
    assert(elements[4].has_value && (cast(CentiAmps)elements[4].record_value().asQuantity()).value == 0);
    charger.offered_current = 500;
    binding.push_samples(charger, Push.offer);
    assert((cast(CentiAmps)elements[2].record_value().asQuantity()).value == 500);

    charger.flags = 0xF0;
    charger.vin[] = "5YJ3E1EA7KF000001"[];
    binding.push_samples(charger, Push.vehicle);
    assert(elements[5].record_value().asString == charger.vin[]);
    charger.flags = 0;
    binding.push_samples(charger, Push.vehicle);
    assert(elements[5].has_value && elements[5].text_value.empty);

    DeviceTable table;
    DeviceBuilder access_builder = table.create("twc-access-device");
    Device device = access_builder.device;
    scope(exit) free(device);
    binding.attach_device(device);
    binding._built = true;
    binding._elements[TeslaTWCBinding.setpoint] = access_builder.element("setpoint", register_value_format!int());
    binding._elements[TeslaTWCBinding.cap] = access_builder.element("cap", register_value_format!int());
    access_builder.commit();
    foreach (element; [binding._elements[TeslaTWCBinding.setpoint], binding._elements[TeslaTWCBinding.cap]])
        device.attach_binding(binding, element, Access.read);
    foreach (active; [false, true, false, true])
    {
        binding.refresh_access(active);
        assert(binding._elements[TeslaTWCBinding.setpoint].access == (active ? Access.read_write : Access.read));
        assert(binding._elements[TeslaTWCBinding.cap].access == binding._elements[TeslaTWCBinding.setpoint].access);
    }

    static final class TestInterface : BaseInterface
    {
        enum type_name = "twc-replay-test-interface";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TestInterface, id, flags); }
        void start() { set_state(State.running); }
        void receive(const(Packet)* packet) { fire_subscribers(packet); }
        override CompletionStatus startup() => CompletionStatus.complete;
        override int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null)
        {
            packet_free(packet);
            return 0;
        }
    }

    static final class TestMaster : TeslaTWCMaster
    {
    nothrow @nogc:

        ~this() {}
        this(CID id) { super(id); }
        CompletionStatus listen() => super.startup();
        void start() { set_state(State.running); }
        void stop() { set_state_deferred(State.stopping); }
        override CompletionStatus shutdown() => CompletionStatus.complete;
    }
    TestMaster master = alloc!TestMaster(Collection!TeslaTWCMaster().allocate_id("twc-binding-lifecycle"));
    Collection!TeslaTWCMaster().add(master);
    TestInterface iface = Collection!TestInterface().alloc("twc-binding-interface");
    Collection!TestInterface().add(iface);
    iface.start();
    master.iface = iface;
    assert(master.listen() == CompletionStatus.continue_);
    TestBinding live = alloc!TestBinding(Collection!TeslaTWCBinding().allocate_id("twc-binding-live"), ObjectFlags.dynamic);
    Collection!TeslaTWCBinding().add(live);
    Device lifecycle_device = table.create("twc-binding-device").device;
    scope(exit) free(lifecycle_device);
    live.fixtures = &table;
    live.master = master;
    live.slave_id = 123;
    live.device = "twc-binding-device".make_string();
    master.start();

    ubyte[15] message;
    message[0 .. 2] = ushort(0xFDE2).nativeToBigEndian;
    message[2 .. 4] = ushort(123).nativeToBigEndian;
    StackPacket packet;
    MonoTime announced_at = getTime() - 1.seconds;
    ref TWCFrame announced = packet.init!TWCFrame(message[], announced_at);
    announced.src = 123;
    announced.dst = TWCFrame.broadcast;
    iface.receive(&packet.packet);
    TeslaTWCMaster.Charger* discovered = master.find_charger(123);
    assert(!live.running && discovered && !discovered.binding);

    live.step();
    assert(live.running && live._subscribed);
    Element* maximum = lifecycle_device.find_element("grid.control.max");
    Element* accepted = lifecycle_device.find_element("grid.control.accepted");
    assert(maximum && maximum.has_value && (cast(CentiAmps)maximum.record_value().asQuantity()).value == 0);
    assert(maximum.record_update() == cast(SysTime)announced_at);
    assert(live._elements[TeslaTWCBinding.setpoint].has_value && live._elements[TeslaTWCBinding.setpoint].record_update() == maximum.record_update());
    assert((cast(CentiAmps)live._elements[TeslaTWCBinding.setpoint].record_value().asQuantity()).value == 0);
    assert(accepted && !accepted.has_value);

    // only a heartbeat tells the state
    iface.receive(&packet.packet);
    assert(!lifecycle_device.find_element("evse.state").has_value && !lifecycle_device.find_element("evse.twc_state").has_value);

    ushort master_address = cast(ushort)node_id();
    if (master_address == 0 || master_address == TWCFrame.broadcast)
        master_address = 0x7777;
    message[0 .. 2] = ushort(0xFDE0).nativeToBigEndian;
    message[4 .. 6] = master_address.nativeToBigEndian;
    message[6] = TWCState.Charging;
    message[7 .. 9] = ushort(1200).nativeToBigEndian;
    ref TWCFrame heartbeat = packet.init!TWCFrame(message[]);
    heartbeat.src = 123;
    heartbeat.dst = master_address;
    iface.receive(&packet.packet);
    assert(accepted.has_value && (cast(CentiAmps)accepted.record_value().asQuantity()).value == 1200);
    assert(maximum.record_update() == cast(SysTime)announced_at);

    assert(!live._elements[TeslaTWCBinding.cap].has_value);
    live._elements[TeslaTWCBinding.cap].value(CentiAmps(0));
    assert(live._elements[TeslaTWCBinding.cap].has_value);
    lifecycle_device.set_online(cast(void*)live, true);
    master.stop();
    iface.destroy();
    Collection!BaseInterface().update_all();
    assert(!live.running && !live._subscribed);
    assert(lifecycle_device.online_status == OnlineStatus.offline);
    assert(Collection!TeslaTWCBinding().get("twc-binding-live") is live);
    foreach (provider; lifecycle_device.bindings)
        assert(provider !is live);
    lifecycle_device.find_element("grid.control.setpoint").invalidate();
    lifecycle_device.find_element("grid.control.cap").invalidate();
    master.set_target_current(123, 2800);
    master.set_cap(123, 2000);
    TeslaTWCMaster.Charger* unbound = master.find_charger(123);
    unbound.serial_number[] = "A12B3456780";
    unbound.vin[] = "7SAYGDEE2PA000002";
    unbound.flags |= 0xF4;
    master.start();
    live.step();
    assert(live.running && live._subscribed);
    assert(lifecycle_device.find_element("info.serial_number").record_value().asString == "A12B3456780");
    assert(lifecycle_device.find_element("status.vin").record_value().asString == "7SAYGDEE2PA000002");
    assert(master.find_charger(123).target_current == 2800);
    assert(master.find_charger(123).specified_max_current == 2000);

    TeslaTWCMaster.Charger full;
    full.link_ready_at = getSysTime();
    full.lifetime_energy = 123_456_000;
    full.offered_current = 2400;
    full.device_max_current = 3200;
    full.charge_current_target = 2300;
    full.current = 2200;
    full.total_power = 15_300;
    full.voltage = [231, 232, 233];
    full.power = [5082, 5104, 5126];
    full.serial_number[] = "A12B3456789";
    full.vin[] = "5YJ3E1EA7KF000001";
    full.flags = 0xF0;
    full.set_state(TWCState.Charging, 2300);
    live.push_samples(full, cast(Push)0xFF);
    static struct Expected
    {
        string path;
        uint value;
    }
    foreach (expected; [
        Expected("status.lifetime_energy", 123_456_000), Expected("grid.meter.import", 123_456_000),
        Expected("grid.control.max", 3200), Expected("grid.control.allocated", 2400), Expected("grid.control.accepted", 2300),
        Expected("grid.meter.current", 2200), Expected("grid.meter.power", 15_300),
        Expected("grid.meter.voltage1", 231), Expected("grid.meter.voltage2", 232), Expected("grid.meter.voltage3", 233),
        Expected("grid.meter.power1", 5082), Expected("grid.meter.power2", 5104), Expected("grid.meter.power3", 5126)])
    {
        Element* e = lifecycle_device.find_element(expected.path);
        assert(e && cast(uint)e.record_value().asQuantity().value == expected.value, expected.path);
    }
    assert(lifecycle_device.find_element("evse.state").latest_record.u == TeslaTWCMaster.ChargerState.charging);
    assert(lifecycle_device.find_element("evse.twc_state").latest_record.u == TWCState.Charging);
    assert(lifecycle_device.find_element("info.serial_number").record_value().asString == "A12B3456789");
    assert(lifecycle_device.find_element("status.vin").record_value().asString == "5YJ3E1EA7KF000001");
    // the setpoint stays with whoever wrote it
    Element* chosen = lifecycle_device.find_element("grid.control.setpoint");
    chosen.value(CentiAmps(1600));
    full.link_ready_at = getSysTime();
    full.target_current = 900;
    live.push_samples(full, Push.link_ready);
    assert((cast(CentiAmps)chosen.record_value().asQuantity()).value == 1600);

    master.destroy();
    assert(Collection!TeslaTWCBinding().get("twc-binding-live") is null);
    assert(!live._subscribed);
    assert(table.find("twc-binding-device", 0) is lifecycle_device);
    foreach (provider; lifecycle_device.bindings)
        assert(provider !is live);
}
