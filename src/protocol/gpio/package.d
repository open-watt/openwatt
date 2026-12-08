module protocol.gpio;

version (gpio):

import urt.atomic;
import urt.array : Array;
import urt.attribute : critical, isr_safe;
import urt.conv : parse_uint;
import urt.driver.adc;
import urt.driver.event;
import urt.driver.gpio;
import urt.driver.pwm;
import urt.driver.ws2812;
import urt.mem : alloc, free;
import urt.meta : AliasSeq;
import urt.result;
import urt.si.quantity : Quantity;
import urt.si.unit : Percent;
import urt.string;
import urt.time;
import urt.util : max;
import urt.variant : Variant;

import manager;
import manager.base;
import manager.binding;
import manager.collection;
import manager.component;
import manager.device;
import manager.element;
import manager.panel : ButtonEvent, Colour, LightEffect;
import manager.plugin;
import manager.reactor;

nothrow @nogc:


enum GpioKind : ubyte
{
    capture,
    button,
    switch_,
    light,
}

enum ActiveLevel : ubyte
{
    high,
    low,
}

enum PwmChannel : ubyte
{
    none,
    hardware,
    software,
}

enum LightDrive : ubyte
{
    io,
    ws2812,
}

private enum bool has_adc_buttons = num_adc > 0;

static if (has_adc_buttons)
{
    private struct AdcButtonUnit
    {
        Adc adc;
        uint channels;
    }

    private struct AdcButtonSource
    {
    nothrow @nogc:
        AdcButtonSource* next;
        GpioBinding buttons;
        AdcButtonUnit* unit;
        AdcInput input;
        ushort rate;

        static __gshared AdcButtonSource* sources;
        static __gshared AdcButtonUnit[num_adc] units;

        static bool add(GpioBinding button)
        {
            AdcButtonUnit* unit = &units[button._adc_unit];
            for (AdcButtonSource* source = sources; source; source = source.next)
            {
                if (source.unit != unit || source.input.channel != button._adc_channel)
                    continue;
                if (source.rate != button._adc_rate)
                {
                    button.log.error("ADC buttons sharing an input must use the same adc-rate");
                    return false;
                }
                source.insert(button);
                return true;
            }

            AdcButtonSource* source = alloc!AdcButtonSource();
            if (!source)
                return false;
            if (!unit.channels && !adc_open(unit.adc, AdcConfig(button._adc_unit)))
            {
                button.log.error("cannot open ADC unit ", button._adc_unit);
                free(source);
                return false;
            }
            if (!adc_input_open(unit.adc, source.input, AdcInputConfig(button._adc_channel, AdcAttenuation.db12, 12)))
            {
                button.log.error("cannot open ADC input ", button._adc_unit, "/", button._adc_channel);
                if (!unit.channels)
                    adc_close(unit.adc);
                free(source);
                return false;
            }
            ++unit.channels;
            source.unit = unit;
            source.rate = button._adc_rate;
            source.next = sources;
            sources = source;
            source.insert(button);
            g_app.schedule(getTime() + source.interval(), &source.sample);
            return true;
        }

        void remove(GpioBinding button)
        {
            GpioBinding* link = &buttons;
            while (*link !is button)
                link = &(*link)._adc_next;
            *link = button._adc_next;
            button._adc_next = null;
            button._adc_source = null;
            if (buttons)
                return;

            g_app.cancel(&sample);
            AdcButtonSource* me = &this;
            AdcButtonSource** source_link = &sources;
            while (*source_link != me)
                source_link = &(*source_link).next;
            *source_link = next;
            adc_input_close(input);
            if (!--unit.channels)
                adc_close(unit.adc);
            free(me);
        }

        private void insert(GpioBinding button)
        {
            button._adc_source = &this;
            button._adc_next = buttons;
            buttons = button;
        }

        private Duration interval() const pure
            => usecs(1_000_000 / rate);

        private void sample(MonoTime scheduled)
        {
            uint millivolts;
            bool valid = cast(bool)adc_read_mv(unit.adc, input, millivolts);
            SysTime timestamp = getSysTime();
            MonoTime now = getTime();
            for (GpioBinding button = buttons; button; button = button._adc_next)
                button.receive_adc_sample(valid, millivolts, timestamp, now);

            MonoTime next_sample = scheduled + interval();
            if (next_sample <= now)
                next_sample = now + interval();
            g_app.schedule(next_sample, &sample);
        }
    }
}

version (unittest)
    private enum bool build_adc_button_tests = true;
else
    private enum bool build_adc_button_tests = false;

