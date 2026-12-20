module protocol.ble.binding;

version (ble):

import urt.array;
import urt.log;
import urt.meta : AliasSeq;
import urt.string;
import urt.time;
import urt.uuid;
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

import protocol.ble.att : ATTError, GattProps;
import protocol.ble.client;
import router.iface;
import router.iface.mac;


nothrow @nogc:


struct ElementDesc_BLE
{
    GUID service_uuid;
    GUID char_uuid;
    ubyte offset;
    ubyte length;
    ushort desc = 0xFFFF;
}

// Fixed-width BTHome v2 objects used by the WS90. Unknown IDs cannot be
// skipped because the wire format does not include an object length.
package ubyte bthome_width(ubyte id)
{
    static immutable ubyte[0x60] widths = [
        0x00: 1, 0x01: 1, 0x20: 1, 0x2E: 1, 0x46: 1,
        0x08: 2, 0x0C: 2, 0x44: 2, 0x45: 2, 0x5E: 2, 0x5F: 2,
        0x04: 3, 0x05: 3];
    return id < widths.length ? widths[id] : 0;
}

struct ElementDesc_BTHome
{
    ubyte id;
    ubyte occurrence;
    ushort desc = ushort.max;
}

// A connected peripheral usually stops advertising, so the binding connects only
// to read each characteristic once or to write, and stays connected only for notifications.
final class BLEBinding : ProfileBinding
{
    alias Properties = AliasSeq!(Prop!("peer", peer),
                                 Prop!("interface", iface),
                                 Prop!("profile", profile),
                                 Prop!("model", model));
nothrow @nogc:

    ~this() {}

    enum type_name = "ble-binding";
    enum path = "/binding/ble";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BLEBinding, id, flags);
    }

    final MACAddress peer() const pure
        => _peer;
    final void peer(MACAddress value)
    {
        if (_peer == value)
            return;
        _peer = value;
        mark_set!(typeof(this), "peer")();
        restart();
    }

    final inout(BaseInterface) iface() inout pure
        => _iface;
    final void iface(BaseInterface value)
    {
        if (_iface is value)
            return;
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
        => cast(bool)_peer && !_profile_name.empty && !_device.empty;

    override CompletionStatus startup()
    {
        CompletionStatus status = materialise();
        if (status != CompletionStatus.complete)
            return status;
        if (!_gatt.length && !_adverts.length)
        {
            _fail_reason = "Profile has no usable BLE mappings";
            return CompletionStatus.error;
        }
        if (!_adverts.length && !_iface)
        {
            _fail_reason = "GATT elements need an interface";
            return CompletionStatus.error;
        }

        // broadcasts arrive on a fixed interval, so their silence is meaningful;
        // GATT values may only arrive on change
        if (!(_props_set & (1UL << prop_index!(BLEBinding, "offline-timeout"))))
            _quiet_limit = _adverts.length ? 60.seconds : Duration.zero;
        publish_network();
        foreach (ref e; _gatt[])
        {
            set_writable(e, false);
            if (e.maybe_writable && _iface)
                e.element.subscribe(&element_changed);
        }
        if (_iface)
            step(MonoTime.init);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_step_armed)
            g_app.cancel(&step);
        _step_armed = false;
        close_client();
        foreach (ref e; _gatt[])
            e.element.unsubscribe(&element_changed);
        _gatt.clear();
        _adverts.clear();
        _packet_id = ushort.max;
        if (_rssi)
            _rssi.invalidate();     // the next peer reports its own
        _rssi = _link = null;
        return super.shutdown();
    }

    package void on_advert(const(ubyte)[] data, short rssi)
    {
        byte dbm = cast(byte)rssi;
        if (_rssi)
            _rssi.value = dbm;
        if (!_adverts.length || data.length < 3 || (data[0] & 0xF7) != 0x40)
            return;
        data = data[1 .. $];
        ushort packet_id = ushort.max;
        if (data[0] == 0)
        {
            packet_id = data[1];
            if (packet_id == _packet_id && getTime() - _last_activity < 5.seconds)
                return;
            data = data[2 .. $];
        }

        // the first pass validates the sorted object stream, the second publishes it
        bool matched;
        foreach (publish; 0 .. 2)
        {
            ubyte previous;
            uint occurrence;
            for (size_t i = 0; i < data.length; )
            {
                ubyte id = data[i++];
                ubyte width = bthome_width(id);
                if (!id || id < previous || !width || i + width > data.length)
                    return;
                occurrence = id == previous ? occurrence + 1 : 0;
                previous = id;
                foreach (ref e; _adverts[])
                {
                    if (!publish || e.obj.id != id || e.obj.occurrence != occurrence)
                        continue;
                    store_sample(e.element, data[i .. i + width], e.desc, getSysTime());
                    matched = true;
                }
                i += width;
            }
        }
        if (matched)
        {
            _packet_id = packet_id;
            note_activity();
        }
    }

