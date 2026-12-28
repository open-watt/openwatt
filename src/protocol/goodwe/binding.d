module protocol.goodwe.binding;

version (goodwe):

import urt.array;
import urt.lifetime;
import urt.log;
import urt.meta : AliasSeq;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.base;
import manager.binding;
import manager.collection;
import manager.device;
import manager.element;
import manager.profile;
import manager.sample;
import manager.series;

import protocol.goodwe.aa55;

//version = DebugGoodWeBinding;

nothrow @nogc:


struct ElementDesc_AA55
{
    ubyte function_code;
    ubyte offset;
    ubyte length;
    ushort desc = 0xFFFF;
}

final class GoodWeBinding : ProfileBinding
{
    alias Properties = AliasSeq!(Prop!("client", client),
                                 Prop!("profile", profile),
                                 Prop!("model", model));
nothrow @nogc:

    ~this() {}

    enum type_name = "goodwe-binding";
    enum path = "/binding/goodwe";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!GoodWeBinding, id, flags);
    }

    final inout(AA55Client) client() inout pure
        => _client.get;
    final void client(AA55Client value)
    {
        if (_client.get is value)
            return;
        if (_subscribed)
        {
            _client.unsubscribe(&state_change);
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

protected:

    final override bool validate() const pure
    {
        return _client.get !is null && !_profile_name.empty && !_device.empty;
    }

    override CompletionStatus startup()
    {
        CompletionStatus materialised = materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;

        AA55Client c = _client.get;
        if (!c || !c.running)
            return CompletionStatus.continue_;

        // Address observers can replace the client synchronously.
        c.subscribe(&state_change);
        _subscribed = true;

        if (_bound_device)
        {
            DeviceBuilder builder = _bound_device.edit();
            Element* address = builder.element("status.network.ip.address", register_value_format!(const(char)[])());
            builder.commit();
            if (_state == State.starting && _client.get is c)
                address.value = c.get_address();
        }

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            _client.unsubscribe(&state_change);
            _subscribed = false;
        }
        elements.clear();
        return super.shutdown();
    }

    final override void update()
    {
        AA55Client c = _client.get;
        if (!c)
            return;

        MonoTime now = getTime();

        uint request_functions;

        foreach (ref e; elements)
        {
            if ((e.flags & 1) || e.control != GoodWeControlCode.read)
                continue;

            // skip any registers that shouldn't be sampled
            if ((e.flags & 3) || // if it's in flight or a constant has already been sampled
                e.sample_time_ms == ushort.max || // strictly on-demand
                now - e.last_update < msecs(e.sample_time_ms)) // if it's not yet time to sample again
                continue;

            // flag in-flight
            e.flags |= 1;
            request_functions |= (1 << e.fn);
        }

        foreach (i; 0..32)
        {
            if (request_functions & (1 << i))
            {
                GoodWeFunctionCode fn = cast(GoodWeFunctionCode)i;

                // if it's already in flight, we'll collect when the in-flight request responds
                if (c.read_in_flight(fn))
                    continue;

                bool success = c.send_request(GoodWeControlCode.read, fn, null, &response_handler);
                if (!success)
                {
                    // un-flag in-flight on failure
                    foreach (ref e; elements)
                    {
                        if (e.control == GoodWeControlCode.read && e.fn == fn)
                            e.flags &= 0xFE;
                    }
                    continue;
                }

                // TODO: add to pending requests; implement timeout, etc.
                //...

                version (DebugGoodWeBinding)
                    log.debug_("request sample - '", c.name, "' fn: ", fn);
            }
        }
    }

    final override const(char)[] profile_name() const pure
        => _profile_name[];

    final override const(char)[] model_name() const pure
        => _model_name[];

    final override FormatId add_handler(Device device, Element* e, ref const ElementDesc desc, ubyte)
    {
        import protocol.goodwe : aa55_section_kind;

        if (desc.kind != aa55_section_kind)
            return FormatId.invalid;
        ref const ElementDesc_AA55 aa55 = _profile_data.get_section!ElementDesc_AA55(aa55_section_kind, desc.element);
        if (aa55.desc == 0xFFFF)
            return FormatId.invalid;

        SampleDesc sd = desc_by_index(aa55.desc);
        if (!e.format.valid)
            e.format = sd.format;

        SampleElement* se = &elements.pushBack();
        se.element = e;
        se.control = GoodWeControlCode.read;
        se.fn = cast(GoodWeFunctionCode)aa55.function_code;
        se.offset = aa55.offset;
        se.length = aa55.length;
        se.desc = sd;
        switch (desc.update_frequency)
        {
            case Frequency.realtime:       se.sample_time_ms = 400;         break;
            case Frequency.high:           se.sample_time_ms = 1_000;       break;
            case Frequency.medium:         se.sample_time_ms = 10_000;      break;
            case Frequency.low:            se.sample_time_ms = 60_000;      break;
            case Frequency.constant:       se.sample_time_ms = 0;           break;
            case Frequency.configuration:  se.sample_time_ms = 0;           break;
            case Frequency.on_demand:      se.sample_time_ms = ushort.max;  break;
            default: assert(false);
        }

        return sd.format;
    }

private:

    ObjectRef!AA55Client _client;
    String _profile_name;
    String _model_name;

    bool _subscribed;

    Array!SampleElement elements;

    struct SampleElement
    {
        MonoTime last_update;
        GoodWeControlCode control;
        GoodWeFunctionCode fn;
        ubyte offset;
        ubyte flags; // 1 - in-flight, 2 - constant-sampled, 4 - ...
        ushort sample_time_ms;
        Element* element;
        ubyte length;
        SampleDesc desc;
    }

    void state_change(ActiveObject obj, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            set_device_online(false);
            restart();
        }
    }

    void response_handler(bool success, ref const AA55Request request, MonoTime response_time, const(ubyte)[] response, void* user_data)
    {
        foreach (ref e; elements)
        {
            if (e.control == request.control_code && e.fn == request.function_code)
                e.flags &= 0xFE; // clear in-flight flag
        }
        CommitScope frame = open_commit();
        report_poll(success);
        if (!success)
        {
            version (DebugGoodWeBinding)
                log.debug_("sample FAILED after ", (response_time - request.request_time).as!"msecs", "ms - '", _client.name, "' fn: ", request.function_code);
            return;
        }

        version (DebugGoodWeBinding)
            log.debug_("sample response after ", (response_time - request.request_time).as!"msecs", "ms - '", _client.name, "' fn: ", request.function_code);

        // update all elements whose data is contained in this response
        foreach (ref e; elements)
        {
            if (e.control != request.control_code || e.fn != request.function_code)
                continue;

            // if the value is constant, and we received a valid response, then we won't ask again
            if (e.sample_time_ms == 0)
                e.flags |= 2;

            assert(e.offset + e.length <= response.length, "response too small for element data?!");
            const(void)[] wire = response[e.offset .. e.offset + e.length];
            SysTime t = cast(SysTime)response_time;

            Element* el = e.element;
            const(DataFormat)* fmt = e.desc.fmt;
            if (fmt.is_scalar)
            {
                Scalar s;
                s.u = 0;
                if (!sample_record(wire, e.desc, s.raw[0 .. fmt.stride]))
                    continue;
                if (el.format == e.desc.format)
                    el.write_record(s.raw[0 .. fmt.stride], t);
                else
                    el.value(box_record(s.raw.ptr, *fmt), t);
            }
            else if (fmt.type == ValueType.char_)
            {
                char[256] buf = void;
                el.value(Variant(sample_text(wire, e.desc, buf)), t);
            }
            else
            {
                ubyte[256] rec = void;
                if (fmt.stride <= rec.length && sample_record(wire, e.desc, rec[0 .. fmt.stride]))
                    el.value(box_record(rec.ptr, *fmt), t);
            }
            bound_commit();

            version (DebugGoodWeBinding)
                log.debugf("sample - offset: {0} element: {1} = {2}", e.offset, el.id, el.value);
        }
    }

    unittest
    {
        import urt.inet : InetAddress, IPAddr;

        enum address_path = "status.network.ip.address";
        DeviceTable devices;
        DeviceBuilder builder = devices.create("goodwe-address-test");
        Device device = builder.device;
        builder.commit();

        AA55Client client = Collection!AA55Client().create("goodwe-address-client");
        AA55Client replacement = Collection!AA55Client().create("goodwe-address-replacement");
        GoodWeBinding binding = Collection!GoodWeBinding().create("goodwe-address-binding");
        scope (exit)
        {
            binding._profile_data = null;
            binding.destroy();
            client.destroy();
            replacement.destroy();
            Collection!ProtocolBinding().update_all();
            Collection!AA55Client().update_all();
        }

        // Seed the materialised state so the fixture needs no profile files or socket.
        Profile materialised;
        binding._profile_data = &materialised;
        binding._bound_device = device;
        binding._device = StringLit!"goodwe-address-test";
        binding._profile_name = StringLit!"address-test";
        binding._client = client;
        Collection!ProtocolBinding().update_all();
        assert(!binding.running && !device.find_element(address_path));

        client.remote(InetAddress(IPAddr(192, 0, 2, 1), 8899));
        client.set_state_deferred(State.running);
        Collection!ProtocolBinding().update_all();
        Element* address = device.find_element(address_path);
        assert(binding.running && address && address.value.asString == "192.0.2.1");

        binding._profile_data = null;
        binding._profile_name = null;
        client.set_state_deferred(State.disabled);
        assert(!binding.running && !binding._bound_device && !binding._subscribed);

        binding._profile_data = &materialised;
        binding._bound_device = device;
        binding._profile_name = StringLit!"address-test";
        client.remote(InetAddress(IPAddr(192, 0, 2, 2), 8899));
        Collection!ProtocolBinding().update_all();
        assert(!binding.running && address.value.asString == "192.0.2.1");

        static struct RebindClient
        {
            GoodWeBinding binding;
            AA55Client replacement;

            void receive(ref const SampleUpdate) nothrow @nogc
            {
                binding._profile_data = null;
                binding.client(replacement);
            }
        }
        RebindClient rebind = RebindClient(binding, replacement);
        address.subscribe(&rebind.receive);
        client.set_state_deferred(State.running);
        Collection!ProtocolBinding().update_all();
        address.unsubscribe(&rebind.receive);
        assert(address.value.asString == "192.0.2.2");
        assert(!binding.running && !binding._subscribed && binding.client is replacement);

        binding._profile_data = &materialised;
        binding._bound_device = device;
        replacement.remote(InetAddress(IPAddr(192, 0, 2, 3), 8899));
        replacement.set_state_deferred(State.running);
        Collection!ProtocolBinding().update_all();
        assert(binding.running && address.value.asString == "192.0.2.3");

        client.set_state_deferred(State.disabled);
        assert(binding.running && binding._subscribed);
    }
    unittest
    {
        import urt.mem : alloc, free;
        import protocol.goodwe : GoodWeModule, aa55_section_kind;

        if (!aa55_section_kind)
            aa55_section_kind = register_profile_section("aa55", alloc!GoodWeModule());
        Profile* profile = parse_profile("elements:\n\taa55: 1, 0, u8\tdesc: level\n", "goodwe-first-sample");
        assert(profile);
        scope(exit) free(profile);
        GoodWeBinding binding = alloc!GoodWeBinding(CID(1));
        scope(exit) free(binding);
        binding._profile_data = profile;
        binding._quiet_limit = Duration.zero;

        Element level;
        assert(binding.add_handler(null, &level, profile.element_desc(0), 0).valid);
        assert(!level.has_value && level.record_update() == SysTime());

        AA55Request request;
        request.control_code = GoodWeControlCode.read;
        request.function_code = GoodWeFunctionCode.running_info;
        ubyte[1] zero;
        binding.response_handler(true, request, getTime(), zero[], null);
        assert(level.has_value && level.record_value().asLong == 0);
    }
    unittest
    {
        import urt.mem : alloc, free;
        import protocol.goodwe : GoodWeModule, aa55_section_kind;

        // a value must end within the 255 bytes a response can carry
        if (!aa55_section_kind)
            aa55_section_kind = register_profile_section("aa55", alloc!GoodWeModule());
        Profile* profile = parse_profile("elements:\n\taa55: 1, 26, str229\tdesc: a\n\taa55: 1, 253, u16\tdesc: b\n\taa55: 1, 26, u16[128]\tdesc: c\n"
            ~ "\taa55: 1, 26, str230\tdesc: d\n\taa55: 1, 250, u16[4]\tdesc: e\n\taa55: 1, 254, u16\tdesc: f\n\taa55: 1, 255, u8\tdesc: g\n\taa55: 1, 250, dt48, yymmddhhmmss\tdesc: h\n", "goodwe-spans");
        assert(profile);
        scope(exit) free(profile);
        GoodWeBinding binding = alloc!GoodWeBinding(CID(1));
        scope(exit) free(binding);
        binding._profile_data = profile;
        binding._quiet_limit = Duration.zero;

        Element[8] values;
        foreach (i, ref e; values)
            assert(binding.add_handler(null, &e, profile.element_desc(i), 0).valid == (i < 2));

        AA55Request request;
        request.control_code = GoodWeControlCode.read;
        request.function_code = GoodWeFunctionCode.running_info;
        ubyte[255] payload = 'A';
        binding.response_handler(true, request, getTime(), payload[], null);
        assert(values[0].value.asString.length == 229 && values[1].read!ushort() == 0x4141);
    }
    unittest
    {
        import urt.mem : alloc, free;
        import protocol.goodwe : GoodWeModule, aa55_section_kind;

        static struct Observer
        {
            Element* voltage, current;
            uint calls, torn;

            void receive(ref const SampleUpdate) nothrow @nogc
            {
                ++calls;
                if (!current.has_value || current.read!ubyte() != voltage.read!ubyte() + 1)
                    ++torn;
            }
        }

        if (!aa55_section_kind)
            aa55_section_kind = register_profile_section("aa55", alloc!GoodWeModule());
        Profile* profile = parse_profile("elements:\n\taa55: 1, 0, u8\tdesc: voltage\n\taa55: 1, 1, u8\tdesc: broken\n\taa55: 1, 2, u8\tdesc: current\n", "goodwe-one-step");
        assert(profile);
        scope(exit) free(profile);
        DeviceTable devices;
        DeviceBuilder builder = devices.create("goodwe-one-step");
        Element* online = builder.element("status.online", register_value_format!bool());
        Device device = builder.device;
        builder.commit();
        GoodWeBinding binding = alloc!GoodWeBinding(CID(1));
        scope(exit) free(binding);
        binding._profile_data = profile;
        binding._quiet_limit = Duration.zero;
        binding._bound_device = device;

        Element voltage, broken, current;
        foreach (i, e; [&voltage, &broken, &current])
            assert(binding.add_handler(null, e, profile.element_desc(i), 0).valid);
        binding.elements[1].length = 0;     // fails to decode between the other two

        Observer observer = Observer(&voltage, &current);
        voltage.subscribe(&observer.receive);
        online.subscribe(&observer.receive);

        AA55Request request;
        request.control_code = GoodWeControlCode.read;
        request.function_code = GoodWeFunctionCode.running_info;
        ubyte[3] response = [10, 0, 11];
        binding.response_handler(true, request, getTime(), response[], null);
        assert(observer.calls == 2 && observer.torn == 0);
        response = [20, 0, 21];
        binding.response_handler(true, request, getTime(), response[], null);
        assert(observer.calls == 3 && observer.torn == 0 && !broken.has_value);

        // no scope is left open: the next write is delivered at once
        voltage.write_sample(ubyte(30));
        assert(observer.calls == 4);

        online.unsubscribe(&observer.receive);
        voltage.teardown();
        binding._bound_device = null;
        binding._profile_data = null;
    }
}
