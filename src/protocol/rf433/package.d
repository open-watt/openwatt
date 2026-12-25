module protocol.rf433;

version (rf433):

// Binds a captured 433 MHz remote (a profile) to a stateful device we both drive (TX) and follow (RX).
// The device is a dumb one-way receiver, so its elements are an inferred model kept current by optimistic
// update on send and by decoding the physical remote off the air. Toggles (light, direction) make RX
// load-bearing: to command "light off" we must know whether it is on, or we toggle the wrong way.
// The radio is an existing GpioBinding: its capture series is the RX edge stream, and TX will be a
// pulse-train generator on the same pin set.

import urt.conv : parse_uint;
import urt.log : writeWarning;
import urt.meta : AliasSeq;
import urt.string;

import manager;
import manager.base;
import manager.binding;
import manager.collection;
import manager.config : ConfItem;
import manager.device;
import manager.element;
import manager.plugin;
import manager.profile;
import manager.series : FormatId;

import protocol.gpio : GpioBinding;

nothrow @nogc:


struct OokCode
{
    ulong code;
    ushort name;
    ubyte button;
}

class RF433Binding : ProfileBinding
{
    alias Properties = AliasSeq!(Prop!("radio", radio),
                                 Prop!("profile", profile),
                                 Prop!("model", model));
nothrow @nogc:

    ~this() {}

    enum type_name = "rf433-binding";
    enum path = "/binding/rf433";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!RF433Binding, id, flags);
    }

    final inout(GpioBinding) radio() inout pure
        => _radio.get;
    final void radio(GpioBinding value)
    {
        if (_radio.get is value)
            return;
        unsubscribe_all();
        _radio = value;
        mark_set!(typeof(this), "radio")();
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
        => _radio.get !is null && !_profile_name.empty && !_device.empty;

    override CompletionStatus startup()
    {
        GpioBinding r = _radio.get;
        if (!r || !r.running)
            return CompletionStatus.continue_;
        CompletionStatus status = materialise();
        if (status != CompletionStatus.complete)
            return status;

        Device device = g_app.find_device(_device[]);
        if (!device)
            return CompletionStatus.error;
        foreach (i, path; state_paths)
        {
            _state[i] = device.find_element(path);
            if (_state[i])
                _state[i].subscribe(&on_element_change);
        }

        r.subscribe(&radio_state_change);
        _subscribed = true;
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        unsubscribe_all();
        return super.shutdown();
    }

protected:
    final override const(char)[] profile_name() const pure
        => _profile_name[];
    final override const(char)[] model_name() const pure
        => _model_name[];

    // the state elements are plain profile elements; startup() resolves them by path
    final override FormatId add_handler(Device, Element*, ref const ElementDesc, ubyte)
        => FormatId.invalid;

private:
    enum State : ubyte { speed, direction, light }
    static immutable string[State.max + 1] state_paths = [ "fan.speed", "fan.direction", "light.switch" ];

    ObjectRef!GpioBinding _radio;
    String _profile_name;
    String _model_name;
    Element*[State.max + 1] _state;
    bool _subscribed;

    void unsubscribe_all()
    {
        if (!_subscribed)
            return;
        foreach (ref e; _state)
        {
            if (e)
                e.unsubscribe(&on_element_change);
            e = null;
        }
        _radio.unsubscribe(&radio_state_change);
        _subscribed = false;
    }

    void radio_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    // Absolute controls (speed) map a value straight to a code. Toggles send a press only when the
    // inferred state differs from the request.
    void on_element_change(ref const SampleUpdate)
    {
        assert(false, "TODO: rf433 transmit needs a GpioBinding pulse-train generator");
    }
}


struct RF433Module
{
    mixin DeclareStaticModule!"protocol.rf433";
    static __gshared RF433Module module_state;
nothrow @nogc:

    void init()
    {
        register_profile_handlers();
        g_app.console.register_collection!RF433Binding();
    }

    uint size_root(uint, ref const ConfItem item, ref ProfileSize size)
    {
        uint count;
        foreach (ref c; item.sub_items)
        {
            if (c.name[] != "ook")
                continue;
            OokEntry entry;
            if (!parse_ook(c.value, entry))
            {
                writeWarning("Invalid ook code: ", c.value);
                continue;
            }
            size.add_string(entry.name);
            ++count;
        }
        return cast(uint)(count * OokCode.sizeof);
    }

    bool parse_root(uint, ref const ConfItem item, void[] slot, ref ProfileBuilder b)
    {
        OokCode[] codes = cast(OokCode[])slot;
        size_t n;
        foreach (ref c; item.sub_items)
        {
            OokEntry entry;
            if (c.name[] == "ook" && parse_ook(c.value, entry))
                codes[n++] = OokCode(entry.code, b.add_string(entry.name), entry.button);
        }
        return true;
    }
}


unittest
{
    register_profile_handlers();

    enum conf =
        "codes:\n" ~
        "\took: fan_off,  8, df2588968\n" ~
        "\took: bogus,    g, df2587998\n" ~
        "\took: light,    7, df2587998\n" ~
        "device-template:\n" ~
        "\tcomponent:\n" ~
        "\t\tid: fan\n" ~
        "\t\telement: speed, 0\n";

    Profile* profile = parse_profile(conf, "rf433-test");
    assert(profile !is null);
    const(OokCode)[] codes = profile_codes(*profile);
    assert(codes.length == 2);
    assert(profile.get_section_string(codes[0].name) == "fan_off");
    assert(codes[0].button == 8 && codes[0].code == 0xdf2588968);
    assert(profile.get_section_string(codes[1].name) == "light");
    assert(codes[1].button == 7 && codes[1].code == 0xdf2587998);
}


private:

__gshared uint codes_kind;

struct OokEntry
{
    const(char)[] name;
    ulong code;
    ubyte button;
}

void register_profile_handlers()
{
    if (!codes_kind)
        codes_kind = register_profile_root_section("codes", &RF433Module.module_state);
}

const(OokCode)[] profile_codes(ref const Profile profile)
    => codes_kind ? cast(const(OokCode)[])profile.get_root_section(codes_kind) : null;

bool parse_ook(const(char)[] value, out OokEntry entry) pure
{
    entry.name = value.split!',';
    const(char)[] button = value.split!',';
    const(char)[] code = value.split!',';
    size_t button_taken, code_taken;
    ulong button_value = button.parse_uint(&button_taken, 16);
    entry.code = code.parse_uint(&code_taken, 16);
    if (entry.name.empty || !value.empty || button_taken == 0 || button_taken != button.length ||
        button_value > 0xF || code_taken == 0 || code_taken != code.length)
        return false;
    entry.button = cast(ubyte)button_value;
    return true;
}