static if (has_adc_buttons || build_adc_button_tests)
{
    private struct AdcBand
    {
        uint low;
        uint high;
    }

    // Inclusive millivolt ranges separated by commas. A single voltage is a one-value band.
    private bool parse_adc_bands(const(char)[] text, Array!AdcBand* bands = null)
    {
        while (text.length)
        {
            size_t taken;
            ulong low = text.parse_uint(&taken);
            if (!taken || low > uint.max)
                return false;
            text = text[taken .. $];
            ulong high = low;
            if (text.length && text[0] == '-')
            {
                high = text[1 .. $].parse_uint(&taken);
                if (!taken || high < low || high > uint.max)
                    return false;
                text = text[taken + 1 .. $];
            }
            if (bands)
                *bands ~= AdcBand(cast(uint)low, cast(uint)high);
            if (!text.length)
                return true;
            if (text[0] != ',')
                return false;
            text = text[1 .. $];
        }
        return false;
    }

    private enum AdcButtonCandidate : ubyte
    {
        unknown,
        released,
        pressed,
    }

    private bool agree_adc_button(ref AdcButtonCandidate candidate, bool valid, bool pressed)
    {
        AdcButtonCandidate next = !valid ? AdcButtonCandidate.unknown :
                                  pressed ? AdcButtonCandidate.pressed : AdcButtonCandidate.released;
        bool agrees = valid && next == candidate;
        candidate = next;
        return agrees;
    }
}


final class GpioBinding : ProtocolBinding
{
    static if (has_gpio_sampler)
    {
        alias CaptureProperties = AliasSeq!(Prop!("records", records, "status", "d"),
                                            Prop!("buckets", buckets, "status", "d"),
                                            Prop!("edge-rate", edge_rate, "status", "d"),
                                            Prop!("last-edge", last_edge, "status", "d"),
                                            Prop!("clock", clock, "status", "d"),
                                            Prop!("stream-start", stream_start, "status", "d"),
                                            Prop!("anchor-error", anchor_error, "status", "d"));
    nothrow @nogc:
        final ulong records() const pure
            => _element ? _element.record_count : 0;

        final uint buckets() const pure
            => _element ? _element.bucket_count : 0;

        final uint edge_rate() const pure
            => _edge_rate;

        final SysTime last_edge() const pure
            => _element ? _element.last_update : SysTime();

        final uint clock() const pure
            => _clock.nominal_rate;

        final SysTime stream_start() const pure
            => _stream_start;

        final Duration anchor_error() const pure
            => _anchor_err;
    }
    else
        alias CaptureProperties = AliasSeq!();
    static if (has_adc_buttons)
    {
        alias AdcProperties = AliasSeq!(Prop!("adc-unit", adc_unit),
                                        Prop!("adc-channel", adc_channel),
                                        Prop!("adc-rate", adc_rate),
                                        Prop!("active-mv", active_mv));

    nothrow @nogc:
        final ubyte adc_unit() const pure
            => _adc_unit;
        final void adc_unit(ubyte value)
        {
            if (_adc_unit == value)
                return;
            _adc_unit = value;
            mark_set!(typeof(this), "adc-unit")();
            restart();
        }

        final ubyte adc_channel() const pure
            => _adc_channel;
        final void adc_channel(ubyte value)
        {
            if (_adc_channel == value)
                return;
            _adc_channel = value;
            _width = 0;
            mark_set!(typeof(this), "adc-channel")();
            restart();
        }

        final ushort adc_rate() const pure
            => _adc_rate;
        final void adc_rate(ushort value)
        {
            if (_adc_rate == value)
                return;
            _adc_rate = value;
            mark_set!(typeof(this), "adc-rate")();
            restart();
        }

        final ref const(String) active_mv() const pure
            => _active_mv;
        final void active_mv(String value)
        {
            if (_active_mv == value)
                return;
            _active_mv = value.move;
            mark_set!(typeof(this), "active-mv")();
            restart();
        }
    }
    else
        alias AdcProperties = AliasSeq!();
    alias Properties = AliasSeq!(Prop!("kind", kind),
                                 Prop!("chip", chip),
                                 Prop!("gpio", gpio),
                                 AdcProperties,
                                 Prop!("component", component),
                                 Prop!("active", active),
                                 Prop!("pull", pull),
                                 Prop!("debounce", debounce),
                                 Prop!("hold", hold),
                                 Prop!("click-gap", click_gap),
                                 Prop!("drive", drive),
                                 Prop!("index", index),
                                 Prop!("pwm-channel", pwm_channel, "status"),
                                 Prop!("backend", backend, "status", "d"),
                                 CaptureProperties);
nothrow @nogc:

    ~this() {}

