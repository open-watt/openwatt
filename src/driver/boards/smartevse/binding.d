module driver.boards.smartevse.binding;

version (SmartEVSE):

import urt.mem.alloc : alloc;
import urt.meta : AliasSeq;
import urt.si.quantity : Quantity;
import urt.si.unit : Celsius, ScaledUnit, Volt;
import urt.string;
import urt.time : getSysTime, SysTime;

import manager : g_app;
import manager.base : ActiveObject, CompletionStatus, ObjectFlags, ObjectRef, Prop, StateSignal;
import manager.binding : ProtocolBinding;
import manager.collection : CID, collection_type_info;
import manager.component : Component, ComponentEvent;
import manager.device : Device, DeviceBuilder;
import manager.element : Access, Element, SampleUpdate, SamplingMode;
import manager.series : DataFormat, SeriesKind, ValueType, register_format, register_value_format;

import driver.boards.smartevse : DeciAmps, SmartEVSE, SmartEVSEADCCalibration,
                                SmartEVSEButton, SmartEVSEChange, SmartEVSEContactor2Mode,
                                SmartEVSEPilot, SmartEVSEState;
version (display_st7565) import driver.boards.smartevse.st7565 : display_height, display_width;

nothrow @nogc:


alias DegreesC = Quantity!(short, Celsius);
alias MilliVolts = Quantity!(uint, ScaledUnit(Volt, -3));

class SmartEVSEBinding : ProtocolBinding
{
    alias Properties = AliasSeq!(Prop!("evse", evse));
nothrow @nogc:

    ~this() {}

    enum type_name = "smartevse-binding";
    enum path = "/binding/smartevse";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!SmartEVSEBinding, id, flags);
    }

    final inout(SmartEVSE) evse() inout pure
        => _evse.get;

    final void evse(SmartEVSE value)
    {
        if (_evse.get is value)
            return;
        unsubscribe();
        _evse = value;
        mark_set!(typeof(this), "evse")();
        restart();
    }

    final override bool validate() const pure
        => _evse.get !is null && !_device.empty;

    override CompletionStatus startup()
    {
        CompletionStatus materialised = materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;

        SmartEVSE hardware = _evse.get;
        if (!hardware)
            return CompletionStatus.continue_;

        hardware.subscribe_changes(&hardware_changed);
        hardware.subscribe(&hardware_state_changed);
        subscribe_elements();
        _subscribed = true;

        publish(SmartEVSEChange.all);
        publish_online();
        _device_instance.notify(ComponentEvent.materialised);
        return CompletionStatus.complete;
    }

    version (unittest)
    package void publish_pp_for_test(SmartEVSE hardware, Element* bound, Element* cable)
    {
        _evse = hardware;
        _control_max = bound;
        _pp_max_current = cable;
        publish(SmartEVSEChange.pp_max_current);
    }

    override CompletionStatus shutdown()
    {
        unsubscribe();
        if (_device_instance)
            set_device_online(false);
        _built = false;
        return super.shutdown();
    }