protected:
    final override const(char)[] profile_name() const pure
        => _profile_name[];
    final override const(char)[] model_name() const pure
        => _model_name[];

    final override FormatId add_handler(Device device, Element* e, ref const ElementDesc desc, ubyte)
    {
        import protocol.ble : ble_section_kind, bthome_section_kind;

        const(ElementDesc_BLE)* ble;
        const(ElementDesc_BTHome)* obj;
        ushort index = ushort.max;
        if (desc.kind == ble_section_kind)
        {
            ble = &_profile_data.get_section!ElementDesc_BLE(desc.kind, desc.element);
            index = ble.desc;
        }
        else if (desc.kind == bthome_section_kind)
        {
            obj = &_profile_data.get_section!ElementDesc_BTHome(desc.kind, desc.element);
            index = obj.desc;
        }
        if (index == ushort.max)
            return FormatId.invalid;

        SampleDesc sd = desc_by_index(index);
        if (ble)
        {
            ref GattElement g = _gatt.extend(1)[0];
            g.element = e;
            g.ble = ble;
            g.desc = sd;
            // a write replaces the whole characteristic, so a slice of one cannot be written
            g.maybe_writable = (desc.access & manager.profile.Access.write) && !ble.offset && ble.length <= max_write && sd.fmt.is_scalar;
        }
        else
        {
            ref AdvertElement a = _adverts.extend(1)[0];
            a.element = e;
            a.obj = obj;
            a.desc = sd;
        }

        if (!e.format.valid)
            e.format = sd.format;
        return sd.format;
    }