    enum type_name = "gpio-binding";
    enum path = "/binding/gpio";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!GpioBinding, id, flags);
        static if (has_gpio_sampler)
        {
            _fmt.type = ValueType.bool_;
            _fmt.kind = SeriesKind.held;
            _fmt.clock = &_clock;
        }
    }

    final GpioKind kind() const pure
        => _kind;
    final void kind(GpioKind value)
    {
        if (_kind == value)
            return;
        _kind = value;
        mark_set!(typeof(this), "kind")();
        restart();
    }

    final uint chip() const pure
        => _chip;
    final void chip(uint value)
    {
        if (_chip == value)
            return;
        _chip = value;
        mark_set!(typeof(this), "chip")();
        restart();
    }

    final inout(ushort)[] gpio() inout pure
        => _gpio[0 .. _width];
    final const(char)[] gpio(ushort[] value...)
    {
        if (value.length > _gpio.length)
            return "Expected one to three lines";
        _width = cast(ubyte)value.length;
        _gpio[0 .. _width] = value[];
        static if (has_adc_buttons)
        {
            if (uses_adc())
            {
                _adc_channel = ubyte.max;
                mark_set!(typeof(this), "adc-channel")();
            }
        }
        mark_set!(typeof(this), "gpio")();
        restart();
        return null;
    }

    final ref const(String) component() const pure
        => _component;
    final void component(String value)
    {
        if (value == _component)
            return;
        _component = value.move;
        mark_set!(typeof(this), "component")();
        restart();
    }

    final ActiveLevel active() const pure
        => _active;
    final void active(ActiveLevel value)
    {
        if (_active == value)
            return;
        _active = value;
        mark_set!(typeof(this), "active")();
        restart();
    }

    final Pull pull() const pure
        => _pull;
    final void pull(Pull value)
    {
        if (_pull == value)
            return;
        _pull = value;
        mark_set!(typeof(this), "pull")();
        restart();
    }

    final Duration debounce() const pure
        => (_props_set & (1UL << prop_index!(GpioBinding, "debounce"))) ? _debounce : msecs(default_debounce_ms[_kind]);
    final void debounce(Duration value)
    {
        if (_debounce == value)
            return;
        _debounce = value;
        mark_set!(typeof(this), "debounce")();
        restart();
    }

    final Duration hold() const pure
        => _hold;
    final void hold(Duration value)
    {
        if (_hold == value)
            return;
        _hold = value;
        mark_set!(typeof(this), "hold")();
    }

    final Duration click_gap() const pure
        => _click_gap;
    final void click_gap(Duration value)
    {
        if (_click_gap == value)
            return;
        _click_gap = value;
        mark_set!(typeof(this), "click-gap")();
    }

    final LightDrive drive() const pure
        => _drive;
    final void drive(LightDrive value)
    {
        if (_drive == value)
            return;
        _drive = value;
        mark_set!(typeof(this), "drive")();
        restart();
    }

    final ubyte index() const pure
        => _index;
    final void index(ubyte value)
    {
        if (_index == value)
            return;
        _index = value;
        mark_set!(typeof(this), "index")();
        restart();
    }

    final PwmChannel pwm_channel() const
    {
        foreach (ref channel; _pwm)
            if (channel.is_open)
                return channel.is_hardware ? PwmChannel.hardware : PwmChannel.software;
        return PwmChannel.none;
    }

    final const(char)[] backend() const pure
    {
        if (_kind == GpioKind.button)
            return uses_adc() ? "adc" : _link.is_open ? "interrupt" : "sampled";
        static if (has_gpio_sampler)
            return _sampler.backend_name();
        else
            return "none";
    }

    final inout(Element)* element() inout pure
        => _element;

    final override bool validate() const
    {
        if (_device.empty)
            return false;
        static if (has_adc_buttons)
        {
            if (uses_adc())
                return _kind == GpioKind.button && !_component.empty && _adc_unit < num_adc &&
                       _adc_rate && parse_adc_bands(_active_mv[]);
        }
        if (!_width || (_width > 1 && (_kind != GpioKind.light || _drive == LightDrive.ws2812)))
            return false;
        if (_kind == GpioKind.capture)
            return true;
        if (_component.empty || _chip != 0)
            return false;
        foreach (line; _gpio[0 .. _width])
            if (line >= gpio_count())
                return false;
        if ((_pull == Pull.up && !has_pull_up) || (_pull == Pull.down && !has_pull_down))
            return false;
        return _kind != GpioKind.button || debounce > Duration.zero;
    }

    override CompletionStatus materialise()
    {
        DeviceBuilder builder = g_app.devices.open(_device[]);
        _bound_device = builder.device;
        Component c = _component.empty ? _bound_device : builder.component(_component[], templates[_kind]);
        final switch (_kind)
        {
            case GpioKind.capture:
                static if (has_gpio_sampler)
                {
                    Element* e = bind_element(builder, c, "state", register_format(_fmt));
                    if (_element is null)
                        e.sampling_mode = SamplingMode.report;
                    _element = e;
                }
                break;
            case GpioKind.button:
            {
                builder.constant(c, "mode", "momentary");
                _element = report(bind_element(builder, c, "state", register_value_format!bool()));
                DataFormat event = data_format_of!ButtonEvent();
                event.kind = SeriesKind.point;
                _event = report(bind_element(builder, c, "event", register_format(event)));
                break;
            }
            case GpioKind.light:
            {
                _effect = report(bind_element(builder, c, "effect", register_value_format!LightEffect(), Access.read_write));
                _indicate = report(bind_element(builder, c, "indicate", register_value_format!LightEffect(), Access.read_write));
                DataFormat pulse = data_format_of!bool();
                pulse.kind = SeriesKind.point;
                _pulse = report(bind_element(builder, c, "pulse", register_format(pulse), Access.write));
                _level = num_pwm || _ws.is_open ? report(bind_element(builder, c, "level", register_value_format!Level(), Access.read_write)) : null;
                _colour = _ws.is_open || _width > 1 ? report(bind_element(builder, c, "colour", register_value_format!Colour(), Access.read_write)) : null;
                _indicate_colour = _colour ? report(bind_element(builder, c, "indicate_colour", register_value_format!Colour(), Access.read_write)) : null;
                if (_colour)
                    builder.constant(c, "channels", _ws.is_open ? "RGB" : "RGB"[0 .. _width]);
                goto case;
            }
            case GpioKind.switch_:
                _element = report(bind_element(builder, c, "switch", register_value_format!bool(), Access.read_write));
                break;
        }
        return CompletionStatus.complete;
    }

    override CompletionStatus startup()
    {
        if (_kind != GpioKind.capture && !claim_lines())
            return CompletionStatus.error;
        if (is_pixel)
        {
            if (!ws2812_open(_ws, GpioLine(_chip, _gpio[0])))
            {
                _lines = 0;
                _fail_reason = "Cannot drive a WS2812 chain on this line";
                return CompletionStatus.error;
            }
            _pixel = _index;
        }
        CompletionStatus materialised = materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;
        final switch (_kind)
        {
            case GpioKind.capture:
                return start_capture();
            case GpioKind.button:
                return start_button();
            case GpioKind.switch_:
            case GpioKind.light:
                return start_output();
        }
    }

    // releases what startup acquired; the setters may already have changed kind and gpio
    override CompletionStatus shutdown()
    {
        static if (has_gpio_sampler)
        {
            if (_watched)
                _element.invalidate();
            detach_watch();
            _sampler.close();
        }
        if (_link.is_open)
        {
            link_close(_link);
            atomicStore!(MemoryOrder.release)(*edge_flag(), false);
        }
        static if (has_adc_buttons)
        {
            g_app.cancel(&publish_adc_button);
            if (_adc_source)
                _adc_source.remove(this);
            _adc_bands.clear();
            _adc_candidate = AdcButtonCandidate.unknown;
        }
        if (_observing)
            _element.invalidate();
        _observing = false;
        g_app.cancel(&baseline);
        g_app.cancel(&settle);
        g_app.cancel(&sample);
        g_app.cancel(&hold_elapsed);
        g_app.cancel(&gap_elapsed);
        cancel_effect();
        watch_outputs(false);
        if (_ws.is_open)
        {
            ws2812_set(_ws, _pixel, 0);
            ws2812_close(_ws);
            _lines = 0;     // the chain lets go of its line with its last pixel
        }
        foreach (i, line; _claimed[0 .. _lines])
        {
            if (_pwm[i].is_open)
                pwm_close(_pwm[i]);
            else static if (has_gpio)
                gpio_release(line);
        }
        _lines = 0;
        _element = null;
        _effect = _indicate = _pulse = _level = _colour = _indicate_colour = null;
        _clicks = 0;
        _unsettled = false;
        return super.shutdown();
    }

    static if (has_gpio_sampler)
    {
        override void update()
        {
            if (_kind != GpioKind.capture)
                return;
            MonoTime now = getTime();
            if (now - _window_start >= 1.seconds)
            {
                ulong count = _element.record_count;
                uint rate = cast(uint)(count - _edges_at_window);
                if (rate != _edge_rate)
                {
                    _edge_rate = rate;
                    mark_set!(typeof(this), "edge-rate")();
                }
                _edges_at_window = count;
                _window_start = now;
            }
            if (_have_stream && now - _last_anchor >= 10.seconds)
            {
                ulong tick_c;
                SysTime wall_c;
                ulong err_ns;
                if (_sampler.correlate(tick_c, wall_c, err_ns))    // adds an anchor to track sample-clock drift
                {
                    _clock.add_anchor(tick_c - _stream_first_tick, wall_c);
                    _anchor_err = nsecs(cast(long)(err_ns / 2));
                }
                _last_anchor = now;
            }
        }
    }