protected:

    override CompletionStatus materialise()
    {
        if (_built)
            return CompletionStatus.complete;

        DeviceBuilder builder = g_app.devices.open(_device[]);
        _device_instance = builder.device;
        _bound_device = _device_instance;

        Component info = builder.component("info", "DeviceInfo");
        builder.constant(info, "type", "evse");
        builder.constant(info, "name", "SmartEVSE v3.0");

        builder.component("status", "DeviceStatus");

        Component grid = builder.component("grid", "Port");
        builder.constant(grid, "role", "parent");
        builder.constant(grid, "flow", "consume");

        Component control = builder.component(grid, "control", "PowerControl");
        builder.constant(control, "kind", "continuous");
        builder.constant(control, "direction", "consume");
        builder.constant(control, "unit", "A");
        builder.constant(control, "min", DeciAmps(60));
        builder.constant(control, "step", DeciAmps(10));
        builder.constant(control, "can_disable", true);
        _setpoint = add_element!DeciAmps(builder, control, "setpoint", Access.read_write);
        _control_max = add_element!DeciAmps(builder, control, "max");
        _enable = add_element!bool(builder, control, "enable", Access.read_write);

        Component car = builder.component("car", "Port");
        builder.constant(car, "role", "car");
        builder.constant(car, "flow", "supply");

        Component evse_status = builder.component("evse", "EVSE");
        _state = add_element!SmartEVSEState(builder, evse_status, "state", Access.read_write);
        _connected = add_element!bool(builder, evse_status, "connected");
        _temperature = add_element!DegreesC(builder, evse_status, "temp");
        _temperature_fault = add_element!bool(builder, evse_status, "temperature_fault");
        _rcm_fault = add_element!bool(builder, evse_status, "rcm_fault");

        Component config = builder.component("config", "Configuration");
        _max_current = add_element!DeciAmps(builder, config, "max_current", Access.read_write, SamplingMode.config);
        _max_temperature = add_element!DegreesC(builder, config, "max_temperature", Access.read_write, SamplingMode.config);
        _contactor2_mode = add_element!SmartEVSEContactor2Mode(builder, config, "contactor2_mode", Access.read_write, SamplingMode.config);

        Component diagnostic = builder.component("diagnostic", "SmartEVSEDiagnostics");
        _pilot = add_element!SmartEVSEPilot(builder, diagnostic, "pilot");
        _pwm = add_element!uint(builder, diagnostic, "pwm");
        _effective_current = add_element!DeciAmps(builder, diagnostic, "effective_current");
        _pp_max_current = add_element!DeciAmps(builder, diagnostic, "pp_max_current");
        _pilot_min = add_element!MilliVolts(builder, diagnostic, "pilot_min");
        _pilot_max = add_element!MilliVolts(builder, diagnostic, "pilot_max");
        _pp_voltage = add_element!MilliVolts(builder, diagnostic, "pp_voltage");
        _temperature_voltage = add_element!MilliVolts(builder, diagnostic, "temperature_voltage");
        _adc_calibration = add_element!SmartEVSEADCCalibration(builder, diagnostic, "adc_calibration");
        _rcm_input = add_element!bool(builder, diagnostic, "rcm_input");
        _activation_wait = add_element!ubyte(builder, diagnostic, "activation_wait");
        _activation_pulse = add_element!ubyte(builder, diagnostic, "activation_pulse");
        _contactor1 = add_element!bool(builder, diagnostic, "contactor1");
        _contactor2 = add_element!bool(builder, diagnostic, "contactor2");

        Component buttons = builder.component("buttons");
        _button_left = add_button(builder, buttons, "left");
        _button_middle = add_button(builder, buttons, "middle");
        _button_right = add_button(builder, buttons, "right");

        version (display_st7565)
        {
            Component display = builder.component("display", "Display");
            builder.constant(display, "width", display_width);
            builder.constant(display, "height", display_height);
            _backlight = add_element!bool(builder, display, "backlight", Access.read_write);
            _frame = add_blob(builder, display, "frame", Access.read_write);
        }

        g_app.request_rebind();
        builder.commit();
        _built = true;
        return CompletionStatus.complete;
    }

