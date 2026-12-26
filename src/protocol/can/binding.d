module protocol.can.binding;

version (can):

import urt.array;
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

import protocol.can.iface;

import router.iface;
import router.iface.packet;

//version = DebugCANBinding;

nothrow @nogc:


struct ElementDesc_CAN
{
    uint message_id;
    ubyte offset;
    ubyte length;       // wire byte span at offset; the map carries it, the desc doesn't
    ushort desc = 0xFFFF;
}

final class CANBinding : ProfileBinding
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("profile", profile),
                                 Prop!("model", model));
nothrow @nogc:

    ~this() {}

    enum type_name = "can-binding";
    enum path = "/binding/can";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!CANBinding, id, flags);
        _quiet_limit = 30.seconds;
    }

    final inout(CANInterface) iface() inout pure
        => _iface.get;
    final void iface(CANInterface value)
    {
        if (_iface.get is value)
            return;
        if (_subscribed)
        {
            _iface.unsubscribe(&iface_state_change);
            _iface.unsubscribe(&packet_handler);
            _subscribed = false;
        }
        _iface = value;
        mark_set!(typeof(this), "interface")();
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
        return _iface.get !is null && !_profile_name.empty && !_device.empty;
    }

    override CompletionStatus startup()
    {
        CompletionStatus materialised = materialise();
        if (materialised != CompletionStatus.complete)
            return materialised;

        CANInterface i = _iface.get;
        if (!i || !i.running)
            return CompletionStatus.continue_;

        i.subscribe(&packet_handler, PacketFilter(type: PacketType.unknown, direction: PacketDirection.incoming));
        i.subscribe(&iface_state_change);
        _subscribed = true;

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_subscribed)
        {
            _iface.unsubscribe(&iface_state_change);
            _iface.unsubscribe(&packet_handler);
            _subscribed = false;
        }
        elements.clear();
        return super.shutdown();
    }

protected:
    final override const(char)[] profile_name() const pure
        => _profile_name[];
    final override const(char)[] model_name() const pure
        => _model_name[];

    final override FormatId add_handler(Device device, Element* e, ref const ElementDesc desc, ubyte)
    {
        import protocol.can : can_section_kind;

        if (desc.kind != can_section_kind)
            return FormatId.invalid;
        ref const ElementDesc_CAN can = _profile_data.get_section!ElementDesc_CAN(can_section_kind, desc.element);
        if (can.desc == 0xFFFF)
            return FormatId.invalid; // spelling didn't compile; the profile load already warned

        SampleDesc sd = desc_by_index(can.desc);
        if (!e.format.valid)
            e.format = sd.format;

        SampleElement* se = &elements.pushBack();
        se.element = e;
        se.id = can.message_id;
        se.offset = can.offset;
        se.length = can.length;
        se.desc = sd;

        return sd.format;
    }

private:

    ObjectRef!CANInterface _iface;
    String _profile_name;
    String _model_name;

    bool _subscribed;

    Array!SampleElement elements;

    struct SampleElement
    {
        Element* element;
        uint id;
        ubyte offset;
        ubyte length;
        SampleDesc desc;
    }

    void iface_state_change(ActiveObject obj, StateSignal signal)
    {
        if (signal == StateSignal.offline)
        {
            set_device_online(false);
            restart();
        }
    }

    void packet_handler(const(Packet)* p, BaseInterface i, PacketDirection dir, void* u)
    {
        if (p.type != PacketType.can)
            return;

        ref can = p.hdr!CANFrame;
        bool matched;
        foreach (ref e; elements)
        {
            if (e.id != can.id)
                continue;
            matched = true;

            assert(e.offset + e.length <= p.length, "message too small for element data?!");
            const(void)[] wire = p.data[e.offset .. e.offset + e.length];
            SysTime t = cast(SysTime)p.creation_time;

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
                char[64] buf = void;
                el.value(Variant(sample_text(wire, e.desc, buf)), t);
            }
            else
            {
                // user records box at the Element until a typed wide path exists
                ubyte[64] rec = void;
                if (fmt.stride <= rec.length && sample_record(wire, e.desc, rec[0 .. fmt.stride]))
                    el.value(box_record(rec.ptr, *fmt), t);
            }

            version (DebugCANBinding)
                log.debugf("sample - offset: {0} element: {1} = {2}", e.offset, el.id, el.value);
        }

        if (matched)
            note_activity();
    }

    unittest
    {
        import protocol.can : CANProtocolModule, can_section_kind;
        import urt.mem : alloc, free;

        if (!can_section_kind)
            can_section_kind = register_profile_section("can", alloc!CANProtocolModule());
        Profile* profile = parse_profile("elements:\n\tcan: 42, 0, u8\tdesc: level\n", "can-first-sample");
        assert(profile);
        scope(exit) free(profile);
        CANBinding binding = alloc!CANBinding(CID(1));
        scope(exit) free(binding);
        binding._profile_data = profile;
        binding._quiet_limit = Duration.zero;

        Element level;
        assert(binding.add_handler(null, &level, profile.element_desc(0), 0).valid);
        assert(level.format.valid && level.record_update() == SysTime() && level.record_value().isNull);

        ubyte[1] zero;
        StackPacket frame;
        frame.init!CANFrame(zero[]).id = 42;
        binding.packet_handler(&frame.packet, null, PacketDirection.incoming, null);
        assert(level.record_update() != SysTime() && level.record_value().asLong == 0);
    }
    unittest
    {
        import protocol.can : CANProtocolModule, can_section_kind;
        import urt.mem : alloc, free;

        // a value must end within the 8 bytes of a frame
        if (!can_section_kind)
            can_section_kind = register_profile_section("can", alloc!CANProtocolModule());
        Profile* profile = parse_profile("elements:\n\tcan: 42, 0, u64\tdesc: a\n\tcan: 42, 7, u8\tdesc: b\n\tcan: 42, 0, u16[128]\tdesc: c\n"
            ~ "\tcan: 42, 4, u64\tdesc: d\n\tcan: 42, 7, u16\tdesc: e\n\tcan: 42, 8, u8\tdesc: f\n", "can-spans");
        assert(profile);
        scope(exit) free(profile);
        CANBinding binding = alloc!CANBinding(CID(1));
        scope(exit) free(binding);
        binding._profile_data = profile;
        binding._quiet_limit = Duration.zero;

        Element[6] values;
        foreach (i, ref e; values)
            assert(binding.add_handler(null, &e, profile.element_desc(i), 0).valid == (i < 2));

        ubyte[8] payload = 1;
        StackPacket frame;
        frame.init!CANFrame(payload[]).id = 42;
        binding.packet_handler(&frame.packet, null, PacketDirection.incoming, null);
        assert(values[0].read!ulong() == 0x0101010101010101 && values[1].read!ubyte() == 1);
    }
}