private:
    enum bool has_gpio = num_gpio > 0;

    bool uses_adc() const pure
    {
        static if (has_adc_buttons)
            return _adc_channel != ubyte.max;
        else
            return false;
    }

    static immutable string[GpioKind.max + 1] templates = [ null, "Button", "Switch", "Light" ];
    static immutable ushort[GpioKind.max + 1] default_debounce_ms = [ 0, 30, 0, 0 ];
    static immutable ButtonEvent[3] click_events = [ ButtonEvent.click, ButtonEvent.double_, ButtonEvent.triple ];
    static immutable ushort[2][LightEffect.max + 1] effect_ms = [ [0, 0], [500, 500], [125, 125], [1000, 1000], [100, 900], [0, 0] ];
    enum pulse_length = 50.msecs;
    enum animation_interval = 20.msecs;
    enum ubyte breathe_steps = 100;
    enum uint pwm_frequency = 4000;
    enum uint pwm_period = 256;

    alias Level = Quantity!(ubyte, Percent);

    Element* _element;          // capture series, button state, or output switch
    union
    {
        Element* _event;
        struct
        {
            Element* _effect;
            Element* _indicate;
            Element* _pulse;
            Element* _level;
            Element* _colour;
            Element* _indicate_colour;
        }
    }
    String _component;
    Duration _debounce;
    Duration _hold = 1.seconds;
    Duration _click_gap = 300.msecs;
    uint _chip = 0;
    ushort[3] _gpio;
    ushort[3] _claimed;
    Link _link;
    Pwm[3] _pwm;
    ubyte _width, _lines;
    Ws2812 _ws;
    version (Espressif)
    {
        // Links own a pin exclusively. Keep its flag in internal RAM even if the binding uses PSRAM.
        alias EdgeFlag = bool;
        static shared EdgeFlag[num_gpio] _edges;
        shared(EdgeFlag)* edge_flag() => &_edges[_claimed[0]];
    }
    else
    {
        alias EdgeFlag = uint;
        shared EdgeFlag _signalled;
        shared(EdgeFlag)* edge_flag() => &_signalled;
    }
    GpioKind _kind;
    ActiveLevel _active;
    Pull _pull;
    LightEffect _pattern;
    ubyte _clicks;
    ubyte _step;
    LightDrive _drive;
    ubyte _index;
    ubyte _pixel;
    bool _indicating;
    bool _pressed;
    bool _observing;
    bool _unsettled;
    bool _phase;

    bool is_pixel() const pure
        => _kind == GpioKind.light && _drive == LightDrive.ws2812;

    // this binding's earlier lines count too, so a line can't be listed twice
    bool claim_lines()
    {
        foreach (line; _gpio[0 .. _width])
        {
            foreach (GpioBinding other; Collection!GpioBinding().values)
            {
                foreach (used; other._claimed[0 .. other._lines])
                {
                    if (used == line && !(is_pixel && other._ws.is_open))
                    {
                        _fail_reason = "GPIO line is already in use";
                        return false;
                    }
                }
            }
            _claimed[_lines++] = line;
        }
        return true;
    }

    static if (has_adc_buttons)
    {
        String _active_mv;
        Array!AdcBand _adc_bands;
        AdcButtonSource* _adc_source;
        GpioBinding _adc_next;
        SysTime _adc_timestamp;
        ushort _adc_rate = 100;
        ubyte _adc_unit;
        ubyte _adc_channel = ubyte.max;
        AdcButtonCandidate _adc_candidate;
        bool _adc_pending_state;

        void receive_adc_sample(bool valid, uint millivolts, SysTime timestamp, MonoTime now)
        {
            bool pressed;
            if (valid)
            {
                foreach (ref const band; _adc_bands)
                {
                    if (band.low <= millivolts && millivolts <= band.high)
                    {
                        pressed = true;
                        break;
                    }
                }
            }
            if (agree_adc_button(_adc_candidate, valid, pressed) && (!_observing || pressed != _pressed))
            {
                _adc_pending_state = pressed;
                _adc_timestamp = timestamp;
                // Element subscribers may reconfigure a binding, so deliver outside the source's list walk.
                g_app.schedule(now, &publish_adc_button);
            }
        }

        void publish_adc_button(MonoTime)
        {
            if (_observing)
                transition(_adc_pending_state, _adc_timestamp);
            else
            {
                _pressed = _adc_pending_state;
                _observing = true;
                _element.value(_pressed, _adc_timestamp);
            }
        }
    }

    static Element* report(Element* e)
    {
        e.sampling_mode = SamplingMode.report;
        return e;
    }

    CompletionStatus start_capture()
    {
        static if (has_gpio_sampler)
        {
            Result r = gpio_sampler_open(_chip, _gpio[0], _sampler, _pull, cast(uint)debounce.as!"usecs");
            if (r.failed)
            {
                log.error("failed to open gpio sampler chip=", _chip, " line=", _gpio[0], " (error ", r.system_code, ")");
                return CompletionStatus.error;
            }
            if (!g_app.reactor.watch_fd(_sampler.fd, false, &on_ready))
            {
                _sampler.close();
                log.error("failed to register gpio sampler with the reactor");
                return CompletionStatus.error;
            }
            _watched = true;
            log.info("gpio sampler backend=", _sampler.backend_name(), " chip=", _chip, " line=", _gpio[0]);
            _element.ensure_history();   // scaffold retains everything; retention policy TODO
            _edges_at_window = _element.record_count;
            _window_start = getTime();
            _last_anchor = _window_start;
            _stream_start = SysTime();
            _clock.nominal_rate = _sampler.clock_hz();
            _clock.anchors.clear();     // new stream: sample-0 anchor is re-established on the first edge
            _have_stream = false;
            set_device_online(true);
            return CompletionStatus.complete;
        }
        else
        {
            log.error("gpio capture is not supported on this platform");
            return CompletionStatus.error;
        }
    }

    CompletionStatus start_button()
    {
        static if (has_adc_buttons)
        {
            if (uses_adc())
            {
                if (!parse_adc_bands(_active_mv[], &_adc_bands) || !AdcButtonSource.add(this))
                    return CompletionStatus.error;
                set_device_online(true);
                return CompletionStatus.complete;
            }
        }
        static if (has_gpio)
        {
            gpio_input_init(_gpio[0], _pull);
            g_app.schedule(getTime() + debounce, &baseline);
            set_device_online(true);
            return CompletionStatus.complete;
        }
        else
        {
            log.error("no gpio on this platform");
            return CompletionStatus.error;
        }
    }

    // a line just configured has not settled, so its level is taken a debounce later and raises no event
    void baseline(MonoTime now)
    {
        _pressed = read_pressed();
        _element.value(_pressed);
        _observing = true;
        if (!link_acquire(_link, gpio_event(GpioLine(_chip, _claimed[0]), GpioInterruptTrigger.change), isr_task!input_edge(cast(void*)edge_flag())))
            g_app.schedule(now + debounce, &sample);
    }

    bool read_pressed()
    {
        static if (has_gpio)
            return gpio_input_read(_claimed[0]) != (_active == ActiveLevel.low);
        else
            return false;
    }

    @isr_safe @critical static bool input_edge(void* context, LinkContext)
    {
        atomicStore!(MemoryOrder.release)(*cast(shared(EdgeFlag)*)context, true);
        return ring_from_isr(_edge_doorbell);
    }

    static void sweep_edges(MonoTime)
    {
        foreach (GpioBinding b; Collection!GpioBinding().values)
        {
            if (b._link.is_open && cas(b.edge_flag(), true, false))
                b.edged();
        }
    }
    __gshared ubyte _edge_doorbell;

    void edged()
    {
        g_app.cancel(&settle);
        g_app.schedule(getTime() + debounce, &settle);
    }

    void settle(MonoTime)
    {
        bool pressed = read_pressed();
        if (pressed != _pressed)
            transition(pressed);
    }

    // No edge link on this platform: a level must hold for two samples to count.
    void sample(MonoTime now)
    {
        bool pressed = read_pressed();
        if (pressed == _pressed)
            _unsettled = false;
        else if (_unsettled)
        {
            _unsettled = false;
            transition(pressed);
        }
        else
            _unsettled = true;
        g_app.schedule(now + debounce, &sample);
    }

    void transition(bool pressed, SysTime timestamp = getSysTime())
    {
        _pressed = pressed;
        _element.value(pressed, timestamp);
        MonoTime now = getTime();
        if (pressed)
        {
            g_app.cancel(&gap_elapsed);
            g_app.schedule(now + _hold, &hold_elapsed);
        }
        else if (!g_app.cancel(&hold_elapsed))
            _event.value(ButtonEvent.release);
        else if (++_clicks == click_events.length)
            gap_elapsed(now);
        else
            g_app.schedule(now + _click_gap, &gap_elapsed);
    }

    void hold_elapsed(MonoTime)
    {
        _clicks = 0;
        _event.value(ButtonEvent.hold);
    }

    void gap_elapsed(MonoTime)
    {
        _event.value(click_events[_clicks - 1]);
        _clicks = 0;
    }

    CompletionStatus start_output()
    {
        static if (has_gpio)
        {
            if (_element.value.isNull)
                _element.value(false);
            if (_kind == GpioKind.light)
            {
                if (_effect.value.isNull)
                    _effect.value(LightEffect.none);
                if (_indicate.value.isNull)
                    _indicate.value(LightEffect.none);
                if (_level && _level.value.isNull)
                    _level.value(Level(100));
                if (_colour && _colour.value.isNull)
                    _colour.value(Colour(255, 255, 255));
            }
            watch_outputs(true);
            if (!_ws.is_open)
            {
                foreach (line; _claimed[0 .. _lines])
                    gpio_output_init(line, _active == ActiveLevel.low);
            }
            render();
            set_device_online(true);
            return CompletionStatus.complete;
        }
        else
        {
            log.error("no gpio on this platform");
            return CompletionStatus.error;
        }
    }

    void watch_outputs(bool enable)
    {
        Element*[7] outputs = [ _element, _effect, _indicate, _pulse, _level, _colour, _indicate_colour ];
        foreach (e; outputs)
        {
            if (!e)
                continue;
            if (enable)
                e.subscribe(&output_changed);
            else
                e.unsubscribe(&output_changed);
        }
    }

    void output_changed(ref const SampleUpdate update)
    {
        if (!update.value_ready)
            return;
        if (update.element is _pulse)
            pulse();
        else
            render();
    }

    // a steady light inverts briefly; a pattern already shows its own motion
    void pulse()
    {
        if (_pattern != LightEffect.none)
            return;
        g_app.cancel(&pulse_elapsed);
        show(!_phase);
        g_app.schedule(getTime() + pulse_length, &pulse_elapsed);
    }

    void pulse_elapsed(MonoTime)
    {
        show(_phase);
    }

    void cancel_effect()
    {
        g_app.cancel(&phase_elapsed);
        g_app.cancel(&pulse_elapsed);
        g_app.cancel(&animate);
    }

    // indicate overrides the owner's state; while it is none the owner's switch and effect show
    void render()
    {
        cancel_effect();
        bool lit = _element.value.asBool;
        _pattern = LightEffect.none;
        if (_kind == GpioKind.light)
        {
            LightEffect indicate = cast(LightEffect)_indicate.value.asLong;
            _indicating = indicate != LightEffect.none;
            if (_indicating)
            {
                lit = true;
                _pattern = indicate;
            }
            else if (lit)
                _pattern = cast(LightEffect)_effect.value.asLong;
        }
        _phase = lit;
        if (_pattern == LightEffect.rainbow && !_colour)
            _pattern = LightEffect.none;
        if ((_pattern == LightEffect.breathe && _level) || _pattern == LightEffect.rainbow)
        {
            _step = 0;
            animate(getTime());
            return;
        }
        show(lit);
        if (_pattern != LightEffect.none)
            g_app.schedule(getTime() + msecs(effect_ms[_pattern][0]), &phase_elapsed);
    }

    void animate(MonoTime scheduled)
    {
        uint intensity = brightness();
        if (_pattern == LightEffect.breathe)
        {
            // Square the triangle for a perceptually even fade.
            enum half = breathe_steps / 2;
            uint t = _step < half ? _step : breathe_steps - _step;
            intensity = intensity * t * t / (half * half);
        }
        output(intensity);
        if (++_step == breathe_steps && _pattern == LightEffect.breathe)
            _step = 0;
        g_app.schedule(scheduled + animation_interval, &animate);
    }

    static Colour wheel(ubyte position)
    {
        if (position < 85)
            return Colour(cast(ubyte)(255 - position * 3), cast(ubyte)(position * 3), 0);
        if (position < 170)
            return Colour(0, cast(ubyte)(255 - (position - 85) * 3), cast(ubyte)((position - 85) * 3));
        return Colour(cast(ubyte)((position - 170) * 3), 0, cast(ubyte)(255 - (position - 170) * 3));
    }

    // the owner's level out of pwm_period, squared for the eye
    uint brightness()
    {
        uint p = _level ? (cast(Level)_level.value.asQuantity()).value : 100;
        if (p > 100)
            p = 100;
        return p * p * pwm_period / 10_000;
    }

    void phase_elapsed(MonoTime scheduled)
    {
        _phase = !_phase;
        show(_phase);
        g_app.schedule(scheduled + msecs(effect_ms[_pattern][_phase ? 0 : 1]), &phase_elapsed);
    }

    void show(bool on)
    {
        output(on ? brightness() : 0);
    }

    // intensity runs to pwm_period
    void output(uint intensity)
    {
        Colour c = _colour ? colour() : Colour(255, 255, 255);
        if (_ws.is_open)
        {
            ws2812_set(_ws, _pixel, (c.r * intensity / pwm_period) << 16 | (c.g * intensity / pwm_period) << 8 | c.b * intensity / pwm_period);
            return;
        }

        // a red and green light shows blue as yellow
        if (_lines == 2)
        {
            c.r = max(c.r, c.b);
            c.g = max(c.g, c.b);
        }
        ubyte[3] channels = [ c.r, c.g, c.b ];
        foreach (i, line; _claimed[0 .. _lines])
        {
            uint duty = channels[i] * intensity / 255;
            immutable low = _active == ActiveLevel.low;
            // PWM channels are scarce, so a line takes one when it first has to dim
            if (duty % pwm_period && !_pwm[i].is_open && pwm_acquire(_pwm[i], PwmConfig(GpioLine(0, line), pwm_frequency, pwm_period, 0, low)))
                mark_set!(typeof(this), "pwm-channel")();
            if (_pwm[i].is_open)
                pwm_set_duty(_pwm[i], duty);
            else static if (has_gpio)
                gpio_output_set(line, (duty != 0) != low);
        }
    }

    Colour colour()
    {
        if (_pattern == LightEffect.rainbow)
            return wheel(_step);
        Variant v;
        if (_indicating)
            v = _indicate_colour.value;
        if (!v.isUser!Colour)
            v = _colour.value;
        return v.isUser!Colour ? v.asUser!Colour : Colour(255, 255, 255);
    }

    static if (has_gpio_sampler)
    {
        ClockDomain _clock;         // owned by this binding; _fmt.clock points at it
        DataFormat _fmt;
        GpioSampler _sampler;
        Duration _anchor_err;
        ulong _stream_first_tick;
        ulong _edges_at_window;
        MonoTime _last_anchor;
        MonoTime _window_start;
        SysTime _stream_start;
        uint _edge_rate;
        bool _watched;
        bool _have_stream;

        void on_ready(IoReady ready)
        {
            GpioEdge[64] edges = void;
            GpioDrainStatus status = GpioDrainStatus.drained;
            if (ready & IoReady.readable)
            {
                size_t count;
                do
                {
                    status = _sampler.drain(edges[], count);
                    if (count)
                        write_edges(edges[0 .. count]);
                }
                while (status == GpioDrainStatus.drained && count == edges.length);
            }

            if (status != GpioDrainStatus.drained || (ready & IoReady.error))
            {
                detach_watch();
                set_device_online(false);
                restart();
            }
        }

        void write_edges(const(GpioEdge)[] edges)
        {
            if (!_have_stream)
                anchor_stream(edges[0].tick);

            bool[64] levels = void;
            ulong[64] ticks = void;
            foreach (i, ref edge; edges)
            {
                levels[i] = edge.level;
                ticks[i] = edge.tick - _stream_first_tick;
            }
            _element.write_samples(levels[0 .. edges.length], ticks[0 .. edges.length]);
            mark_set!(typeof(this), ["records", "buckets", "last-edge"])();
        }

        void detach_watch()
        {
            if (_watched)
            {
                g_app.unwatch_io(_sampler.fd);
                _watched = false;
            }
        }

        // First sample of a stream: pin index 0 to its realtime via a fresh correlation, back-projected
        // from the correlation point to the first tick (the driver correlates just after the edge arrives).
        void anchor_stream(ulong first_tick)
        {
            _stream_first_tick = first_tick;
            _have_stream = true;

            // a restart resumes into the retained series after a gap: the old bucket ends, so the new
            // stream's low relative ticks can't underflow its offset base (cross-segment wall: TODO)
            if (_element.record_count > 0)
                _element.invalidate();

            ulong tick_c;
            SysTime wall_c;
            ulong err_ns;
            if (_sampler.correlate(tick_c, wall_c, err_ns))
            {
                _stream_start = wall_c - usecs(tick_c - first_tick);
                _anchor_err = nsecs(cast(long)(err_ns / 2));
            }
            else
            {
                _stream_start = getSysTime();   // correlate failed: pin index 0 to now, best effort
                _anchor_err = Duration();
            }
            _clock.add_anchor(0, _stream_start);    // always anchor, so to_wall never falls back to epoch
        }
    }
}