private:
    enum Duration resume_delay = 5.seconds;
    enum max_write = 20;    // fits the default ATT MTU

    struct GattElement
    {
        Element* element;
        const(ElementDesc_BLE)* ble;    // in the profile, which outlives this
        SampleDesc desc;
        bool maybe_writable;    // the mapping allows it; the peer may not
        ushort handle;
        bool need_read = true;
        bool notifies;
        bool readable;
        bool peer_writable;
        bool verified;          // this connection has read a value of exactly the mapped length
        bool dirty;             // the element holds a value the peer has not been sent
        bool writing;
        bool refused;           // unset because an edit was dropped; only a read may fill it
    }

    struct AdvertElement
    {
        Element* element;
        const(ElementDesc_BTHome)* obj;
        SampleDesc desc;
    }

    MACAddress _peer;
    ObjectRef!BaseInterface _iface;
    String _profile_name;
    String _model_name;

    BLEClient _client;
    Element* _rssi;
    Element* _link;
    ushort _packet_id = ushort.max;
    ushort _pending;    // handle of the outstanding request
    bool _step_armed;

    Array!GattElement _gatt;
    Array!AdvertElement _adverts;

    bool has_work() const pure
    {
        foreach (ref e; _gatt[])
        {
            if (e.need_read || e.notifies || e.dirty || e.writing)
                return true;
        }
        return false;
    }

    void schedule_step(Duration delay)
    {
        if (_step_armed || !g_app)
            return;
        g_app.schedule(getTime() + delay, &step);
        _step_armed = true;
    }

    void step(MonoTime)
    {
        _step_armed = false;
        if (!has_work())
            return close_client();
        if (_client)
            return;
        auto clients = Collection!BLEClient();
        BLEClient c = clients.alloc(clients.generate_name(name[]), cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary));
        if (!c)
            return schedule_step(resume_delay);
        c.iface = _iface.get;
        c.peer = _peer;
        clients.add(c);
        adopt_client(c);
    }

    void publish_network()
    {
        if (!_bound_device)
            return;
        DeviceBuilder b = _bound_device.edit();
        b.constant("status.network.mode", StringLit!"bluetooth");
        b.constant("status.network.bluetooth.mac_address", _peer);
        _rssi = b.element("status.network.bluetooth.rssi", register_value_format!byte());
        _link = b.element("status.network.bluetooth.status", register_value_format!(const(char)[])());
        set_link("disconnected");
        b.component("status.network", "Network");
        b.component("status.network.bluetooth", "Bluetooth");
        b.commit();
    }

    void set_link(const(char)[] status)
    {
        if (_link)
            _link.value = status;
    }

    void adopt_client(BLEClient c)
    {
        _client = c;
        c.subscribe(&client_state);
        c.on_discovery_done(&run_session);
    }

    BLEClient release_client()
    {
        BLEClient c = _client;
        if (c)
        {
            c.unsubscribe(&client_state);
            _client = null;
            _pending = 0;
            foreach (ref e; _gatt[])
            {
                e.dirty |= e.writing;
                e.writing = false;
            }
            set_link("disconnected");
        }
        return c;
    }

    void close_client()
    {
        if (BLEClient c = release_client())
            c.destroy();
    }

    // a temporary client destroys itself after leaving Running
    void client_state(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.offline && signal != StateSignal.destroyed)
            return;
        release_client();
        if (!_adverts.length)
            set_device_online(false);
        schedule_step(resume_delay);
    }

    void run_session()
    {
        set_link("connected");
        foreach (i, ref e; _gatt[])
        {
            ubyte props;
            e.handle = _client.find_characteristic(e.ble.service_uuid, e.ble.char_uuid, &props);
            if (!e.handle)
                log.warning(e.element.id, ": characteristic not found");
            // a value read on an earlier connection may have changed shape since
            e.verified = false;
            e.readable = (props & GattProps.read) != 0;
            e.peer_writable = e.maybe_writable && e.readable && (props & GattProps.write);
            e.need_read = e.readable && (e.need_read || e.dirty || e.refused);
            if (!e.peer_writable)
                refuse_writes(e);
            e.notifies = (props & (GattProps.notify | GattProps.indicate)) != 0;

            bool subscribed = !e.notifies;
            foreach (ref prior; _gatt[0 .. i])
                subscribed |= prior.handle == e.handle;
            if (!subscribed)
                _client.on_notify(e.handle, &on_value);
        }
        next_request();
    }

    void next_request()
    {
        if (_pending)
            return;
        foreach (ref e; _gatt[])
        {
            if (!e.dirty)
                continue;
            if (!e.peer_writable)
            {
                refuse_writes(e);
                continue;
            }
            if (!e.verified)
            {
                e.need_read = true;
                continue;
            }
            ubyte[max_write] wire;
            e.dirty = false;
            e.need_read = true;     // show what the peer stored
            if (!emit_sample(e.element, e.desc, wire[0 .. e.ble.length]))
            {
                drop_edit(e);
                continue;
            }
            e.writing = true;
            _pending = e.handle;
            _client.write(e.handle, wire[0 .. e.ble.length], true, &write_done);
            return;
        }
        foreach (ref e; _gatt[])
        {
            if (!e.need_read)
                continue;
            _pending = e.handle;
            _client.read(e.handle, &read_done);
            return;
        }
        // the client is mid-dispatch here; destroying it must wait for the event loop
        if (!has_work())
            schedule_step(Duration.zero);
    }

    void read_done(const(ubyte)[] value, ATTError error)
    {
        if (error == ATTError.send_failed)
            return;     // the link is lost; the next connection reads again
        ushort handle = _pending;
        _pending = 0;
        foreach (ref e; _gatt[])
        {
            if (e.handle != handle)
                continue;
            if (error != ATTError.none)
                log.warning(e.element.id, ": read failed: error=", error);
            e.verified = e.peer_writable && error == ATTError.none && value.length == e.ble.length;
            if (e.verified)
                set_writable(e, true);
            else
                refuse_writes(e);
            e.need_read = false;
            if (error == ATTError.none && value.length >= e.ble.offset + e.ble.length)
                e.refused = false;
        }
        on_value(handle, value);
        next_request();
    }

    void write_done(const(ubyte)[], ATTError error)
    {
        if (error == ATTError.send_failed)
            return;     // release_client() returns the write to the next connection
        _pending = 0;
        foreach (ref e; _gatt[])
        {
            if (!e.writing)
                continue;
            e.writing = false;
            if (error == ATTError.none)
            {
                e.refused = false;
                continue;
            }
            log.warning(e.element.id, ": write failed: error=", error);
            if (!e.dirty)
                drop_edit(e);
        }
        next_request();
    }

    void element_changed(ref const SampleUpdate update)
    {
        if (!update.value_ready)
            return;
        foreach (ref e; _gatt[])
            e.dirty |= e.element is update.element;
        if (!_client)
            schedule_step(Duration.zero);
        else if (_client.discovery_complete())
            next_request();
    }

    void set_writable(ref GattElement e, bool writable)
    {
        alias Access = manager.element.Access;
        if (_bound_device)
            _bound_device.set_binding_access(this, e.element, writable ? Access.read_write : Access.read);
    }

    void refuse_writes(ref GattElement e)
    {
        set_writable(e, false);
        if (!e.dirty)
            return;
        log.warning(e.element.id, ": peer does not accept writes");
        drop_edit(e);
    }

    // the peer does not hold this value, so the element is unset until the next read
    void drop_edit(ref GattElement e)
    {
        e.dirty = false;
        e.refused = true;
        e.need_read = e.readable;
        e.element.invalidate();
    }

    void on_value(ushort handle, const(ubyte)[] value)
    {
        foreach (ref e; _gatt[])
        {
            if (e.handle != handle)
                continue;
            if (value.length != e.ble.length)
                e.verified = false;
            if (value.length < e.ble.offset + e.ble.length)
                continue;
            if (!e.dirty && !e.writing && !e.refused)
                store_sample(e.element, value[e.ble.offset .. e.ble.offset + e.ble.length], e.desc, getSysTime(), &element_changed);
            note_activity();
        }
    }

    unittest
    {
        import urt.mem : alloc, free;
        import protocol.ble : BLEModule, ble_section_kind, bthome_section_kind;
        import protocol.ble.att;
        import protocol.ble.iface : ATTOpcode;
        import protocol.ble.device : BLEAdvEntry;

        if (!ble_section_kind)
            ble_section_kind = register_profile_section("ble", alloc!BLEModule());
        if (!bthome_section_kind)
            bthome_section_kind = register_profile_section("bthome", alloc!BLEModule());

        // A scripted peer: service 0x180F with a readable setting at 0x0012, a notifying
        // characteristic at 0x0015 (CCCD 0x0016) and a readable one mapped by slice at 0x0018.
        // tail_only: the peer has since lost all but the sliced characteristic
        static void answer_discovery(BLEClient peer, bool tail_only, ubyte level_props)
        {
            static immutable ubyte[3] mtu = [ATTOpcode.exchange_mtu_rsp, 64, 0];
            peer.test_receive(mtu[]);
            static immutable ubyte[8] svc = [ATTOpcode.read_by_group_type_rsp, 6, 0x10, 0, 0xFF, 0xFF, 0x0F, 0x18];
            peer.test_receive(svc[]);
            ubyte[23] chars = [ATTOpcode.read_by_type_rsp, 7,
                0x11, 0, GattProps.read | GattProps.write, 0x12, 0, 0x1C, 0x2A,
                0x14, 0, level_props, 0x15, 0, 0x19, 0x2A,
                0x17, 0, GattProps.read | GattProps.write, 0x18, 0, 0x1B, 0x2A];
            static immutable ubyte[9] tail = [ATTOpcode.read_by_type_rsp, 7,
                0x17, 0, GattProps.read | GattProps.write, 0x18, 0, 0x1B, 0x2A];
            peer.test_receive(tail_only ? tail[] : chars[]);
            static immutable ubyte[5] no_chars = [ATTOpcode.error_rsp, ATTOpcode.read_by_type_req, 0x18, 0, ATTError.attribute_not_found];
            peer.test_receive(no_chars[]);
            if (!tail_only)
            {
                static immutable ubyte[6] cccd = [ATTOpcode.find_information_rsp, 1, 0x16, 0, 0x02, 0x29];
                peer.test_receive(cccd[]);
            }
            static immutable ubyte[5] no_descs = [ATTOpcode.error_rsp, ATTOpcode.find_information_req, 0x17, 0, ATTError.attribute_not_found];
            peer.test_receive(no_descs[]);
        }

        static class Peer : BLEClient
        {
        nothrow @nogc:
            ubyte[32] last;
            size_t last_len;

            this() { super(CID(1)); }
            ~this() {}

            override bool att_send(const(ubyte)[] pdu)
            {
                last[0 .. pdu.length] = pdu[];
                last_len = pdu.length;
                return true;
            }

            const(ubyte)[] sent() => last[0 .. last_len];

            void discover(bool tail_only = false, ubyte level_props = GattProps.read | GattProps.write | GattProps.notify)
            {
                test_connect(64);
                answer_discovery(this, tail_only, level_props);
            }
        }

        Profile* gatt = parse_profile("elements:\n" ~
            "\tble: 180F, 2A1C, u8/RW\tdesc: mode\n" ~
            "\tble: 180F, 2A19, u8\tdesc: level\n" ~
            "\tble: 180F, 2A19, str24\tdesc: label\n" ~
            "\tble: 180F, 2A1B(1), u8/RW\tdesc: tail\n", "ble-session");
        assert(gatt);
        scope(exit) free(gatt);
        DeviceTable devices;
        DeviceBuilder db = devices.create("ble-session-device");
        Device device = db.device;
        scope(exit) free(device);
        Element* mode = db.element("mode");
        Element* level = db.element("level");
        Element* label = db.element("label");
        Element* tail = db.element("tail");
        db.commit();
        BLEBinding binding = alloc!BLEBinding(CID(1));
        binding._profile_data = gatt;
        binding._quiet_limit = Duration.zero;

        assert(binding.attach_element(device, mode, gatt.element_desc(0), 0).valid);
        assert(binding.attach_element(device, level, gatt.element_desc(1), 0).valid);
        assert(binding.attach_element(device, label, gatt.element_desc(2), 0).valid);
        assert(binding.attach_element(device, tail, gatt.element_desc(3), 0).valid);
        assert(binding.startup() == CompletionStatus.error);
        assert(binding._fail_reason == "GATT elements need an interface");
        alias Access = manager.element.Access;
        binding.set_writable(binding._gatt[0], false);
        binding.set_writable(binding._gatt[3], false);
        mode.subscribe(&binding.element_changed);

        static immutable ubyte[3] read_mode = [ATTOpcode.read_req, 0x12, 0];
        static immutable ubyte[3] read_level = [ATTOpcode.read_req, 0x15, 0];
        static immutable ubyte[5] subscribe = [ATTOpcode.write_req, 0x16, 0, 1, 0];
        static immutable ubyte[1] write_rsp = [ATTOpcode.write_rsp];

        // discovery subscribes the notifier once, then reads each characteristic once
        Peer peer = alloc!Peer();
        scope(exit) free(peer);
        binding.adopt_client(peer);
        peer.discover();
        assert(peer.sent() == subscribe[]);
        peer.test_receive(write_rsp[]);
        assert(peer.sent() == read_mode[]);
        static immutable ubyte[2] mode_rsp = [ATTOpcode.read_rsp, 4];
        assert(mode.access == Access.read);     // until a read shows the whole value
        peer.test_receive(mode_rsp[]);
        assert(mode.record_value().asLong == 4 && mode.access == Access.read_write);

        // the link drops during a read: the next connection resumes it
        assert(peer.sent() == read_level[]);
        binding.client_state(peer, StateSignal.offline);
        assert(!binding._client && !level.has_value && !binding._gatt[0].need_read && binding._gatt[1].need_read);
        Peer second = alloc!Peer();
        scope(exit) free(second);
        binding.adopt_client(second);
        second.discover();
        assert(second.sent() == subscribe[]);
        second.test_receive(write_rsp[]);
        assert(second.sent() == read_level[]);

        // one read serves every element of the characteristic
        ubyte[26] long_rsp = 'a';
        long_rsp[0] = ATTOpcode.read_rsp;
        long_rsp[1] = 50;
        second.test_receive(long_rsp[]);
        assert(level.record_value().asLong == 50 && label.has_value);
        static immutable ubyte[3] read_tail = [ATTOpcode.read_req, 0x18, 0];
        assert(second.sent() == read_tail[]);
        static immutable ubyte[3] tail_rsp = [ATTOpcode.read_rsp, 1, 9];
        second.test_receive(tail_rsp[]);
        assert(tail.record_value().asLong == 9 && tail.access == Access.read);

        // this connection has not read the setting yet, so an edit reads it first;
        // an edit made during a write follows it, and the readback waits for the last one
        static immutable ubyte[4] write7 = [ATTOpcode.write_req, 0x12, 0, 7];
        static immutable ubyte[4] write8 = [ATTOpcode.write_req, 0x12, 0, 8];
        static immutable ubyte[2] mode6 = [ATTOpcode.read_rsp, 6];
        static immutable ubyte[2] mode7 = [ATTOpcode.read_rsp, 7];
        mode.value(Variant(7));
        assert(second.sent() == read_mode[]);
        second.test_receive(mode_rsp[]);
        assert(second.sent() == write7[] && mode.record_value().asLong == 7);
        mode.value(Variant(8));
        assert(second.sent() == write7[] && mode.record_value().asLong == 8);
        second.test_receive(write_rsp[]);
        assert(second.sent() == write8[]);
        second.test_receive(write_rsp[]);
        assert(second.sent() == read_mode[]);
        second.test_receive(mode6[]);
        assert(mode.record_value().asLong == 6 && !binding._pending);   // the peer clamped it

        // a refused write reads back what the peer kept
        static immutable ubyte[5] refused = [ATTOpcode.error_rsp, ATTOpcode.write_req, 0x12, 0, ATTError.insufficient_authn];
        mode.value(Variant(8));
        assert(second.sent() == write8[]);
        second.test_receive(refused[]);
        assert(second.sent() == read_mode[] && !mode.has_value);
        second.test_receive(mode6[]);
        assert(mode.record_value().asLong == 6 && mode.access == Access.read_write);

        // a value the characteristic cannot hold is not sent
        mode.value(Variant(300));
        assert(second.sent() == read_mode[]);
        second.test_receive(mode6[]);
        assert(mode.record_value().asLong == 6);

        // the notifier keeps the link
        assert(binding.has_work());
        ubyte[28] notify = 'b';
        notify[0] = ATTOpcode.notification;
        notify[1] = 0x15;
        notify[2] = 0;
        notify[3] = 49;
        second.test_receive(notify[]);
        assert(level.record_value().asLong == 49 && label.value.asString[1] == 'b');

        // the link drops before the peer answers: the next connection reads, then writes again
        mode.value(Variant(7));
        assert(second.sent() == write7[]);
        assert(binding.release_client() is second);
        assert(binding._gatt[0].dirty && mode.access == Access.read_write);
        Peer again = alloc!Peer();
        scope(exit) free(again);
        binding.adopt_client(again);
        again.discover();
        again.test_receive(write_rsp[]);
        assert(again.sent() == read_mode[]);
        again.test_receive(mode6[]);
        assert(again.sent() == write7[] && mode.record_value().asLong == 7);
        again.test_receive(write_rsp[]);
        again.test_receive(mode7[]);
        assert(mode.record_value().asLong == 7 && !binding._pending);

        // a characteristic that has grown since is not written
        assert(binding.release_client() is again);
        mode.value(Variant(8));
        Peer grown = alloc!Peer();
        scope(exit) free(grown);
        binding.adopt_client(grown);
        grown.discover();
        grown.test_receive(write_rsp[]);
        assert(grown.sent() == read_mode[]);
        static immutable ubyte[3] mode_wide = [ATTOpcode.read_rsp, 5, 0];
        grown.test_receive(mode_wide[]);
        assert(grown.sent() == read_mode[] && mode.record_value().asLong == 5 && mode.access == Access.read);
        assert(binding.release_client() is grown);

        // nor is one the peer no longer has
        mode.value(Variant(8));

        // a notifier the peer no longer has stops holding the link, and a refused read is final
        binding._gatt[3].need_read = true;
        Peer third = alloc!Peer();
        scope(exit) free(third);
        binding.adopt_client(third);
        third.discover(true);
        assert(third.sent() == read_tail[]);
        static immutable ubyte[5] unreadable = [ATTOpcode.error_rsp, ATTOpcode.read_req, 0x18, 0, ATTError.insufficient_authn];
        third.test_receive(unreadable[]);
        assert(!binding.has_work() && tail.record_value().asLong == 9 && !mode.has_value);
        assert(binding.release_client() is third);

        // network status belongs to the peer and profile that reported it
        binding._peer = MACAddress(0x02, 0, 0, 0, 0, 1);
        binding.publish_network();
        Element* rssi = device.find_element("status.network.bluetooth.rssi");
        Element* link = device.find_element("status.network.bluetooth.status");
        assert(rssi && link && !rssi.has_value && link.value.asString == "disconnected");
        binding.on_advert(null, -60);
        binding.set_link("connected");
        assert(rssi.record_value().asLong == -60 && link.value.asString == "connected");
        binding._profile_data = null;   // owned by this test, not the registry
        binding.shutdown();
        assert(!rssi.has_value);

        // another peer with no GATT mappings starts without the old readings
        binding._bound_device = device;
        binding._peer = MACAddress(0x02, 0, 0, 0, 0, 2);
        binding.publish_network();
        assert(!rssi.has_value && link.value.asString == "disconnected");
        binding.shutdown();
        free(binding);

        // a setting that also notifies
        Profile* dual = parse_profile("elements:\n\tble: 180F, 2A19, u8/RW\tdesc: dimmer\n", "ble-dimmer");
        assert(dual);
        scope(exit) free(dual);
        DeviceBuilder dim = devices.create("ble-dimmer-device");
        Device lamp = dim.device;
        scope(exit) free(lamp);
        Element* dimmer = dim.element("dimmer");
        dim.commit();
        binding = alloc!BLEBinding(CID(1));
        binding._profile_data = dual;
        assert(binding.attach_element(lamp, dimmer, dual.element_desc(0), 0).valid);
        binding.set_writable(binding._gatt[0], false);
        dimmer.subscribe(&binding.element_changed);

        static immutable ubyte[2] is4 = [ATTOpcode.read_rsp, 4];
        static immutable ubyte[3] is_wide = [ATTOpcode.read_rsp, 4, 0];
        static immutable ubyte[4] says5 = [ATTOpcode.notification, 0x15, 0, 5];
        static immutable ubyte[5] says_wide = [ATTOpcode.notification, 0x15, 0, 6, 0];
        static immutable ubyte[3] says_none = [ATTOpcode.notification, 0x15, 0];
        static immutable ubyte[4] set7 = [ATTOpcode.write_req, 0x15, 0, 7];
        static immutable ubyte[4] set8 = [ATTOpcode.write_req, 0x15, 0, 8];
        static immutable ubyte[4] set9 = [ATTOpcode.write_req, 0x15, 0, 9];
        static immutable ubyte[5] no_write = [ATTOpcode.error_rsp, ATTOpcode.write_req, 0x15, 0, ATTError.insufficient_authn];
        static immutable ubyte[5] no_read = [ATTOpcode.error_rsp, ATTOpcode.read_req, 0x15, 0, ATTError.insufficient_authn];

        Peer bulb = alloc!Peer();
        scope(exit) free(bulb);
        binding.adopt_client(bulb);
        bulb.discover();
        bulb.test_receive(write_rsp[]);
        assert(bulb.sent() == read_level[]);
        bulb.test_receive(is4[]);
        bulb.test_receive(says5[]);
        assert(dimmer.record_value().asLong == 5 && dimmer.access == Access.read_write);

        // after a refusal only a read fills the element
        dimmer.value(Variant(7));
        assert(bulb.sent() == set7[]);
        bulb.test_receive(no_write[]);
        bulb.test_receive(says5[]);
        assert(bulb.sent() == read_level[] && !dimmer.has_value);
        bulb.test_receive(is4[]);
        assert(dimmer.record_value().asLong == 4);
        bulb.test_receive(says5[]);
        assert(dimmer.record_value().asLong == 5);

        // an edit made before that read replaces the refused one
        dimmer.value(Variant(7));
        bulb.test_receive(no_write[]);
        dimmer.value(Variant(8));
        bulb.test_receive(says5[]);
        bulb.test_receive(is4[]);
        assert(bulb.sent() == set8[] && dimmer.record_value().asLong == 8);
        bulb.test_receive(write_rsp[]);
        bulb.test_receive(says5[]);
        assert(bulb.sent() == read_level[] && dimmer.record_value().asLong == 5);
        bulb.test_receive(is4[]);

        // a notification of another length means the setting is read again before it is written
        foreach (changed; [says_wide[], says_none[]])
        {
            dimmer.value(Variant(7));
            dimmer.value(Variant(8));
            assert(bulb.sent() == set7[]);
            bulb.test_receive(changed);
            bulb.test_receive(write_rsp[]);
            assert(bulb.sent() == read_level[] && dimmer.record_value().asLong == 8);
            bulb.test_receive(is4[]);
            assert(bulb.sent() == set8[]);
            bulb.test_receive(write_rsp[]);
            bulb.test_receive(is4[]);
            assert(!binding._pending);
        }
        bulb.test_receive(says_wide[]);
        assert(dimmer.record_value().asLong == 6 && !binding._pending);
        dimmer.value(Variant(9));
        assert(bulb.sent() == read_level[]);
        bulb.test_receive(is_wide[]);
        assert(bulb.sent() == read_level[] && !binding._pending);
        assert(dimmer.record_value().asLong == 4 && dimmer.access == Access.read);

        // a failed readback leaves it unset until another connection reads it
        assert(binding.release_client() is bulb);
        dimmer.value(Variant(9));
        Peer relit = alloc!Peer();
        scope(exit) free(relit);
        binding.adopt_client(relit);
        relit.discover();
        relit.test_receive(write_rsp[]);
        relit.test_receive(is4[]);
        assert(relit.sent() == set9[]);
        relit.test_receive(no_write[]);
        relit.test_receive(says5[]);
        relit.test_receive(no_read[]);
        relit.test_receive(says5[]);
        assert(!binding._pending && !dimmer.has_value && dimmer.access == Access.read);
        assert(binding.release_client() is relit);

        // nor does one that only notifies, whether or not another edit was waiting for it
        foreach (edit; [false, true])
        {
            if (edit)
                dimmer.value(Variant(9));
            Peer mute = alloc!Peer();
            scope(exit) free(mute);
            binding.adopt_client(mute);
            mute.discover(false, GattProps.notify);
            assert(mute.sent() == subscribe[]);
            mute.test_receive(write_rsp[]);
            mute.test_receive(says5[]);
            assert(mute.sent() == subscribe[] && !binding._pending && !dimmer.has_value);
            assert(binding.release_client() is mute);
        }

        Peer last = alloc!Peer();
        scope(exit) free(last);
        binding.adopt_client(last);
        last.discover();
        last.test_receive(write_rsp[]);
        assert(last.sent() == read_level[]);
        last.test_receive(is4[]);
        assert(dimmer.record_value().asLong == 4 && dimmer.access == Access.read_write);
        assert(binding.release_client() is last);
        binding._profile_data = null;
        binding.shutdown();
        free(binding);

        Profile* prof = parse_profile("elements:\n" ~
            "\tbthome: 0x44, 0, u16/W\tdesc: wind\n" ~
            "\tbthome: 0x44, 1, u16/RW\tdesc: gust\n" ~
            "\tbthome: 0x04, 0, u24:Pa\tdesc: pressure\n" ~
            "\tbthome: 0x45, 0, s16\tdesc: temperature\n" ~
            "\tble: 180F, 2A19, u8\tdesc: level\n", "weather");
        assert(prof);
        scope(exit) free(prof);
        assert(prof.element_desc(0).access == manager.profile.Access.read);
        assert(prof.element_desc(1).access == manager.profile.Access.read);
        Profile* narrow = parse_profile("elements:\n" ~
            "\tbthome: 0x44, 0, u8\tdesc: wind\n" ~
            "\tbthome: , 0, u16\tdesc: unnamed\n" ~
            "\tbthome: 0x44, , u16\tdesc: uncounted\n" ~
            "\tble: 180F, 2A19(), u8\tdesc: level\n", "ble-narrow");
        assert(narrow);
        scope(exit) free(narrow);
        foreach (i; 0 .. 3)
            assert(narrow.get_section!ElementDesc_BTHome(bthome_section_kind, narrow.element_desc(i).element).desc == ushort.max);
        ref const ElementDesc_BLE unsliced = narrow.get_section!ElementDesc_BLE(ble_section_kind, narrow.element_desc(3).element);
        assert(unsliced.desc != ushort.max && !unsliced.offset);
        binding = alloc!BLEBinding(CID(1));
        scope(exit) free(binding);
        binding._profile_data = prof;
        assert(binding.startup() == CompletionStatus.error);
        assert(binding._fail_reason == "Profile has no usable BLE mappings");

        // one profile mixes broadcast objects and a GATT characteristic
        Element[5] readings;
        foreach (i, ref e; readings)
            assert(binding.add_handler(null, &e, prof.element_desc(i), 0).valid);
        assert(binding._adverts.length == 4 && binding._gatt.length == 1);
        assert(binding.startup() == CompletionStatus.complete);  // broadcasts need no interface
        assert(binding._quiet_limit == 60.seconds);

        // Captured WS90 advertisements, including Flags and Service Data.
        static immutable ubyte[27] wind = [2, 1, 6, 23, 0x16, 0xD2, 0xFC,
            0x40, 0, 22, 5, 0xE8, 3, 0, 0x20, 0, 0x44, 0, 0, 0x44, 60, 0, 0x46, 0, 0x5E, 0xEC, 0x13];
        static immutable ubyte[30] air = [2, 1, 6, 26, 0x16, 0xD2, 0xFC,
            0x40, 0, 23, 1, 70, 4, 0xA6, 0x85, 1, 8, 0x3D, 7, 0x0C, 100, 0,
            0x2E, 76, 0x45, 230, 0, 0x5F, 0, 0];
        BLEAdvEntry dev;
        auto data = dev.parse_ad_payload(wind[]);
        assert(!dev.parse_ad_payload(wind[0 .. $-1]).length);
        ubyte[28] trailing;
        trailing[0 .. wind.length] = wind[];
        assert(dev.parse_ad_payload(trailing[]) == data);
        trailing[$-1] = 2;
        assert(!dev.parse_ad_payload(trailing[]).length);
        binding.on_advert(data[0 .. $-1], -60);
        ubyte[20] encrypted;
        encrypted[] = data[];
        encrypted[0] = 0x41;
        binding.on_advert(encrypted[], -60);
        assert(!readings[0].has_value && !readings[1].has_value);
        binding.on_advert(data, -60);
        assert(readings[0].has_value && readings[0].record_value().asLong == 0);
        assert(readings[1].record_value().asLong == 60 && !readings[2].has_value);
        auto stamp = readings[1].record_update();
        binding.on_advert(data, -60);
        binding.on_advert(dev.parse_ad_payload(air[]), -60);
        assert(readings[1].record_update() == stamp);
        assert(readings[2].record_value().asLong == 99750);
        assert(readings[3].record_value().asLong == 230);
        assert(!readings[4].has_value);

        // a second application cannot start on Windows
        version (linux)
            test_lifecycle(&answer_discovery);
    }

    version (unittest) version (linux)
    static void test_lifecycle(void function(BLEClient, bool, ubyte) nothrow @nogc answer_discovery)
    {
        import protocol.ble.iface;
        import router.iface.priority_queue : QueuedFrame;
        import urt.mem : alloc, free;

        static final class Radio : BLEInterface
        {
            enum type_name = "ble-binding-test-radio";
        nothrow @nogc:

            ubyte[3] last;
            ubyte last_write;
            uint connects, disconnects;

            this(CID id, ObjectFlags flags = ObjectFlags.none)
            {
                super(collection_type_info!Radio, id, flags);
                startup();
                _state = State.running;
            }
            ~this() {}

        protected:
            override bool submit_frame(QueuedFrame* frame)
            {
                ref f = frame.packet.hdr!BLEFrame;
                connects += f.kind == BLEFrameKind.advert;
                disconnects += f.kind == BLEFrameKind.control;
                if (f.kind == BLEFrameKind.att && frame.packet.data.length == last.length)
                    last[] = cast(const(ubyte)[])frame.packet.data;
                if (f.kind == BLEFrameKind.att && frame.packet.data.length == 4)
                    last_write = (cast(const(ubyte)[])frame.packet.data)[3];
                _queue.complete(frame.tag, MessageState.complete);
                return true;
            }
        }

        auto app = create_application();
        scope(exit) shutdown_application();
        auto clients = Collection!BLEClient();
        Radio radio = Collection!Radio().create("ble-binding-test-radio");
        Profile* gatt = parse_profile("elements:\n" ~
            "\tble: 180F, 2A1C, u8/RW\tdesc: mode\n" ~
            "\tble: 180F, 2A1B(1), u8\tdesc: tail\n", "ble-lifecycle");
        assert(gatt);
        DeviceTable devices;
        DeviceBuilder db = devices.create("ble-lifecycle-device");
        Device device = db.device;
        Element* mode = db.element("mode");
        Element* tail = db.element("tail");
        db.commit();
        BLEBinding binding = Collection!BLEBinding().alloc("ble-lifecycle");
        scope(exit)
        {
            binding._profile_data = null;
            binding.shutdown();
            free(binding);
            free(device);
            free(gatt);
            radio.destroy();
            clients.update_all();
            Collection!BaseInterface().update_all();
        }
        binding._profile_data = gatt;
        binding._iface = radio;
        binding._peer = MACAddress(0x02, 0, 0, 0, 0, 1);
        assert(binding.attach_element(device, mode, gatt.element_desc(0), 0).valid);
        assert(binding.attach_element(device, tail, gatt.element_desc(1), 0).valid);
        assert(binding.startup() == CompletionStatus.complete);

        BLEClient connect()
        {
            BLEClient c = binding._client;
            assert(c);
            clients.update_all();
            clients.update_all();
            answer_discovery(c, false, GattProps.read | GattProps.write | GattProps.notify);
            clients.update_all();
            assert(c.running);
            return c;
        }

        static immutable ubyte[3] read_mode = [ATTOpcode.read_req, 0x12, 0];
        static immutable ubyte[3] read_tail = [ATTOpcode.read_req, 0x18, 0];
        static immutable ubyte[2] mode_rsp = [ATTOpcode.read_rsp, 4];
        static immutable ubyte[3] tail_rsp = [ATTOpcode.read_rsp, 1, 9];

        // the link drops during the second read, and the client goes with it
        BLEClient first = connect();
        assert(radio.connects == 1 && radio.last == read_mode);
        first.test_receive(mode_rsp[]);
        assert(mode.record_value().asLong == 4 && radio.last == read_tail);
        StackPacket p;
        ref f = p.init!BLEFrame(null);
        f.kind = BLEFrameKind.control;
        f.code = BLEControl.disconnected;
        first.incoming_frame(&p.packet, radio);
        assert(!binding._client);

        // the reconnect is scheduled, but not due yet
        app.process_due();
        assert(!binding._client && app.cancel(&binding.step) == 1);
        binding.step(getTime());

        // the new client reads only what is outstanding, then the event loop closes it
        radio.last = 0;
        BLEClient second = connect();
        assert(radio.connects == 2 && radio.last == read_tail);
        second.test_receive(tail_rsp[]);
        assert(tail.record_value().asLong == 9 && binding._client is second && !radio.disconnects);
        app.process_due();
        assert(!binding._client && radio.disconnects == 1);
        app.process_due();
        clients.update_all();
        assert(!binding._client && radio.connects == 2);

        // an edit reconnects, writes, reads back and closes
        mode.value(Variant(7));
        assert(mode.access == manager.element.Access.read_write && !binding._client);
        app.process_due();
        BLEClient third = connect();
        assert(radio.connects == 3 && radio.last == read_mode);
        third.test_receive(mode_rsp[]);
        assert(radio.last_write == 7);
        static immutable ubyte[1] write_rsp = [ATTOpcode.write_rsp];
        third.test_receive(write_rsp[]);
        static immutable ubyte[2] mode7 = [ATTOpcode.read_rsp, 7];
        third.test_receive(mode7[]);
        assert(mode.record_value().asLong == 7);
        app.process_due();
        assert(!binding._client && radio.disconnects == 2);
    }
}
