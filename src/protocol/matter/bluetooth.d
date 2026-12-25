// Reaches a device that has no network yet: finds it by its setup code, and carries Matter's messages to it.
module protocol.matter.bluetooth;

version (matter):
version (ble):

import urt.array : contains;
import urt.endian : littleEndianToNative;
import urt.hash : fnv1a;
import urt.time;
import urt.uuid;

import manager : g_app;
import manager.base;
import manager.collection;
import manager.expression : NamedArgument;

import protocol.ble.att;
import protocol.ble.client;
import protocol.ble.device : ADType;
import protocol.ble.iface;
import protocol.matter.btp;
import protocol.matter.onboarding : SetupCode;

import router.iface;
import router.iface.mac;
import router.iface.packet;

nothrow @nogc:


struct BluetoothLink
{
    // Called with null once messages can be sent, and with a reason when the link has failed. It never fails inside a call to it.
    alias StateHandler = void delegate(const(char)[] failure) nothrow @nogc;
    alias MessageHandler = void delegate(ubyte[] message) nothrow @nogc;

nothrow @nogc:
    @disable this(this);

    ~this()
    {
        close();
    }

    // The handlers may free this. `skip` has the instances that are known not to be the device, and must outlive the search.
    // `not_found` is the reason to fail with when no other device has the code.
    bool open(BLEInterface radio, ref const SetupCode code, const(uint)[] skip, const(char)[] not_found, StateHandler on_state, MessageHandler on_message)
    {
        PacketFilter filter;
        filter.type = PacketType.ble;
        if (!radio.subscribe(&on_advert, filter))
            return false;
        radio.want_scan(&this, true);
        _radio = radio;
        _looking = true;
        _code = code;
        _code.passcode = 0;
        _skip = skip;
        _not_found = not_found;
        _on_state = on_state;
        _on_message = on_message;
        _btp.on_write = &write;
        _deadline = getTime() + search_timeout;
        arm();
        return true;
    }

    // Safe to repeat. The last message no longer needs to stay as it is.
    void close()
    {
        g_app.cancel(&on_timer);
        stop_looking();
        _tx = 0;
        _failure = null;
        if (auto client = _client)
        {
            _client = null;
            client.unsubscribe(&on_client);
            client.clear_notify(_rx);
            client.destroy();
        }
    }

    // `message` must stay as it is until the device answers.
    bool send(const(ubyte)[] message)
    {
        const bool ok = _tx && _btp.send(message, getTime());
        arm();
        return ok;
    }

    // Tells apart the devices that a setup code finds.
    uint instance() const pure
        => _instance;

private:
    enum search_timeout = 10.seconds;
    enum connect_timeout = 20.seconds;

    static immutable GUID write_id = GUID(0x18EE2EF5, 0x263D, 0x4559, [0x95, 0x9F, 0x4F, 0x9C, 0x42, 0x9F, 0x9D, 0x11]);
    static immutable GUID read_id = GUID(0x18EE2EF5, 0x263D, 0x4559, [0x95, 0x9F, 0x4F, 0x9C, 0x42, 0x9F, 0x9D, 0x12]);

    ObjectRef!BLEInterface _radio;
    bool _looking;
    BLEClient _client;
    ushort _tx, _rx;
    bool _open;
    uint _instance;
    MonoTime _deadline;                 // until it is open
    SetupCode _code;
    const(uint)[] _skip;
    const(char)[] _not_found;
    const(char)[] _failure;
    StateHandler _on_state;
    MessageHandler _on_message;
    Btp _btp;

    void stop_looking()
    {
        auto radio = _radio.get;
        if (_looking && radio)
        {
            radio.unsubscribe(&on_advert);
            radio.want_scan(&this, false);
        }
        _looking = false;
    }