private:

    ObjectRef!SmartEVSE _evse;
    Device _device_instance;
    bool _built;
    bool _subscribed;

    Element* _setpoint;
    Element* _control_max;
    Element* _enable;
    Element* _state;
    Element* _connected;
    Element* _temperature;
    Element* _temperature_fault;
    Element* _rcm_fault;
    Element* _max_current;
    Element* _max_temperature;
    Element* _contactor2_mode;
    Element* _pilot;
    Element* _pwm;
    Element* _effective_current;
    Element* _pp_max_current;
    Element* _pilot_min;
    Element* _pilot_max;
    Element* _pp_voltage;
    Element* _temperature_voltage;
    Element* _adc_calibration;
    Element* _rcm_input;
    Element* _activation_wait;
    Element* _activation_pulse;
    Element* _contactor1;
    Element* _contactor2;
    Element* _button_left;
    Element* _button_middle;
    Element* _button_right;
    version (display_st7565)
    {
        Element* _backlight;
        Element* _frame;
    }

    Element* add_element(T)(ref DeviceBuilder b, Component parent, const(char)[] id, Access access = Access.read, SamplingMode mode = SamplingMode.report)
    {
        Element* element = bind_element(b, parent, id, register_value_format!T(), access);
        element.sampling_mode = mode;
        return element;
    }

    Element* add_blob(ref DeviceBuilder b, Component parent, const(char)[] id, Access access)
    {
        DataFormat format = DataFormat(ValueType.u8, SeriesKind.held);
        format.count = 0;
        Element* element = bind_element(b, parent, id, register_format(format), access);
        element.sampling_mode = SamplingMode.report;
        return element;
    }

    Element* add_button(ref DeviceBuilder b, Component parent, const(char)[] id)
    {
        Component button = b.component(parent, id, "Button");
        b.constant(button, "mode", "momentary");
        return add_element!bool(b, button, "state");
    }

    void subscribe_elements()
    {
        _setpoint.subscribe(&element_changed);
        _enable.subscribe(&element_changed);
        _state.subscribe(&element_changed);
        _max_current.subscribe(&element_changed);
        _max_temperature.subscribe(&element_changed);
        _contactor2_mode.subscribe(&element_changed);
        version (display_st7565)
        {
            _backlight.subscribe(&element_changed);
            _frame.subscribe(&element_changed);
        }
    }

    void unsubscribe()
    {
        if (!_subscribed)
            return;

        SmartEVSE hardware = _evse.get;
        if (hardware)
        {
            hardware.unsubscribe_changes(&hardware_changed);
            hardware.unsubscribe(&hardware_state_changed);
        }
        _setpoint.unsubscribe(&element_changed);
        _enable.unsubscribe(&element_changed);
        _state.unsubscribe(&element_changed);
        _max_current.unsubscribe(&element_changed);
        _max_temperature.unsubscribe(&element_changed);
        _contactor2_mode.unsubscribe(&element_changed);
        version (display_st7565)
        {
            _backlight.unsubscribe(&element_changed);
            _frame.unsubscribe(&element_changed);
        }

        _subscribed = false;
    }

    void hardware_changed(SmartEVSE, uint changes)
    {
        publish(changes);
    }

    void hardware_state_changed(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.destroyed)
        {
            restart();
            return;
        }
        publish_online();
    }

    void publish(uint changes)
    {
        SmartEVSE hardware = _evse.get;
        if (!hardware)
            return;

        auto timestamp = getSysTime();
        bool snapshot = changes == SmartEVSEChange.all;
        uint measurements = hardware.measurements;
        bool bound_changed = (changes & (SmartEVSEChange.max_current | SmartEVSEChange.pp_max_current)) != 0;
        changes &= ~SmartEVSEChange.measurements | measurements;
        if (changes & SmartEVSEChange.current)
            _setpoint.value(hardware.current, timestamp, &element_changed);
        if (bound_changed)
            _control_max.value(hardware.current_limit(), timestamp, &element_changed);
        if (changes & SmartEVSEChange.max_current)
            _max_current.value(hardware.max_current, timestamp, &element_changed);
        if (changes & SmartEVSEChange.pp_max_current)
            _pp_max_current.value(hardware.pp_max_current, timestamp, &element_changed);
        if (changes & SmartEVSEChange.stopped)
            _enable.value(!hardware.stopped, timestamp, &element_changed);
        if (changes & SmartEVSEChange.state)
            _state.value(hardware.state, timestamp, &element_changed);
        if (changes & SmartEVSEChange.pilot)
            _pilot.value(hardware.pilot, timestamp, &element_changed);
        if ((changes & (SmartEVSEChange.state | SmartEVSEChange.pilot))
            && (measurements & SmartEVSEChange.pilot))
            _connected.value(connected(hardware), timestamp, &element_changed);
        if (changes & SmartEVSEChange.pwm)
            _pwm.value(hardware.pwm, timestamp, &element_changed);
        if (changes & SmartEVSEChange.effective_current)
            _effective_current.value(hardware.effective_current, timestamp, &element_changed);
        if (changes & SmartEVSEChange.pilot_min_mv)
            _pilot_min.value(MilliVolts(hardware.pilot_min_mv), timestamp, &element_changed);
        if (changes & SmartEVSEChange.pilot_max_mv)
            _pilot_max.value(MilliVolts(hardware.pilot_max_mv), timestamp, &element_changed);
        if (changes & SmartEVSEChange.pp_mv)
            _pp_voltage.value(MilliVolts(hardware.pp_mv), timestamp, &element_changed);
        if (changes & SmartEVSEChange.temperature_mv)
            _temperature_voltage.value(MilliVolts(hardware.temperature_mv), timestamp, &element_changed);
        if (changes & SmartEVSEChange.temperature)
            _temperature.value(DegreesC(hardware.temperature), timestamp, &element_changed);
        if (changes & SmartEVSEChange.max_temperature)
            _max_temperature.value(DegreesC(hardware.max_temperature), timestamp, &element_changed);
        if (changes & SmartEVSEChange.temperature_fault)
            _temperature_fault.value(hardware.temperature_fault, timestamp, &element_changed);
        if (changes & SmartEVSEChange.rcm_input)
            _rcm_input.value(hardware.rcm_input, timestamp, &element_changed);
        if (changes & SmartEVSEChange.rcm_fault)
            _rcm_fault.value(hardware.rcm_fault, timestamp, &element_changed);
        if (changes & SmartEVSEChange.activation_wait)
            _activation_wait.value(hardware.activation_wait, timestamp, &element_changed);
        if (changes & SmartEVSEChange.activation_pulse)
            _activation_pulse.value(hardware.activation_pulse, timestamp, &element_changed);
        if (changes & SmartEVSEChange.contactor2_mode)
            _contactor2_mode.value(hardware.contactor2_mode, timestamp, &element_changed);
        if (changes & SmartEVSEChange.contactor1)
            _contactor1.value(hardware.contactor1, timestamp, &element_changed);
        if (changes & SmartEVSEChange.contactor2)
            _contactor2.value(hardware.contactor2, timestamp, &element_changed);
        if (changes & SmartEVSEChange.buttons)
        {
            ubyte pressed = hardware.buttons;
            _button_left.value((pressed & SmartEVSEButton.left) != 0, timestamp, &element_changed);
            _button_middle.value((pressed & SmartEVSEButton.middle) != 0, timestamp, &element_changed);
            _button_right.value((pressed & SmartEVSEButton.right) != 0, timestamp, &element_changed);
        }
        version (display_st7565)
        {
            if (changes & SmartEVSEChange.backlight)
                _backlight.value(hardware.backlight, timestamp, &element_changed);
            if (changes & SmartEVSEChange.frame)
                _frame.value(hardware.frame, timestamp, &element_changed);
        }

        if (snapshot)
            _adc_calibration.value(hardware.adc_calibration, timestamp, &element_changed);
    }

    void publish_online()
    {
        SmartEVSE hardware = _evse.get;
        bool online = hardware && hardware.running;
        auto timestamp = getSysTime();
        set_device_online(online);
        _enable.value(online && !hardware.stopped, timestamp, &element_changed);
    }

    bool connected(SmartEVSE hardware) const pure
    {
        final switch (hardware.pilot)
        {
            case SmartEVSEPilot.v3:
            case SmartEVSEPilot.v6:
            case SmartEVSEPilot.v9:
                return true;
            case SmartEVSEPilot.invalid:
            case SmartEVSEPilot.diode:
            case SmartEVSEPilot.v12:
            case SmartEVSEPilot.short_:
                return false;
        }
    }

    void element_changed(ref const SampleUpdate update)
    {
        if (!update.value_ready)
            return;
        SmartEVSE hardware = _evse.get;
        if (!hardware)
            return;

        const(char)[] error;
        uint restore;
        if (update.element is _setpoint)
        {
            hardware.current(cast(DeciAmps)update.value.asQuantity());
            restore = SmartEVSEChange.current;
        }
        else if (update.element is _enable)
        {
            error = update.value.asBool ? hardware.start_charging()
                                        : hardware.stop_charging();
            restore = SmartEVSEChange.stopped;
        }
        else if (update.element is _state)
        {
            error = hardware.state(cast(SmartEVSEState)update.value.asLong);
            restore = SmartEVSEChange.state | SmartEVSEChange.rcm_fault;
        }
        else if (update.element is _max_current)
        {
            hardware.max_current(cast(DeciAmps)update.value.asQuantity());
            restore = SmartEVSEChange.max_current | SmartEVSEChange.pp_max_current;
        }
        else if (update.element is _max_temperature)
        {
            hardware.max_temperature((cast(DegreesC)update.value.asQuantity()).value);
            restore = SmartEVSEChange.max_temperature;
        }
        else if (update.element is _contactor2_mode)
        {
            error = hardware.contactor2_mode(cast(SmartEVSEContactor2Mode)update.value.asLong);
            restore = SmartEVSEChange.contactor2_mode;
        }

        version (display_st7565)
        {
            if (update.element is _backlight)
            {
                hardware.backlight(update.value.asBool);
                restore = SmartEVSEChange.backlight;
            }
            else if (update.element is _frame)
            {
                if (!hardware.frame(update.value.asBuffer))
                    error = "frame must be the full panel image";
                restore = SmartEVSEChange.frame;
            }
        }

        if (error)
        {
            log.warning("SmartEVSE command rejected: ", error);
            publish(restore);
            if (update.element is _enable)
                publish_online();
        }
    }
}