struct GpioModule
{
    mixin DeclareStaticModule!"protocol.gpio";
nothrow @nogc:

    static void init()
    {
        g_app.register_enum!Pull();
        g_app.register_enum!GpioKind();
        g_app.register_enum!ActiveLevel();
        g_app.register_enum!PwmChannel();
        g_app.console.register_collection!GpioBinding();
        GpioBinding._edge_doorbell = register_doorbell(&GpioBinding.sweep_edges, EventPriority.control);
    }
}


unittest
{
    Array!AdcBand bands;
    assert(parse_adc_bands("0-30,700-799,900", &bands));
    assert(bands.length == 3 && bands[0] == AdcBand(0, 30) &&
           bands[1] == AdcBand(700, 799) && bands[2] == AdcBand(900, 900));
    assert(!parse_adc_bands("") && !parse_adc_bands("30-0") && !parse_adc_bands("0-30,"));
    assert(!parse_adc_bands("1-4294967296") && !parse_adc_bands("0--30"));

    AdcButtonCandidate candidate;
    assert(!agree_adc_button(candidate, true, false));
    assert(agree_adc_button(candidate, true, false));
    assert(!agree_adc_button(candidate, true, true));
    assert(!agree_adc_button(candidate, false, false));
    assert(!agree_adc_button(candidate, true, true));
    assert(!agree_adc_button(candidate, true, false));
    assert(!agree_adc_button(candidate, true, true));
    assert(agree_adc_button(candidate, true, true));
}