    void on_advert(const(Packet)* p, BaseInterface radio, PacketDirection, void*)
    {
        ref f = p.hdr!BLEFrame;
        if (_client || f.kind != BLEFrameKind.advert || !advertises(cast(const(ubyte)[])p.data, _code))
            return;
        const uint instance = fnv1a(f.src.b[]);
        if (_skip.contains(instance))
            return;
        _instance = instance;
        MACAddress peer = f.src;
        stop_looking();
        _client = Collection!BLEClient().create(Collection!BLEClient().generate_name("matter"), cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary),
                                                NamedArgument("interface", radio), NamedArgument("peer", peer));
        if (!_client)
            return fail("The Bluetooth connection could not be made");
        _client.subscribe(&on_client);
        _deadline = getTime() + connect_timeout;
        arm();
    }

    void on_client(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.online)
        {
            const service = uuid16_to_guid(matter_service);
            _tx = _client.find_characteristic(service, write_id);
            _rx = _client.find_characteristic(service, read_id);
            const ubyte[9] request = Btp.handshake(_client.att_mtu);
            if (!_tx || !_rx || !_client.write(_tx, request, true, &on_handshake))
                fail("The device does not speak Matter over Bluetooth");
        }
        else if (signal == StateSignal.offline || signal == StateSignal.destroyed)
        {
            // it is on its way out by itself
            _client.unsubscribe(&on_client);
            _client = null;
            fail("The Bluetooth connection was lost");
        }
    }

    // The device answers when we subscribe, and must have the request before that.
    void on_handshake(const(ubyte)[], ATTError error)
    {
        if (error)
            fail("The device does not speak Matter over Bluetooth");
        else
            _client.on_notify(_rx, &on_segment);
    }

    void on_segment(ushort, const(ubyte)[] segment)
    {
        ubyte[] message;
        if (!_btp.receive(segment, getTime(), message))
            return fail(_open ? "The device sent something wrong over Bluetooth" : "The device does not speak Matter over Bluetooth");
        const bool opened = !_open;
        _open = true;
        arm();
        if (opened)
            _on_state(null);
        else if (message)
            _on_message(message);
    }

    bool write(const(ubyte)[] segment)
        => _client && _client.write(_tx, segment, true, &on_written);

    void on_written(const(ubyte)[], ATTError error)
    {
        if (error || !_btp.written(getTime()))
            return fail("The Bluetooth connection was lost");
        arm();
    }

    void on_timer(MonoTime)
    {
        const MonoTime now = getTime();
        if (_failure)
            _on_state(_failure);
        else if (!_open && _radio && _radio.scan_paused)
        {
            // nothing is heard or connected until another device has joined
            _deadline = now + (_client ? connect_timeout : search_timeout);
            arm();
        }
        else if (!_open)
            fail(_client ? "The Bluetooth connection could not be made" : _not_found);
        else if (_btp.tick(now))
            arm();
        else
            fail("The device does not answer");
    }

    void arm()
    {
        if (_failure)
            return;
        g_app.cancel(&on_timer);
        MonoTime when = _deadline;
        if (!_open || _btp.next_deadline(when))
            g_app.schedule(when, &on_timer);
    }

    void fail(const(char)[] reason)
    {
        close();
        _failure = reason;
        g_app.schedule(getTime(), &on_timer);
    }
}


private:

enum ushort matter_service = 0xFFF6;

// Whether this advertises a device in pairing mode that the code could be for.
bool advertises(const(ubyte)[] payload, ref const SetupCode code) pure
{
    while (payload.length > 1 && payload[0] && payload[0] < payload.length)
    {
        const(ubyte)[] section = payload[1 .. 1 + payload[0]];
        payload = payload[1 + payload[0] .. $];
        // the service, a 0 for this kind of advertisement, and the discriminator below the version
        if (section[0] != ADType.service_data_16 || section.length < 6 || section[1 .. 3][0 .. 2].littleEndianToNative!ushort != matter_service || section[3])
            continue;
        const uint discriminator = section[4 .. 6][0 .. 2].littleEndianToNative!ushort & 0xFFF;
        return code.short_discriminator ? discriminator >> 8 == code.discriminator : discriminator == code.discriminator;
    }
    return false;
}


unittest
{
    immutable ubyte[14] payload = [2, 0x01, 0x06, 10, 0x16, 0xF6, 0xFF, 0x00, 0x00, 0x0F, 0xF1, 0xFF, 0x00, 0x80];
    assert(advertises(payload, SetupCode(1, 0xF00, false)) && advertises(payload, SetupCode(1, 0xF, true)));
    assert(!advertises(payload, SetupCode(1, 0xF01, false)) && !advertises(payload, SetupCode(1, 0xE, true)));
    foreach (n; 0 .. payload.length)
        assert(!advertises(payload[0 .. n], SetupCode(1, 0xF00, false)));
    ubyte[14] other = payload;
    other[7] = 1;               // another kind of advertisement
    assert(!advertises(other, SetupCode(1, 0xF00, false)));
}
