module protocol.tesla.vehicle_session;

import urt.array;
import urt.crypto.aes : aes_gcm_encrypt;
import urt.crypto.random : crypto_random_bytes;
import urt.digest.hmac;
import urt.digest.sha;
import urt.lifetime : move;
import urt.log;
import urt.result;
import urt.si;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.component;
import manager.device;
import manager.element;
import manager.features : has;
import manager.secret;

import protocol.ble;
import protocol.ble.att : ATTError;
import protocol.ble.client;
import protocol.ble.device;
import protocol.ble.iface;
import protocol.tesla.vehicle_codec;
import protocol.tesla.vehicle_crypto;
import protocol.tesla.vehicle_current;
import protocol.tesla.vehicle_device : find_vehicle_element, vehicle_element, vehicle_element_unit;
import protocol.tesla.vehicle_scanner;
import protocol.tesla.vehicle_telemetry;
public import protocol.tesla.vehicle_retry;

import router.iface;
import router.iface.mac;
import router.iface.packet;

import tools.protobuf;

static assert(has!"tesla_vehicle", "Tesla vehicle BLE requires an AES-GCM/ECDH P-256 crypto backend");

nothrow @nogc:

class TeslaVehicleSession : ActiveObject
{
nothrow @nogc:

    ~this() {}

    enum type_name = "tesla-vehicle-session";
    enum path = "/protocol/tesla/session";
    enum collection_id = CollectionType.tesla_vehicle_session;

    enum Phase : ubyte
    {
        connecting,
        gatt_ready,
        session_info_xchg,
        awaiting_approval,
        info_xchg,
        ready,
        failed,
    }

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!TeslaVehicleSession, id, flags);
    }

    final const(char)[] vin() const pure
        => name[];

    final MACAddress peer() const pure
        => _peer;

    final inout(BLEClient) client() inout pure
        => _client;

    final Phase session_state() const pure
        => _phase;

    final inout(TeslaVehicleScanner) scanner() inout pure
        => _scanner;

    final bool is_ready() const pure => _phase == Phase.ready;

    final bool has_charge_state() const pure => _has_charge_state;
    final bool has_climate_state() const pure => _has_climate_state;
    final ref const(TeslaChargeState) charge_state() const pure => _charge_state;

    // one at a time: replies carry no sample time, so an overtaken one would pass for a change at the car
    bool refresh_charge_state()
        => charge_reply_deadline() <= getTime() && send_command(VehicleCommandKind.get_charge_state);

    bool refresh_climate_state()
        => send_command(VehicleCommandKind.get_climate_state);

    bool refresh_vehicle_state()
    {
        if (!select_vehicle_category(getTime()))
            return false;
        bool sent = send_command(VehicleCommandKind.get_vehicle_state, _vehicle_category);
        if (sent)
            _vehicle_category = (_vehicle_category + 1) % 4;
        return sent;
    }

    final bool charging_start()
        => send_command(VehicleCommandKind.charging_start);
    final bool charging_stop()
        => send_command(VehicleCommandKind.charging_stop);

    // Not ours until this session has read the car's own setting, nor while the user's holds.
    final bool owns_charge_current()
    {
        const(ChargeCurrent)* current = _scanner ? _scanner.charge_current(name[]) : null;
        return _has_charge_current && current && !current.overridden;
    }

    final bool set_charging_amps(int amps)
    {
        if (!owns_charge_current)
            return false;
        if (!send_command(VehicleCommandKind.set_charging_amps, amps))
            return false;
        _scanner.charge_current(name[]).command(amps, getTime());
        return true;
    }

    final bool climate_power(bool enabled)
        => send_command(VehicleCommandKind.climate_power, 0, enabled);

    final bool climate_temperature(float celsius)
        => send_command(VehicleCommandKind.climate_temperature, 0, false, celsius);

    final bool schedule_charging(bool enabled, TimeOfDay start)
    {
        int minutes_after_midnight = cast(int)start.hour * 60 + start.minute;
        return send_command(VehicleCommandKind.schedule_charging, minutes_after_midnight, enabled);
    }

    final MonoTime last_seen() const pure
        => _last_seen;

package:
    final void reset_retry_status()
    {
        _fault = null;
        _phase = Phase.failed;
        _pending_commands[] = PendingCommand.init;
        restart();
        write_status();
    }

    final void attach(TeslaVehicleScanner scanner, MACAddress peer)
    {
        _scanner = scanner;
        _peer = peer;
        _last_seen = getTime();
    }

    final void mark_seen(MACAddress peer)
    {
        _last_seen = getTime();
        if (_peer == peer)
            return;

        log.info("Tesla vehicle '", name[], "' changed BLE address from ", _peer, " to ", peer, ", reconnecting");
        _peer = peer;
        restart();
    }

protected:
    const(VehicleRetryState)* retry_state() const pure
        => _scanner ? _scanner.retry_state(name[]) : null;

    VehicleRetryState* retry_state()
        => _scanner ? _scanner.retry_state(name[]) : null;

    bool signer_unchanged()
    {
        const Secret key = _scanner ? _scanner.secret : null;
        if (key && key.public_key_raw == _signer_pubkey[])
            return true;
        fail_session("Vehicle key changed; establishing a new session");
        return false;
    }

    override bool validate() const
    {
        const(VehicleRetryState)* retry = retry_state();
        return _scanner !is null && cast(bool)_peer && (!retry || retry.failures[0].available(getTime()));
    }

    override const(char)[] status_message() const
    {
        if (const(VehicleRetryState)* retry = retry_state())
            if (retry.status.length)
                return retry.status[];
        if (_state != State.starting && _state != State.running)
            return super.status_message();

        if (_fault)
            return _fault;

        final switch (_phase)
        {
            case Phase.connecting:
                return _client is null ? "Waiting for BLE client" : "Connecting to vehicle";
            case Phase.gatt_ready:
            case Phase.session_info_xchg:
            case Phase.info_xchg:         return "Establishing session";
            case Phase.awaiting_approval: return "Tap an enrolled key card on the console to authorise";
            case Phase.ready:
            case Phase.failed:            return super.status_message();
        }
    }

    override CompletionStatus startup()
    {
        retry_state();
        if (_client is null)
        {
            BaseInterface iface = _scanner.iface;
            if (!iface)
                return CompletionStatus.continue_;
            _client = Collection!BLEClient().create(Collection!BLEClient().generate_name(name[]), cast(ObjectFlags)(ObjectFlags.dynamic | ObjectFlags.temporary), NamedArgument("interface", iface), NamedArgument("peer", _peer));
            if (_client is null)
                return CompletionStatus.continue_;
        }

        if (!_client.running)
            return CompletionStatus.continue_;

        if (!_subscribed)
        {
            _client.subscribe(&client_state_change);
            _subscribed = true;
            _phase = Phase.connecting;
            _rx_buffer.clear();
            _counter = 0;
            _routing_seeded = false;
            _last_rx_time = getTime();
        }

        return advance();
    }

    override CompletionStatus shutdown()
    {
        if (_poll_scheduled)
        {
            g_app.cancel(&poll_event);
            _poll_scheduled = false;
        }
        _retry_poll = PollKind.none;
        _auth_failures = 0;
        unsubscribe_vehicle_controls();
        if (_subscribed)
        {
            _client.unsubscribe(&client_state_change);
            _subscribed = false;
        }
        if (_client !is null && _rx_handle != 0)
            _client.clear_notify(_rx_handle);
        _tx_handle = 0;
        _rx_handle = 0;
        _rx_buffer.clear();
        _aes_key[] = 0;
        _epoch[] = 0;
        _routing_address[] = 0;
        _request_uuid[] = 0;
        _counter = 0;
        _vehicle_category = 0;
        _pending_commands[] = PendingCommand.init;
        _charge_state = TeslaChargeState.init;
        _has_charge_state = false;
        _has_charge_current = false;
        _has_climate_state = false;
        _last_poll_time = MonoTime.init;
        _last_climate_poll_time = MonoTime.init;
        _last_vehicle_poll_time = MonoTime.init;

        if (Device* vehicle = name[] in g_app.devices)
        {
            (*vehicle).write_element("connected", false);
            if (Element* power = (*vehicle).find_element("charge.meter.power"))
                power.invalidate();
            (*vehicle).remove_online_source(cast(void*)this);
        }
        _routing_seeded = false;
        _phase = Phase.connecting;
        if (_client !is null)
        {
            _client.destroy();
            _client = null;
        }
        return CompletionStatus.complete;
    }

    override void update()
    {
        if (advance() == CompletionStatus.error)
            restart();
    }

    bool send_command(VehicleCommandKind kind, int value = 0, bool enabled = false, float celsius = 0)
    {
        retry_state();
        if (retry_time(kind, kind == VehicleCommandKind.get_vehicle_state ? _vehicle_category : 0) > getTime())
            return false;
        if (_phase != Phase.ready)
        {
            log.warning("session not ready, command refused");
            return false;
        }
        if (!signer_unchanged())
            return false;

        const(ubyte)[] key = signer_public_key();
        if (!key)
            return false;

        ++_counter;

        long elapsed = (getTime() - _epoch_start).as!"seconds";
        if (elapsed < 0) elapsed = 0;
        uint expires_at = cast(uint)elapsed + 5;  // 5-second TTL

        enum uint flags = encrypt_response_mask;

        SignedMetadata metadata;
        ubyte[32] aad = digest(command_metadata(metadata, TeslaDomain.infotainment, name[], _epoch[], expires_at, _counter, flags));

        ubyte[12] nonce = void;
        crypto_random_bytes(nonce[]);

        ubyte[max_action_size] action_buffer = void, cipher_buffer = void;
        ProtoWriter action = ProtoWriter(action_buffer[]);
        write_action(action, kind, value, enabled, celsius);
        ubyte[] ciphertext = cipher_buffer[0 .. action.length];
        ubyte[16] tag = void;
        Result enc = aes_gcm_encrypt(_aes_key[], nonce[], aad[], action.data, ciphertext, tag[]);
        if (enc.failed)
        {
            log.error("AES-GCM encrypt failed: ", enc.system_code);
            return false;
        }

        ubyte[16] uuid = void;
        crypto_random_bytes(uuid[]);

        ubyte[max_request_size] buffer = void;
        ProtoWriter message = ProtoWriter(buffer[]);
        write_signed_message(message, TeslaDomain.infotainment, ciphertext, key, _epoch[], nonce[], _counter, expires_at, tag[], _routing_address[], uuid[], flags);
        PendingCommand* pending = reserve_pending_command(uuid[], tag[], kind);
        if (pending is null)
        {
            log.warning("too many vehicle commands awaiting responses for VIN '", name[], "'");
            return false;
        }
        if (retry_time(kind, pending.category) > getTime())
        {
            *pending = PendingCommand.init;
            return false;
        }
        if (!write_tesla_frame(message))
        {
            *pending = PendingCommand.init;
            return false;
        }
        return true;
    }

private:

    CompletionStatus advance(MonoTime now = getTime())
    {
        if (_phase == Phase.ready && now - _last_authenticated_rx_time > link_timeout)
        {
            _fault = "Vehicle session stopped responding";
            _phase = Phase.failed;
            return CompletionStatus.error;
        }
        // WinRT can report a dead GATT channel as connected.
        if (now - _last_rx_time > link_timeout)
        {
            version (DebugTeslaSession)
                log.trace("no vehicle traffic for ", link_timeout, ", reconnecting");
            return CompletionStatus.error;
        }

        final switch (_phase)
        {
            case Phase.connecting:
                if (!_client.discovery_complete())
                    return CompletionStatus.continue_;
                _tx_handle = _client.find_characteristic(TESLA_SERVICE_UUID, TESLA_TX_CHAR_UUID);
                _rx_handle = _client.find_characteristic(TESLA_SERVICE_UUID, TESLA_RX_CHAR_UUID);
                if (_tx_handle == 0 || _rx_handle == 0)
                {
                    log.error("Tesla GATT characteristics not found on peer ", _client.peer);
                    return CompletionStatus.error;
                }
                _client.on_notify(_rx_handle, &on_notification);
                _last_rx_time = getTime();
                version (DebugTeslaSession)
                    log.trace("GATT discovery complete, tx=", _tx_handle, " rx=", _rx_handle, ", state=gatt_ready");
                _phase = Phase.gatt_ready;
                return CompletionStatus.continue_;

            case Phase.gatt_ready:
                send_session_info_request(TeslaDomain.vehicle_security);
                version (DebugTeslaSession)
                    log.trace("sent SessionInfoRequest, state=session_info_xchg");
                _phase = Phase.session_info_xchg;
                return CompletionStatus.continue_;

            case Phase.session_info_xchg:
                if (getTime() - _last_request_time > retry_interval)
                    send_session_info_request(TeslaDomain.vehicle_security);
                return CompletionStatus.continue_;

            case Phase.awaiting_approval:
                if (now >= _approval_deadline)
                {
                    record_failure(VehicleCommandKind.unknown, 0, "Key not enrolled; tap an enrolled key card during the next approval attempt, or reset back-off to try now", false);
                    return CompletionStatus.error;
                }
                // Avoid overlapping GATT writes while waiting for NFC approval.
                if (getTime() - _last_request_time > approval_interval)
                {
                    _last_request_time = getTime();
                    _approval_toggle = !_approval_toggle;
                    if (_approval_toggle)
                        send_add_key_request();
                    else
                        send_session_info_request(TeslaDomain.vehicle_security);
                }
                return CompletionStatus.continue_;

            case Phase.info_xchg:
                if (getTime() - _last_request_time > retry_interval)
                    send_session_info_request(TeslaDomain.infotainment);
                return CompletionStatus.continue_;

            case Phase.ready:
                subscribe_vehicle_controls();
                return CompletionStatus.complete;

            case Phase.failed:
                return CompletionStatus.error;
        }
    }

    enum Duration retry_interval = 5.seconds;
    enum Duration approval_interval = 2.seconds;
    enum Duration approval_window = 60.seconds;
    enum Duration link_timeout = 45.seconds;
    enum Duration poll_charging = 2.seconds;
    enum Duration poll_idle = 30.seconds;
    enum Duration climate_poll_interval = 60.seconds;
    enum Duration vehicle_poll_interval = 15.seconds;

    Device _control_device;
    enum uint charge_state_field = 3;

    TeslaVehicleScanner _scanner;
    MACAddress _peer;
    BLEClient _client;
    bool _subscribed;
    bool _approval_toggle;
    MonoTime _approval_deadline;
    ushort _tx_handle;
    ushort _rx_handle;
    Phase _phase = Phase.connecting;
    MonoTime _last_rx_time;
    MonoTime _last_authenticated_rx_time;
    MonoTime _last_seen;

    ubyte[16] _routing_address;
    ubyte[16] _request_uuid;
    TeslaDomain _info_domain;
    MonoTime _last_request_time;
    MonoTime _last_poll_time;
    MonoTime _last_climate_poll_time;
    MonoTime _last_vehicle_poll_time;
    enum PollKind : ubyte { none, charge, climate, vehicle }
    PollKind _retry_poll;
    bool _poll_scheduled;

    bool _routing_seeded;

    Element* _charging_enabled;
    Element* _charging_amps;
    Element* _hvac_power;
    Element* _hvac_target_temperature;

    MonoTime next_poll_time(MonoTime now) const
    {
        import urt.util : min, max;
        MonoTime charge = max(_last_poll_time + poll_interval_for_state(now), max(charge_reply_deadline(), retry_time(VehicleCommandKind.get_charge_state)));
        MonoTime climate = max(_last_climate_poll_time + climate_poll_interval, retry_time(VehicleCommandKind.get_climate_state));
        MonoTime vehicle = MonoTime(ulong.max);
        foreach (ubyte category; 0 .. 4)
            vehicle = min(vehicle, max(_last_vehicle_poll_time + vehicle_poll_interval, retry_time(VehicleCommandKind.get_vehicle_state, category)));
        return min(charge, min(climate, vehicle));
    }

    // when to give up on the charge query in flight, or the past if there is none
    MonoTime charge_reply_deadline() const pure
    {
        foreach (ref pending; _pending_commands)
            if (pending.active && pending.kind == VehicleCommandKind.get_charge_state)
                return pending.sent_at + pending_command_timeout;
        return MonoTime();
    }

    MonoTime retry_time(VehicleCommandKind kind, ubyte category = 0) const
    {
        import urt.util : max;
        const(VehicleRetryState)* retry = retry_state();
        return retry ? max(retry.failures[0].next(), retry.failures[VehicleRetryState.index(kind, category)].next()) : MonoTime();
    }

    bool select_vehicle_category(MonoTime now)
    {
        foreach (ubyte offset; 0 .. 4)
        {
            ubyte category = (_vehicle_category + offset) % 4;
            if (retry_time(VehicleCommandKind.get_vehicle_state, category) <= now)
            {
                _vehicle_category = category;
                return true;
            }
        }
        return false;
    }

    bool poll_available(PollKind kind, MonoTime now)
    {
        final switch (kind)
        {
            case PollKind.none: return false;
            case PollKind.charge: return charge_reply_deadline() <= now && retry_time(VehicleCommandKind.get_charge_state) <= now;
            case PollKind.climate: return retry_time(VehicleCommandKind.get_climate_state) <= now;
            case PollKind.vehicle: return select_vehicle_category(now);
        }
    }

    MonoTime poll(MonoTime now)
    {
        PollKind kind = _retry_poll;
        if (!poll_available(kind, now))
            kind = _retry_poll = PollKind.none;
        if (kind == PollKind.none)
        {
            if (now - _last_poll_time >= poll_interval_for_state(now) && poll_available(PollKind.charge, now))
                kind = PollKind.charge;
            else if (now - _last_climate_poll_time >= climate_poll_interval && poll_available(PollKind.climate, now))
                kind = PollKind.climate;
            else if (now - _last_vehicle_poll_time >= vehicle_poll_interval && poll_available(PollKind.vehicle, now))
                kind = PollKind.vehicle;
        }

        bool sent;
        final switch (kind)
        {
            case PollKind.none: return next_poll_time(now);
            case PollKind.charge:
                sent = refresh_charge_state();
                if (sent)
                    _last_poll_time = now;
                break;
            case PollKind.climate:
                sent = refresh_climate_state();
                if (sent)
                    _last_climate_poll_time = now;
                break;
            case PollKind.vehicle:
                sent = refresh_vehicle_state();
                if (sent)
                    _last_vehicle_poll_time = now;
                break;
        }
        _retry_poll = sent ? PollKind.none : kind;
        if (sent)
            return next_poll_time(now);

        MonoTime expiry = MonoTime(ulong.max);
        foreach (ref pending; _pending_commands)
        {
            if (!pending.active)
                return now + 1.seconds;
            if (pending.sent_at + pending_command_timeout < expiry)
                expiry = pending.sent_at + pending_command_timeout;
        }
        return expiry > now ? expiry : now + 1.seconds;
    }

    void schedule_poll(MonoTime when)
    {
        if (_phase != Phase.ready || _client is null || (_state != State.running && _state != State.starting))
            return;
        if (_poll_scheduled)
            g_app.cancel(&poll_event);
        _poll_scheduled = false;
        if (when == MonoTime(ulong.max))
            return;
        g_app.schedule(when, &poll_event);
        _poll_scheduled = true;
    }

    void poll_event(MonoTime now)
    {
        _poll_scheduled = false;
        if (_phase == Phase.ready && (_state == State.running || _state == State.starting))
            schedule_poll(poll(now));
    }

    void write_complete(const(ubyte)[], ATTError error)
    {
        if (error == ATTError.none)
            schedule_poll(getTime());
    }

    Duration poll_interval_for_state(MonoTime now) const
    {
        const(ChargeCurrent)* current = _scanner ? _scanner.charge_current(name[]) : null;
        if (current && current.echo_pending(now))
            return poll_charging;
        if (_has_charge_state && _charge_state.charging_state.present)
        {
            int state = charging_state_kind(_charge_state.charging_state.value);
            if (state == 4 || state == 5)
                return poll_charging;
        }
        return poll_idle;
    }

    void subscribe_vehicle_controls()
    {
        if (_control_device)
            return;

        Device vehicle = _scanner.device_for_vin(name[]);
        if (!vehicle)
            return;

        _charging_enabled = vehicle.find_element("charging.enabled");
        _charging_amps = vehicle.find_element("charge.control.setpoint");
        _hvac_power = vehicle.find_element("hvac.power");
        _hvac_target_temperature = vehicle.find_element("hvac.target_temperature");

        subscribe_vehicle_control(vehicle, _charging_enabled);
        subscribe_vehicle_control(vehicle, _charging_amps, charge_current_access());
        subscribe_vehicle_control(vehicle, _hvac_power);
        subscribe_vehicle_control(vehicle, _hvac_target_temperature);
        _control_device = vehicle;
    }

    void unsubscribe_vehicle_controls()
    {
        if (!_control_device)
            return;

        _control_device.detach_binding(this);
        unsubscribe_vehicle_control(_charging_enabled);
        unsubscribe_vehicle_control(_charging_amps);
        unsubscribe_vehicle_control(_hvac_power);
        unsubscribe_vehicle_control(_hvac_target_temperature);
        _charging_enabled = null;
        _charging_amps = null;
        _hvac_power = null;
        _hvac_target_temperature = null;
        _control_device = null;
    }

    Access charge_current_access()
        => owns_charge_current ? Access.read_write : Access.read;

    void subscribe_vehicle_control(Device vehicle, Element* element, Access access = Access.read_write)
    {
        if (!element)
            return;
        vehicle.attach_binding(this, element, access);
        element.subscribe(&vehicle_control_change);
    }

    void unsubscribe_vehicle_control(Element* element)
    {
        if (!element)
            return;
        element.unsubscribe(&vehicle_control_change);
        element.access = cast(Access)(element.access | Access.read);
    }

    void vehicle_control_change(ref const SampleUpdate update)
    {
        if (!update.value_ready || _phase != Phase.ready)
            return;

        if (update.element is _charging_enabled)
        {
            if (update.value.asBool)
                charging_start();
            else
                charging_stop();
        }
        else if (update.element is _charging_amps)
            set_charging_amps(cast(int)(update.value.asQuantity!double().adjust_scale(ScaledUnits.ampere).value + 0.5));
        else if (update.element is _hvac_power)
            climate_power(update.value.asBool);
        else if (update.element is _hvac_target_temperature)
            climate_temperature(cast(float)update.value.asQuantity!double().adjust_scale(ScaledUnits.celsius).value);
    }

    ubyte[16] _aes_key;
    ubyte[64] _signer_pubkey;
    enum ubyte auth_failure_limit = 3;
    ubyte _auth_failures;
    const(char)[] _fault;

    ubyte[16] _epoch;
    uint _counter;
    MonoTime _epoch_start;

    enum max_pending_commands = 8;
    enum Duration pending_command_timeout = 15.seconds;
    enum size_t max_frame_size = 16 * 1024;
    enum size_t max_request_size = 256;
    enum size_t max_action_size = 32;

    struct PendingCommand
    {
        bool active;
        bool auth_failure_reported;
        VehicleCommandKind kind;
        ubyte category;
        ubyte[16] uuid;
        ubyte[16] request_tag;
        MonoTime sent_at;
    }
    PendingCommand[max_pending_commands] _pending_commands;

    TeslaChargeState _charge_state;
    bool _has_charge_state;
    bool _has_charge_current;
    bool _has_climate_state;
    ubyte _vehicle_category;

    Array!ubyte _rx_buffer;
    Array!ubyte _rx_frame;

    void client_state_change(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.offline)
            return;

        // the client is temporary; offline is its death
        _subscribed = false;
        _client = null;
        restart();
    }

    const(ubyte)[] signer_public_key()
    {
        Secret secret = _scanner.secret;
        if (!secret)
            return null;
        const(ubyte)[] key = secret.public_key_raw;
        if (key.length == 64)
            return key;
        log.error("secret public key not available (Secret kind != ec_p256 or not loaded)");
        return null;
    }

    // NFC authorises the unsigned AddKey request.
    bool send_add_key_request()
    {
        const(ubyte)[] key = signer_public_key();
        if (!key)
            return false;

        ubyte[max_request_size] buffer = void;
        ProtoWriter message = ProtoWriter(buffer[]);
        write_add_key_request(message, key);
        return write_tesla_frame(message);
    }

    // Tesla BLE frames are length-prefixed and may exceed the ATT payload.
    bool write_tesla_frame(ref ProtoWriter message)
    {
        version (DebugTeslaSession)
            log.trace("TX ", message.length, " bytes to handle ", _tx_handle);

        ubyte[2] header = [cast(ubyte)(message.length >> 8), cast(ubyte)message.length];
        message.raw(header[]);

        ushort mtu = _client.att_mtu;
        if (mtu <= 3)
        {
            log.error("invalid BLE ATT MTU ", mtu, " for VIN '", name[], "'");
            return false;
        }
        size_t max_write = mtu - 3;
        const(ubyte)[] rem = message.data;
        while (rem.length)
        {
            size_t n = rem.length > max_write ? max_write : rem.length;
            if (!_client.write(_tx_handle, rem[0 .. n], true, n == rem.length ? &write_complete : null))
            {
                log.error("BLE write failed at offset ", message.length - rem.length);
                return false;
            }
            rem = rem[n .. $];
        }
        return true;
    }

    // The fresh request UUID is the SessionInfo HMAC challenge.
    bool send_session_info_request(TeslaDomain domain)
    {
        const(ubyte)[] key = signer_public_key();
        if (!key)
            return false;

        if (!_routing_seeded)
        {
            crypto_random_bytes(_routing_address[]);
            _routing_seeded = true;
        }
        crypto_random_bytes(_request_uuid[]);
        _info_domain = domain;

        ubyte[max_request_size] buffer = void;
        ProtoWriter message = ProtoWriter(buffer[]);
        write_session_info_request(message, domain, key, _routing_address[], _request_uuid[]);
        _last_request_time = getTime();
        return write_tesla_frame(message);
    }

    // Frames may span multiple ATT notifications.
    void on_notification(ushort, const(ubyte)[] value)
    {
        version (DebugTeslaSession)
            log.trace("RX notify ", value.length, " bytes (buffer ", _rx_buffer.length, ")");

        _last_rx_time = getTime();
        _rx_buffer ~= value[];

        while (_rx_buffer.length >= 2)
        {
            size_t msg_len = (size_t(_rx_buffer[0]) << 8) | _rx_buffer[1];
            if (msg_len == 0 || msg_len > max_frame_size)
            {
                log.warning("invalid Tesla frame length ", msg_len, " for VIN '", name[], "'");
                _rx_buffer.clear();
                restart();
                return;
            }
            if (_rx_buffer.length < 2 + msg_len)
                return;  // need more chunks

            // Dispatch may restart the session or append to _rx_buffer.
            _rx_frame.clear();
            _rx_frame ~= _rx_buffer[2 .. 2 + msg_len];
            _rx_buffer.remove(0, 2 + msg_len);
            dispatch_response(_rx_frame[]);
        }
    }

    void dispatch_response(const(ubyte)[] msg)
    {
        RoutableResponse r;
        if (!decode_routable_response(msg, r))
        {
            log.warning("failed to decode RoutableMessage from vehicle");
            return;
        }

        // the vehicle broadcasts unsolicited VCSEC status to domain 0; only replies carry our routing address
        if (!r.addressed_to(_routing_address[]))
            return;

        if (_phase == Phase.session_info_xchg || _phase == Phase.awaiting_approval || _phase == Phase.info_xchg)
        {
            handle_session_info_response(r);
            return;
        }

        if (_phase == Phase.ready)
        {
            if (!signer_unchanged())
                return;
            if (!r.has_from_domain || r.from_domain != TeslaDomain.infotainment)
                return;

            PendingCommand* pending = find_pending_command(r.request_uuid);
            if (pending is null)
                return;

            if (!r.has_response_signature)
            {
                if (r.signed_message_fault != 0)
                    handle_protocol_fault(r.signed_message_fault, *pending, false);
                else if (r.protobuf_message.length)
                {
                    log.warning("discarding unauthenticated vehicle response for VIN '", name[], "': ", cast(void[])r.protobuf_message);
                    note_auth_failure(*pending, "Vehicle replies unauthenticated");
                }
                return;
            }

            Array!ubyte plaintext;
            if (!decrypt_routable_response(r, _aes_key[], name[], pending.request_tag[], plaintext))
            {
                log.error("vehicle response authentication failed for VIN '", name[], "'");
                note_auth_failure(*pending, "Vehicle responses fail authentication");
                return;
            }
            _auth_failures = 0;
            _fault = null;
            _last_authenticated_rx_time = getTime();
            if (r.signed_message_fault != 0)
            {
                handle_protocol_fault(r.signed_message_fault, *pending, true);
                return;
            }
            VehicleCommandKind kind = pending.kind;
            ubyte category = pending.category;
            *pending = PendingCommand.init;
            handle_command_response(plaintext[], kind, category);
            schedule_poll(getTime());
            return;
        }
    }

    void note_auth_failure(ref PendingCommand pending, const(char)[] reason)
    {
        if (pending.auth_failure_reported)
            return;
        pending.auth_failure_reported = true;
        if (++_auth_failures < auth_failure_limit)
            return;
        fail_session(reason);
    }

    void fail_session(const(char)[] reason)
    {
        _fault = reason;
        _auth_failures = 0;
        _phase = Phase.failed;
        log.warning("session unusable for VIN '", name[], "': ", reason, "; re-establishing");
        restart();
    }

    void handle_protocol_fault(uint fault, ref PendingCommand pending, bool authenticated)
    {
        enum MessageFault : uint
        {
            invalid_signature = 5,
            invalid_token_or_counter = 6,
            incorrect_epoch = 15,
            time_expired = 17,
            time_to_live_too_long = 20,
        }

        log.warning("vehicle ", vehicle_command_names[cast(size_t)pending.kind], " protocol error ", fault, " for VIN '", name[], "'");
        VehicleCommandKind kind = pending.kind;
        ubyte category = pending.category;
        pending = PendingCommand.init;
        switch (fault)
        {
            case MessageFault.invalid_signature:
            case MessageFault.invalid_token_or_counter:
            case MessageFault.incorrect_epoch:
            case MessageFault.time_expired:
            case MessageFault.time_to_live_too_long:
                record_failure(kind, category, "Vehicle session needs resynchronization", false);
                fail_session("Vehicle session needs resynchronization");
                return;
            default:
                string reason;
                bool permanent = true;
                bool session;
                switch (fault)
                {
                    case 1: reason = "Vehicle busy"; permanent = false; break;
                    case 2: reason = "Vehicle subsystem timed out"; permanent = false; break;
                    case 3: reason = "Key not enrolled; pair the key then reset back-off"; session = true; break;
                    case 4: reason = "Key disabled; enable or replace the key then reset back-off"; session = true; break;
                    case 7: reason = "Permission denied; check key role and vehicle state then reset back-off"; break;
                    case 8: case 9: reason = "Command unsupported; update vehicle/client support then reset back-off"; break;
                    case 11: reason = "Vehicle internal error"; permanent = false; break;
                    case 21: reason = "Mobile access disabled; enable it then reset back-off"; session = true; break;
                    case 22: reason = "Service access disabled; enable it then reset back-off"; session = true; break;
                    case 23: reason = "Command requires account credentials unavailable over BLE"; break;
                    default: reason = "Vehicle rejected command; inspect protocol error in log then reset back-off"; break;
                }
                record_failure(session ? VehicleCommandKind.unknown : kind, category, reason, permanent && authenticated);
                if (session && authenticated)
                {
                    _phase = Phase.failed;
                    restart();
                }
                schedule_poll(getTime());
                return;
        }
    }

    void handle_session_info_response(ref const RoutableResponse r)
    {
        if (r.request_uuid.length == 16 && r.request_uuid[] != _request_uuid[])
            return;
        if (r.has_from_domain && r.from_domain != _info_domain)
            return;

        // Untrusted SessionInfo replies have no HMAC tag.
        if (!r.session_info.length)
        {
            if (r.has_status && r.signed_message_fault && r.request_uuid.length == 16 && r.has_from_domain)
            {
                PendingCommand pending;
                handle_protocol_fault(r.signed_message_fault, pending, false);
                restart();
            }
            return;
        }

        SessionInfo info;
        if (!decode_session_info(r.session_info, info))
        {
            log.warning("failed to decode SessionInfo from vehicle");
            return;
        }

        if (info.status == 1)  // SESSION_INFO_STATUS_KEY_NOT_ON_WHITELIST
        {
            if (_phase != Phase.awaiting_approval)
            {
                log.info("key not enrolled for VIN '", name[], "'; tap an enrolled key card on the console reader within 60 seconds to authorise");
                send_add_key_request();
                _phase = Phase.awaiting_approval;
                _approval_deadline = getTime() + approval_window;
            }
            return;
        }

        if (info.public_key.length != 65 || info.epoch.length != _epoch.length)
        {
            log.error("vehicle SessionInfo has malformed key/epoch lengths ", info.public_key.length, "/", info.epoch.length);
            return;
        }

        if (!verify_session_info_tag(info, r))
        {
            log.error("SessionInfo HMAC tag mismatch for VIN '", name[], "', discarding");
            return;
        }

        _last_authenticated_rx_time = getTime();
        _signer_pubkey[] = _scanner.secret.public_key_raw;

        // Controls use INFOTAINMENT, not the VCSEC pairing session.
        _epoch[] = info.epoch[];
        _counter = info.counter;
        _epoch_start = getTime() - info.clock_time.seconds;

        if (_phase == Phase.info_xchg)
        {
            if (VehicleRetryState* retry = retry_state())
                retry.succeeded(0);
            _phase = Phase.ready;
            write_status();
            if (Device* vehicle = name[] in g_app.devices)
                (*vehicle).set_online(cast(void*)this, true);
            schedule_poll(getTime());
            log.info("session ready for VIN '", name[], "'");
        }
        else
        {
            log.info("trust verified for VIN '", name[], "', establishing infotainment session");
            send_session_info_request(TeslaDomain.infotainment);
            _phase = Phase.info_xchg;
        }
    }

    void record_failure(VehicleCommandKind kind, ubyte category, const(char)[] reason, bool latch)
    {
        if (VehicleRetryState* retry = retry_state())
            retry.failed(VehicleRetryState.index(kind, category), reason, getTime(), latch);
        _fault = "Vehicle command back-off";
        write_status();
    }

    void handle_command_response(const(ubyte)[] payload, VehicleCommandKind kind, ubyte category = 0)
    {
        if (payload.length == 0)
            return;

        CommandResponse response;
        if (!decode_carserver_response(payload, response) || !read_vehicle_data(payload, false))
        {
            log.warning("failed to decode CarServer.Response for VIN '", name[], "'");
            return;
        }

        if (response.has_status && response.result != 0)
        {
            const(char)[] reason = response.reason.length ? response.reason : "Vehicle rejected action";
            log.warning("vehicle rejected ", vehicle_command_names[cast(size_t)kind], " for VIN '", name[], "': ", reason);
            record_failure(kind, category, reason, false);
            return;
        }
        if (!response.has_status && !response.has_vehicle_data)
            return;

        if (VehicleRetryState* retry = retry_state())
        {
            retry.succeeded(VehicleRetryState.index(kind, category));
            retry.succeeded(0);
            write_status();
        }

        bool query = kind == VehicleCommandKind.get_charge_state || kind == VehicleCommandKind.get_climate_state || kind == VehicleCommandKind.get_vehicle_state;
        if (response.has_status && !query)
            log.info("vehicle accepted ", vehicle_command_names[cast(size_t)kind], " for VIN '", name[], "'");
        else
            read_vehicle_data(payload, true);
    }

    // A reply is checked whole before any of it is published.
    bool read_vehicle_data(const(ubyte)[] payload, bool publish)
    {
        if (!read_charge_state(payload, publish))
            return false;
        foreach (group; telemetry_groups)
        {
            Telemetry telemetry = Telemetry(group);
            VehicleDataReader reader = VehicleDataReader(payload, group);
            bool present;
            while (reader.next())
            {
                if (!telemetry.decode(reader.bytes))
                    return false;
                present = true;
            }
            if (reader.failed)
                return false;
            if (!publish || !present)
                continue;
            if (group == TelemetryGroup.climate)
                _has_climate_state = true;
            if (Device vehicle = vehicle_for_update())
                telemetry.publish(vehicle, getSysTime(), &vehicle_control_change);
        }
        return true;
    }

    bool read_charge_state(const(ubyte)[] payload, bool publish)
    {
        TeslaChargeState charge;
        VehicleDataReader reader = VehicleDataReader(payload, charge_state_field);
        bool present;
        while (reader.next())
        {
            if (proto_merge(reader.bytes, charge) < 0)
                return false;
            present = true;
        }
        if (reader.failed)
            return false;
        if (publish && present)
        {
            move(charge, _charge_state);
            _has_charge_state = true;
            publish_charge_state(_charge_state);
        }
        return true;
    }

    PendingCommand* reserve_pending_command(const(ubyte)[] uuid, const(ubyte)[] request_tag, VehicleCommandKind kind)
    {
        assert(uuid.length == 16);
        assert(request_tag.length == 16);

        MonoTime now = getTime();
        PendingCommand* free_slot;
        foreach (ref pending; _pending_commands)
        {
            if (pending.active && now - pending.sent_at >= pending_command_timeout)
            {
                record_failure(pending.kind, pending.category, "Vehicle command response timed out", false);
                pending = PendingCommand.init;
            }
            if (!pending.active && free_slot is null)
                free_slot = &pending;
        }
        if (free_slot is null)
            return null;

        free_slot.active = true;
        free_slot.kind = kind;
        free_slot.category = kind == VehicleCommandKind.get_vehicle_state ? _vehicle_category : 0;
        free_slot.uuid[] = uuid[];
        free_slot.request_tag[] = request_tag[];
        free_slot.sent_at = now;
        return free_slot;
    }

    PendingCommand* find_pending_command(const(ubyte)[] uuid)
    {
        if (uuid.length != 16)
            return null;
        foreach (ref pending; _pending_commands)
            if (pending.active && pending.uuid[] == uuid)
            {
                if (getTime() - pending.sent_at >= pending_command_timeout)
                {
                    record_failure(pending.kind, pending.category, "Vehicle command response timed out", false);
                    pending = PendingCommand.init;
                    return null;
                }
                return &pending;
            }
        return null;
    }

    void publish_charge_state(ref const TeslaChargeState cs)
    {
        Device v = vehicle_for_update();
        if (v is null)
            return;

        SysTime now = getSysTime();
        publish_integer(v, vehicle_element!"battery.soc", cs.battery_level, now);
        publish_integer(v, vehicle_element!"battery.usable_soc", cs.usable_battery_level, now);

        int state = cs.charging_state.present ? charging_state_kind(cs.charging_state.value) : 0;
        if (cs.charging_state.present)
        {
            static immutable string[9] names = [
                "unknown", "unknown", "disconnected", "no_power", "starting",
                "charging", "complete", "stopped", "calibrating"
            ];
            uint idx = state >= 0 && state < names.length ? state : 0;
            v.write_element("charging_state", names[idx], now);
            if (state == 4 || state == 5)
                v.write_element("charging.enabled", true, now, &vehicle_control_change);
            else if (state == 2 || state == 7)
                v.write_element("charging.enabled", false, now, &vehicle_control_change);
        }
        publish_integer(v, vehicle_element!"minutes_to_full", cs.minutes_to_full_charge, now);
        publish_integer(v, vehicle_element!"charging.target_soc", cs.charge_limit_soc, now);
        if (cs.scheduled_charging_pending.present)
            v.write_element("charging.scheduled", cs.scheduled_charging_pending.value, now);
        if (cs.scheduled_charging_start_time_minutes.present)
            v.write_element("charging.schedule_time", cast(int)cs.scheduled_charging_start_time_minutes.value, now);
        if (cs.charge_port_open.present)
        {
            v.write_element("charging.port_open", cs.charge_port_open.value, now);
            v.write_element("closures.charge_port", closure_name(cs.charge_port_open.value), now);
        }

        publish_integer(v, vehicle_element!"charge.meter.voltage", cs.charger_voltage, now);
        publish_integer(v, vehicle_element!"charge.meter.current", cs.charger_actual_current, now);
        if (cs.charger_power.present)
            v.write_element("charge.meter.power", Quantity!(int, ScaledUnits.watt)(cs.charger_power.value * 1000), now);
        else if (Element* power = v.find_element("charge.meter.power"))
            power.invalidate(now);
        publish_session(v, cs, state, now);

        publish_integer(v, vehicle_element!"charge.control.max", cs.charge_current_request_max, now);
        if (ChargeCurrent* current = _scanner.charge_current(name[]))
        {
            bool overridden = current.overridden;
            current.track_charge(state, cs.charge_energy_added.present ? cs.charge_energy_added.value : float.nan);
            if (cs.charging_amps.present)
            {
                current.observe(cs.charging_amps.value, cs.charge_current_request_max.present ? cs.charge_current_request_max.value : -1, getTime());
                _has_charge_current = true;
            }
            if (current.overridden != overridden)
                log.info(overridden ? "charge current is ours to set again" : "charge current set at the car, kept for this charge");
        }
        if (cs.charging_amps.present)
            v.write_element("charge.control.setpoint", Quantity!(int, ScaledUnits.ampere)(cs.charging_amps.value), now, &vehicle_control_change);
        v.set_binding_access(this, _charging_amps, charge_current_access());
    }

    // charge_energy_added counts from plug-in, so it is the session's import
    void publish_session(Device v, ref const TeslaChargeState cs, int state, SysTime now)
    {
        Element* plugged = v.find_element("charge.plugged");
        Element* start = v.find_element("charge.session.start");
        Element* added = v.find_element("charge.session.import");
        if (!plugged || !start || !added)
            return;
        if (state >= 2)
            v.write_element("charge.plugged", state != 2, now);
        if ((plugged.has_value && !plugged.value.asBool) || !cs.charge_energy_added.present)
        {
            start.invalidate(now);
            added.invalidate(now);
            return;
        }
        float kwh = cs.charge_energy_added.value;
        if (!start.has_value || (added.has_value && kwh < added.scaled_value(ScaledUnits.kilowatt_hour)))
            v.write_element("charge.session.start", now, now);
        v.write_element("charge.session.import", Quantity!(float, KilowattHour)(kwh), now);
    }

    static void publish_integer(Device v, ubyte index, ref const ProtoOptional!int field, SysTime now)
    {
        if (!field.present)
            return;
        if (Element* element = v.find_vehicle_element(index))
            element.value(Quantity!int(field.value, vehicle_element_unit(index)), now);
    }

    Device vehicle_for_update()
    {
        Device v = _scanner.device_for_vin(name[]);
        if (!v)
            return null;

        SysTime now = getSysTime();
        v.write_element("connected", true, now);
        v.write_element("last_seen", now, now);
        return v;
    }

    static const(char)[] closure_name(bool open) pure
        => open ? "open" : "closed";

    // Derive the SessionInfo HMAC key from the ECDH shared X coordinate.
    bool verify_session_info_tag(ref const SessionInfo info, ref const RoutableResponse r)
    {
        if (info.public_key.length != 65 || info.public_key[0] != 0x04)
            return false;

        const(ubyte)[] vehicle_xy = info.public_key[1 .. 65];

        ubyte[32] shared_x = void;
        Secret secret = _scanner.secret;
        if (!secret || secret.ecdh_compute_shared(vehicle_xy, shared_x[]).failed)
            return false;

        SHA1Context sha;
        sha_init(sha);
        sha_update(sha, shared_x[]);
        Array!ubyte sha1_out = sha_finalise(sha);
        _aes_key[] = sha1_out[0 .. 16];

        HMACContext!SHA256Context kdf;
        hmac_init(kdf, _aes_key[]);
        hmac_update(kdf, cast(const(ubyte)[])"session info");
        ubyte[32] session_info_key = hmac_finalise(kdf);

        SignedMetadata metadata;
        metadata.add_byte(SigTag.signature_type, SigType.hmac);
        metadata.add(SigTag.personalization, cast(const(ubyte)[])name[]);
        metadata.add(SigTag.challenge, _request_uuid[]);

        HMACContext!SHA256Context tag_ctx;
        hmac_init(tag_ctx, session_info_key[]);
        hmac_update(tag_ctx, metadata.end());
        hmac_update(tag_ctx, r.session_info);
        ubyte[32] expected = hmac_finalise(tag_ctx);

        if (r.session_info_tag.length != expected.length)
            return false;
        ubyte diff = 0;
        foreach (i, b; expected[])
            diff |= b ^ r.session_info_tag[i];
        return diff == 0;
    }
}


unittest
{
    import urt.mem : alloc, free;

    TeslaVehicleSession unready = alloc!TeslaVehicleSession(CID(1));
    scope(exit) free(unready);
    assert(!unready.refresh_vehicle_state() && unready._vehicle_category == 0);
    assert(!unready.refresh_vehicle_state() && unready._vehicle_category == 0);

    static class Session : TeslaVehicleSession
    {
    nothrow @nogc:

        ~this() {}
        this() { super(CID(2)); }
        bool accept;
        uint charges, climates, vehicles;
        VehicleRetryState retry;
        override VehicleRetryState* retry_state() => &retry;
        override const(VehicleRetryState)* retry_state() const pure => &retry;
        override bool refresh_charge_state() { ++charges; return accept; }
        override bool refresh_climate_state() { ++climates; return accept; }
        override bool refresh_vehicle_state() { ++vehicles; return accept; }
    }
    Session s = alloc!Session();
    scope(exit) free(s);
    MonoTime now = MonoTime.init + 100.seconds;
    s._last_poll_time = now;
    s._last_climate_poll_time = now;
    s._last_vehicle_poll_time = now - s.vehicle_poll_interval;
    MonoTime previous = s._last_vehicle_poll_time;
    assert(s.poll(now) == now + 1.seconds);
    assert(s._last_vehicle_poll_time == previous && s.vehicles == 1);
    assert(s._retry_poll == s.PollKind.vehicle);

    foreach (ref pending; s._pending_commands)
    {
        pending.active = true;
        pending.sent_at = now;
    }
    assert(s.poll(now) == now + s.pending_command_timeout);
    assert(s._last_vehicle_poll_time == previous && s.vehicles == 2);
    s.accept = true;
    MonoTime admitted = now + 1.seconds;
    assert(s.poll(admitted) > admitted);
    assert(s._last_vehicle_poll_time == admitted && s._retry_poll == s.PollKind.none && s.vehicles == 3);
    s.poll(admitted);
    assert(s.vehicles == 3 && s.charges == 0 && s.climates == 0);

    s.accept = false;
    s._last_poll_time = now - s.poll_idle;
    previous = s._last_poll_time;
    s.poll(now);
    assert(s.charges == 1 && s._last_poll_time == previous);
    s.accept = true;
    s.poll(admitted);
    assert(s.charges == 2 && s._last_poll_time == admitted);

    s._last_climate_poll_time = now - s.climate_poll_interval;
    s.accept = false;
    previous = s._last_climate_poll_time;
    s.poll(now);
    assert(s.climates == 1 && s._last_climate_poll_time == previous);
    s.accept = true;
    s.poll(admitted);
    assert(s.climates == 2 && s._last_climate_poll_time == admitted);

    foreach (ref pending; s._pending_commands)
        pending.sent_at = getTime();
    ubyte[16] uuid, tag;
    assert(s.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_vehicle_state) is null);
    s._pending_commands[0].sent_at -= s.pending_command_timeout;
    assert(s.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_vehicle_state) !is null);

    static class Receiver : TeslaVehicleSession
    {
    nothrow @nogc:

        ~this() {}
        this() { super(CID(3)); }
        override bool signer_unchanged() => true;
    }
    Receiver receiver = alloc!Receiver();
    scope(exit) free(receiver);
    receiver._phase = receiver.Phase.ready;
    receiver._routing_address[] = 0x22;
    receiver._aes_key[] = 0x44;
    import manager.series : register_value_format;
    DeviceTable devices;
    DeviceBuilder builder = devices.create("session-controls");
    Device vehicle = builder.device;
    scope(exit) free(vehicle);
    Element* control = builder.element("enabled", register_value_format!bool());
    scope(exit) free(control);
    builder.commit();
    foreach (iteration; 0 .. 8)
    {
        receiver._control_device = vehicle;
        receiver._charging_enabled = control;
        receiver.subscribe_vehicle_control(vehicle, control);
        assert(control.access == Access.read_write);
        assert(vehicle.bindings[0] is receiver);
        if (iteration == 0)
            vehicle.attach_binding(s, control, Access.read_write);
        receiver.unsubscribe_vehicle_controls();
        assert(!receiver._control_device && !receiver._charging_enabled);
        assert(!vehicle.bindings[0]);
        assert(control.access == Access.read_write);
        receiver.unsubscribe_vehicle_controls();
    }
    vehicle.detach_binding(s);
    receiver._control_device = vehicle;
    receiver._charging_enabled = control;
    receiver.subscribe_vehicle_control(vehicle, control);
    receiver.unsubscribe_vehicle_controls();
    assert(control.access == Access.read);
    receiver._control_device = vehicle;
    uuid[] = 0x11;
    tag[] = 0x33;

    TeslaRoutableMessage response;
    response.to_destination.ensure().routing_address.ensure().extend(16)[] = receiver._routing_address[];
    response.from_destination.ensure().domain.set(cast(uint)TeslaDomain.infotainment);
    response.request_uuid.ensure().extend(16)[] = uuid[];
    response.signed_message_status.ensure().signed_message_fault.set(15);

    void deliver()
    {
        Array!ubyte wire;
        wire.resize(buffer_len(response));
        assert(proto_serialise(wire[], response) == wire.length);
        receiver.dispatch_response(wire[]);
    }

    auto pending = receiver.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_charge_state);
    response.request_uuid.value[0] ^= 1;
    deliver();
    assert(pending.active && receiver._phase == receiver.Phase.ready && receiver._auth_failures == 0);
    response.request_uuid.value[0] ^= 1;
    response.from_destination.value.domain.set(cast(uint)TeslaDomain.vehicle_security);
    deliver();
    assert(pending.active && receiver._phase == receiver.Phase.ready);
    response.from_destination.value.domain.set(cast(uint)TeslaDomain.infotainment);
    response.to_destination.value.routing_address.value[0] ^= 1;
    deliver();
    assert(pending.active && receiver._phase == receiver.Phase.ready);
    response.to_destination.value.routing_address.value[0] ^= 1;
    pending.sent_at -= receiver.pending_command_timeout;
    deliver();
    assert(!pending.active && receiver._phase == receiver.Phase.ready);

    foreach (fault; [1u, 2u, 3u, 4u, 7u, 9u, 11u, 25u, 99u])
    {
        pending = receiver.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_charge_state);
        response.signed_message_status.value.signed_message_fault.set(fault);
        deliver();
        assert(!pending.active && receiver._phase == receiver.Phase.ready && receiver._auth_failures == 0);
        assert(receiver._last_authenticated_rx_time == MonoTime.init);
        deliver();
        assert(receiver._auth_failures == 0);
    }

    foreach (fault; [5u, 6u, 15u, 17u, 20u])
    {
        receiver._phase = receiver.Phase.ready;
        pending = receiver.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_charge_state);
        response.signed_message_status.value.signed_message_fault.set(fault);
        deliver();
        assert(!pending.active && receiver._phase == receiver.Phase.failed);
        assert(!receiver.refresh_vehicle_state());
    }

    receiver._phase = receiver.Phase.ready;
    response.signed_message_status.value.signed_message_fault.set(0);
    response.protobuf_message_as_bytes.ensure().extend(1)[0] = 0;
    pending = receiver.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_charge_state);
    response.request_uuid.value[0] ^= 1;
    foreach (i; 0 .. 4)
        deliver();
    assert(receiver._auth_failures == 0);
    response.request_uuid.value[0] ^= 1;
    foreach (i; 0 .. 4)
        deliver();
    assert(receiver._auth_failures == 1 && receiver._phase == receiver.Phase.ready && pending.active);

    response.protobuf_message_as_bytes.value.clear();
    ubyte[12] nonce = 0x55;
    ref signature = response.signature_data.ensure().aes_gcm_response.ensure();
    signature.nonce.ensure().extend(12)[] = nonce[];
    signature.counter.set(1);
    signature.tag.ensure().extend(16)[] = 0;
    SignedMetadata metadata;
    ubyte[32] aad = digest(response_metadata(metadata, TeslaDomain.infotainment, receiver.name[], 1, 0, tag[], 0));
    ubyte[16] response_tag;
    assert(aes_gcm_encrypt(receiver._aes_key[], nonce[], aad[], null, null, response_tag[]).succeeded);
    signature.tag.value[] = response_tag[];
    signature.tag.value[0] ^= 1;
    deliver();
    assert(receiver._auth_failures == 1 && pending.active);
    signature.tag.value[0] ^= 1;
    deliver();
    assert(!pending.active && receiver._auth_failures == 0 && receiver._fault is null);
    assert(receiver._last_authenticated_rx_time != MonoTime.init);
    MonoTime authenticated = receiver._last_authenticated_rx_time;
    deliver();
    assert(receiver._last_authenticated_rx_time == authenticated);

    pending = receiver.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_charge_state);
    response.signed_message_status.value.signed_message_fault.set(15);
    deliver();
    assert(pending.active && receiver._phase == receiver.Phase.ready && receiver._auth_failures == 1);
    metadata = SignedMetadata.init;
    aad = digest(response_metadata(metadata, TeslaDomain.infotainment, receiver.name[], 1, 0, tag[], 15));
    assert(aes_gcm_encrypt(receiver._aes_key[], nonce[], aad[], null, null, response_tag[]).succeeded);
    signature.tag.value[] = response_tag[];
    deliver();
    assert(!pending.active && receiver._phase == receiver.Phase.failed && receiver._auth_failures == 0);

    receiver._phase = receiver.Phase.ready;
    response.signed_message_status.value.signed_message_fault.set(0);
    signature.tag.value[0] ^= 1;
    foreach (i; 0 .. receiver.auth_failure_limit)
    {
        uuid[0] = cast(ubyte)i;
        response.request_uuid.value[] = uuid[];
        pending = receiver.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_charge_state);
        deliver();
        assert(pending.auth_failure_reported);
    }
    assert(receiver._phase == receiver.Phase.failed);

    receiver._phase = receiver.Phase.ready;
    receiver._last_authenticated_rx_time = now;
    receiver._last_rx_time = now + 60.seconds;
    assert(receiver.advance(now + 46.seconds) == CompletionStatus.error);
    assert(receiver._phase == receiver.Phase.failed);
}

unittest
{
    import urt.mem : alloc, free;

    static class Session : TeslaVehicleSession
    {
    nothrow @nogc:

        ~this() {}
        this() { super(CID(4)); }
        VehicleRetryState retry;
        uint charges, climates;
        override VehicleRetryState* retry_state() => &retry;
        override const(VehicleRetryState)* retry_state() const pure => &retry;
        override bool refresh_charge_state() { ++charges; return true; }
        override bool refresh_climate_state() { ++climates; return true; }
    }
    Session s = alloc!Session();
    scope(exit) free(s);
    TeslaVehicleScanner scanner = alloc!TeslaVehicleScanner(CID(5));
    scope(exit) free(scanner);
    s.attach(scanner, MACAddress(2, 3, 4, 5, 6, 7));
    assert(s.validate());
    s._phase = s.Phase.ready;

    TeslaVehicleSession.PendingCommand pending;
    pending.kind = VehicleCommandKind.get_charge_state;
    s.handle_protocol_fault(7, pending, false);
    assert(!s.retry.failures[VehicleCommandKind.get_charge_state].latched);
    assert(s.retry.failures[VehicleCommandKind.get_charge_state].retry_at > getTime());
    pending.kind = VehicleCommandKind.get_charge_state;
    s.handle_protocol_fault(7, pending, true);
    assert(s.retry.failures[VehicleCommandKind.get_charge_state].latched);
    assert(s.validate() && s._phase == s.Phase.ready);
    assert(s.status_message() == s.retry.status[]);

    MonoTime now = getTime() + s.climate_poll_interval;
    s._last_poll_time = now - s.poll_idle;
    s._last_climate_poll_time = now - s.climate_poll_interval;
    s._last_vehicle_poll_time = now;
    s._retry_poll = s.PollKind.charge;
    assert(s.poll(now) > now);
    assert(s.charges == 0 && s.climates == 1 && s._retry_poll == s.PollKind.none);
    s.retry.failed(VehicleRetryState.index(VehicleCommandKind.get_vehicle_state, 0), "Unsupported drive state", now, true);
    assert(s.select_vehicle_category(now) && s._vehicle_category == 1);
    ubyte[16] uuid, tag;
    auto queued = s.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_vehicle_state);
    assert(queued && queued.category == 1);
    s._vehicle_category = 2;
    s.handle_protocol_fault(9, *queued, true);
    assert(s.retry.failures[VehicleRetryState.index(VehicleCommandKind.get_vehicle_state, 1)].latched);
    assert(s.select_vehicle_category(now) && s._vehicle_category == 2);

    foreach (fault; [5u, 6u, 15u, 17u, 20u])
    {
        s._phase = s.Phase.ready;
        pending.kind = VehicleCommandKind.get_climate_state;
        s.handle_protocol_fault(fault, pending, false);
        assert(s._phase == s.Phase.failed);
        assert(s.retry_time(VehicleCommandKind.get_climate_state) > getTime());
        s.retry.succeeded(0);
        assert(s.retry_time(VehicleCommandKind.get_climate_state) > getTime());
    }

    pending.kind = VehicleCommandKind.get_charge_state;
    s.handle_protocol_fault(4, pending, true);
    assert(!s.validate() && s._phase == s.Phase.failed);
    s.retry = VehicleRetryState.init;
    s.reset_retry_status();
    assert(s.validate() && !s.retry.status.length && s._fault is null);
    s._phase = s.Phase.awaiting_approval;
    s._approval_deadline = now;
    s._last_rx_time = now;
    assert(s.advance(now) == CompletionStatus.error);
    assert(!s.validate() && !s.retry.failures[0].latched);
}

unittest
{
    import urt.mem : alloc, free;
    import manager.series : register_value_format;

    alias Current = Quantity!(int, ScaledUnits.ampere);

    static class Session : TeslaVehicleSession
    {
    nothrow @nogc:

        ~this() {}
        this() { super(CID(6)); }
        uint charges;
        override bool refresh_charge_state() { ++charges; return true; }
    }
    Session s = alloc!Session();
    scope(exit) free(s);
    TeslaVehicleScanner scanner = alloc!TeslaVehicleScanner(CID(7));
    scope(exit) free(scanner);
    s.attach(scanner, MACAddress(2, 3, 4, 5, 6, 7));

    DeviceTable devices;
    DeviceBuilder builder = devices.create("session-current");
    Device vehicle = builder.device;
    scope(exit) free(vehicle);
    builder.element("connected", register_value_format!bool());
    builder.element("last_seen", register_value_format!SysTime());
    builder.element("charging_state", register_value_format!String());
    builder.element("charging.enabled", register_value_format!bool());
    builder.element("charge.control.max", register_value_format!Current());
    Element* setpoint = builder.element("charge.control.setpoint", register_value_format!Current());
    builder.commit();
    scanner.register(s.name, vehicle);
    s._phase = s.Phase.ready;
    s.subscribe_vehicle_controls();
    assert(setpoint.access == Access.read);

    TeslaChargeState cs;
    void report(int amps, Access expect)
    {
        if (amps)
            cs.charging_amps.set(amps);
        else
            cs.charging_amps = typeof(cs.charging_amps).init;
        s._has_charge_state = true;
        s.publish_charge_state(cs);
        assert(setpoint.access == expect);
        assert(s.owns_charge_current == (expect == Access.read_write));
        assert(!amps || setpoint.normalised_value() == amps);
    }

    cs.charging_state.ensure().charging.ensure();
    cs.charge_current_request_max.set(32);
    report(0, Access.read);
    report(32, Access.read_write);
    scanner.charge_current(s.vin).command(5, getTime());
    report(5, Access.read_write);
    report(32, Access.read);
    report(0, Access.read);

    // a refused command must not reach the signing path, which would fail this keyless session
    assert(!s.set_charging_amps(5) && s._phase == s.Phase.ready);
    setpoint.value(Current(5));
    assert(s._phase == s.Phase.ready);

    // the override outlives a reconnect
    s.unsubscribe_vehicle_controls();
    s._has_charge_current = false;
    s.subscribe_vehicle_controls();
    report(0, Access.read);
    report(32, Access.read);

    // a charge that ends in a reply without a current still releases it
    cs.charging_state = typeof(cs.charging_state).init;
    cs.charging_state.ensure().complete.ensure();
    report(0, Access.read_write);
    cs.charging_state = typeof(cs.charging_state).init;
    cs.charging_state.ensure().charging.ensure();
    report(16, Access.read_write);
    report(20, Access.read);

    // so does an energy count that restarts
    cs.charge_energy_added.set(4);
    report(0, Access.read);
    cs.charge_energy_added.set(1);
    report(0, Access.read_write);

    // an idle car is polled quickly until the echo expires, even when its replies carry no current
    MonoTime now = getTime();
    s._last_poll_time = now - s.poll_idle;
    s._last_climate_poll_time = s._last_vehicle_poll_time = now + 3600.seconds;
    assert(s.poll(now) == now + s.poll_idle);
    scanner.charge_current(s.vin).command(7, now);
    s.charges = 0;
    MonoTime next = now + s.poll_charging;
    while (next <= now + 40.seconds)
    {
        next = s.poll(next);
        report(0, Access.read_write);
    }
    assert(s.charges >= 9 && next == s._last_poll_time + s.poll_idle);

    // the next charge query waits for the last one's reply, or for its timeout
    ubyte[16] uuid, tag;
    auto query = s.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_charge_state);
    s.charges = 0;
    query.sent_at = next;
    MonoTime deadline = next + s.pending_command_timeout;
    s._last_poll_time = next - s.poll_idle;
    assert(s.poll(next) == deadline && s.charges == 0);
    s._retry_poll = s.PollKind.charge;
    assert(s.poll(next) == deadline && s.charges == 0);
    *query = s.PendingCommand.init;
    s.poll(next);
    assert(s.charges == 1);
    query.active = true;
    query.kind = VehicleCommandKind.get_charge_state;
    query.sent_at = next;
    s._last_poll_time = next - s.poll_idle;
    s.poll(deadline);
    assert(s.charges == 2);
    s.unsubscribe_vehicle_controls();
}

unittest
{
    import urt.encoding : HexDecode;
    import urt.mem : alloc, free;
    import manager.series : register_value_format;
    import protocol.tesla.vehicle_device : materialise_vehicle, register_vehicle_formats;

    static class Session : TeslaVehicleSession
    {
    nothrow @nogc:

        ~this() {}
        this() { super(CID(8)); }
        uint asked;
        override bool signer_unchanged() { ++asked; return false; }
        bool capture;
        VehicleCommandKind sent;
        int sent_value;
        float sent_celsius;
        override bool send_command(VehicleCommandKind kind, int value, bool enabled, float celsius)
        {
            if (!capture)
                return super.send_command(kind, value, enabled, celsius);
            sent = kind;
            sent_value = value;
            sent_celsius = celsius;
            return true;
        }
    }
    Session s = alloc!Session();
    scope(exit) free(s);

    // the query on its way is refused before anything is signed, whoever asks for the next one
    s._phase = s.Phase.ready;
    assert(!s.refresh_charge_state() && s.asked == 1);
    ubyte[16] uuid, tag;
    auto query = s.reserve_pending_command(uuid[], tag[], VehicleCommandKind.get_charge_state);
    assert(!s.refresh_charge_state() && s.asked == 1);
    query.sent_at -= s.pending_command_timeout;
    assert(!s.refresh_charge_state() && s.asked == 2);

    TeslaVehicleScanner scanner = alloc!TeslaVehicleScanner(CID(9));
    scope(exit) free(scanner);
    s.attach(scanner, MACAddress(2, 3, 4, 5, 6, 7));
    register_vehicle_formats();
    DeviceTable devices;
    DeviceBuilder builder = devices.create("session-telemetry");
    Device vehicle = builder.device;
    scope(exit) free(vehicle);
    // existing elements keep their own scale
    builder.element("charge.control.max", register_value_format!(Quantity!(int, ScaledUnit(Ampere, -3))));
    Element* setpoint = builder.element("charge.control.setpoint", register_value_format!(Quantity!(int, ScaledUnit(Ampere, -3))));
    builder.element("drive.power", register_value_format!(Quantity!(int, ScaledUnits.watt)));
    Element* target = builder.element("hvac.target_temperature", register_value_format!(Quantity!(float, ScaledUnit(Kelvin))));
    builder.element("hvac.outside_temperature", register_value_format!(Quantity!(float, ScaledUnit(Kelvin))));
    materialise_vehicle(builder, "5YJ3E1EA5KF000001", true);
    builder.commit();
    scanner.register(s.name, vehicle);

    void number(const(char)[] path, double expect)
    {
        double difference = vehicle.find_element(path).value.asQuantity!double().value - expect;
        assert(difference < 0.001 && difference > -0.001);
    }
    void flag(const(char)[] path, bool expect)
    {
        assert(vehicle.find_element(path).value.asBool == expect);
    }
    void text(const(char)[] path, const(char)[] expect)
    {
        assert(vehicle.find_element(path).value.asString == expect);
    }

    static immutable ubyte[] charging = HexDecode!"12321a300a022a00c00650900737980736a50700004841b807e601c8070fd0070bd8075af80701900801d00820a80910b009a403";
    s.handle_command_response(charging, VehicleCommandKind.get_charge_state);
    assert(s.has_charge_state);
    flag("connected", true);
    text("charging_state", "charging");
    flag("charging.enabled", true);
    number("charging.target_soc", 80);
    flag("charging.scheduled", true);
    number("charging.schedule_time", 420);
    flag("charging.port_open", true);
    text("closures.charge_port", "open");
    number("battery.soc", 55);
    number("battery.usable_soc", 54);
    number("minutes_to_full", 90);
    number("charge.meter.voltage", 230);
    number("charge.meter.current", 15);
    number("charge.meter.power", 11000);
    number("charge.session.import", 12.5);
    flag("charge.plugged", true);
    number("charge.control.max", 32_000);
    number("charge.control.setpoint", 16_000);

    static immutable ubyte[] unplugged = HexDecode!"120c1a0a0a021200900738f80700";
    s.handle_command_response(unplugged, VehicleCommandKind.get_charge_state);
    text("charging_state", "disconnected");
    flag("charging.enabled", false);
    text("closures.charge_port", "closed");
    flag("charge.plugged", false);
    number("battery.soc", 56);
    number("battery.usable_soc", 54);
    assert(!vehicle.find_element("charge.meter.power").has_value);
    assert(!vehicle.find_element("charge.session.import").has_value);

    static immutable ubyte[] climate_on = HexDecode!"12632261f2010222009a02021200ad060000ac41b50600000441bd060000a041c50600009c41e80603f00601fd060000704185070000e041880701900702980703a00704a80705b00706b80707c00708c80709d00701e80701800801d8080be0080ca00903";
    s.handle_command_response(climate_on, VehicleCommandKind.get_climate_state);
    assert(s.has_climate_state);
    number("hvac.temperature", 21.5);
    number("hvac.outside_temperature", 281.4);
    number("hvac.target_temperature", 293.15);
    number("hvac.passenger_target_temperature", 19.5);
    number("hvac.min_temperature", 15);
    number("hvac.max_temperature", 28);
    number("hvac.fan_speed", 3);
    flag("hvac.power", true);
    text("hvac.state", "on");
    text("hvac.mode", "auto");
    flag("hvac.preconditioning", true);
    flag("hvac.battery.heating", true);
    text("hvac.defrost", "normal");
    text("hvac.climate_keeper_mode", "dog");
    number("hvac.steering_wheel.heating_level", 3);
    assert(!vehicle.find_element("hvac.steering_wheel.heater").has_value);
    number("hvac.seats.front_left.heating_level", 1);
    number("hvac.seats.front_right.heating_level", 2);
    number("hvac.seats.rear_left.heating_level", 3);
    number("hvac.seats.rear_right.heating_level", 4);
    number("hvac.seats.rear_center.heating_level", 5);
    number("hvac.seats.rear_right_back.heating_level", 6);
    number("hvac.seats.rear_left_back.heating_level", 7);
    number("hvac.seats.third_row_right.heating_level", 8);
    number("hvac.seats.third_row_left.heating_level", 9);
    number("hvac.seats.front_left.cooling_level", 11);
    number("hvac.seats.front_right.cooling_level", 12);

    static immutable ubyte[] climate_off = HexDecode!"120d220b9a02020a00f00600e80701";
    s.handle_command_response(climate_off, VehicleCommandKind.get_climate_state);
    flag("hvac.power", false);
    text("hvac.state", "off");
    text("hvac.mode", "off");
    text("hvac.defrost", "off");
    flag("hvac.steering_wheel.heater", true);
    number("hvac.temperature", 21.5);
    static immutable ubyte[] defrosting = HexDecode!"120722059a02021a00";
    s.handle_command_response(defrosting, VehicleCommandKind.get_climate_state);
    text("hvac.defrost", "max");

    static immutable ubyte[] driving = HexDecode!"12202a1e0a022a00b0060ab806f9ffffffffffffffff01c806c0c407d50600004841";
    s.handle_command_response(driving, VehicleCommandKind.get_vehicle_state);
    text("drive.gear", "drive");
    number("drive.speed", 20.1168);
    number("drive.power", -7000);
    number("drive.odometer", 1986.832);
    static immutable ubyte[] parked = HexDecode!"12092a070a021200b0060a";
    s.handle_command_response(parked, VehicleCommandKind.get_vehicle_state);
    text("drive.gear", "park");
    number("drive.speed", 16.09344);

    static immutable ubyte[] located = HexDecode!"12184216ad060000dcc1b50600401943b8068e02b50700009040";
    s.handle_command_response(located, VehicleCommandKind.get_vehicle_state, 1);
    number("location.latitude", -27.5);
    number("location.longitude", 153.25);
    number("location.heading", 270);
    number("location.accuracy", 4.5);

    static immutable ubyte[] closures = HexDecode!"121a4a18a80601b00600b80600c00601c80601d00600880701900700";
    s.handle_command_response(closures, VehicleCommandKind.get_vehicle_state, 2);
    text("closures.driver_front", "open");
    text("closures.driver_rear", "closed");
    text("closures.passenger_front", "closed");
    text("closures.passenger_rear", "open");
    text("closures.frunk", "open");
    text("closures.trunk", "closed");
    flag("access.locked", true);
    flag("access.user_present", false);

    static immutable ubyte[] tyres = HexDecode!"12259a012215000020401d0000304025000040402d000050405001580068007000800101880100";
    s.handle_command_response(tyres, VehicleCommandKind.get_vehicle_state, 3);
    number("tyres.front_left.pressure", 2.5);
    number("tyres.front_right.pressure", 2.75);
    number("tyres.rear_left.pressure", 3);
    number("tyres.rear_right.pressure", 3.25);
    flag("tyres.front_left.warning", true);
    flag("tyres.front_right.warning", false);
    flag("tyres.rear_left.warning", true);
    flag("tyres.rear_right.warning", false);

    // a reply cut short changes nothing
    s.handle_command_response(parked[0 .. $ - 1], VehicleCommandKind.get_vehicle_state);
    s.handle_command_response(climate_on[0 .. $ - 1], VehicleCommandKind.get_climate_state);
    static immutable ubyte[] second_part_broken = HexDecode!"120b22059a02020a002a02b006";
    s.handle_command_response(second_part_broken, VehicleCommandKind.get_vehicle_state);
    static immutable ubyte[] first_reading_broken = HexDecode!"12042202f00612052a03b00614";
    s.handle_command_response(first_reading_broken, VehicleCommandKind.get_vehicle_state);
    static immutable ubyte[] first_reading_cut = HexDecode!"12012212052a03b00614";
    s.handle_command_response(first_reading_cut, VehicleCommandKind.get_vehicle_state);
    number("drive.speed", 16.09344);
    text("hvac.defrost", "max");

    static immutable ubyte[] unknown_group = HexDecode!"120a2a03b00614f20102ffff";
    s.handle_command_response(unknown_group, VehicleCommandKind.get_vehicle_state);
    number("drive.speed", 32.18688);
    vehicle.find_element("connected").value(false);
    static immutable ubyte[] only_unknown = HexDecode!"1205f201020801";
    s.handle_command_response(only_unknown, VehicleCommandKind.get_vehicle_state);
    flag("connected", false);

    // 28 A then 16 A in one reply is a reading of 16 A, not a change at the car
    s.handle_command_response(charging, VehicleCommandKind.get_charge_state);
    assert(s.owns_charge_current);
    static immutable ubyte[] repeated = HexDecode!"12101a06d00820a8091c1a06d00820a80910";
    s.handle_command_response(repeated, VehicleCommandKind.get_charge_state);
    assert(s.owns_charge_current);
    number("charge.control.setpoint", 16_000);

    // the parts of a reply add up: a finished charge ends the user's hold wherever its current is reported
    static immutable ubyte[] overriding = HexDecode!"12081a06d00820a80914";
    static immutable ubyte[] split_state = HexDecode!"120b1a040a0232001a03a80910";
    static immutable ubyte[] split_reply = HexDecode!"12061a040a02320012071a050a00a80910";
    static immutable ubyte[] later_state = HexDecode!"120f1a040a022a001a070a023200a80910";
    foreach (part; 0 .. 3)
    {
        s.handle_command_response(charging, VehicleCommandKind.get_charge_state);
        s.handle_command_response(overriding, VehicleCommandKind.get_charge_state);
        assert(!s.owns_charge_current);
        number("charge.control.setpoint", 20_000);
        s.handle_command_response(part == 0 ? split_state : part == 1 ? split_reply : later_state, VehicleCommandKind.get_charge_state);
        assert(s.owns_charge_current);
        text("charging_state", "complete");
        number("charge.control.setpoint", 16_000);
    }

    // commands go out in the car's units, whatever the element's
    s.capture = true;
    s.subscribe_vehicle_controls();
    setpoint.value(Quantity!(int, ScaledUnit(Ampere, -3))(6600));
    assert(s.sent == VehicleCommandKind.set_charging_amps && s.sent_value == 7);
    setpoint.value(Quantity!(int, ScaledUnit(Ampere, -3))(12_400));
    assert(s.sent_value == 12);
    target.value(Quantity!(float, ScaledUnit(Kelvin))(294.65));
    assert(s.sent == VehicleCommandKind.climate_temperature && s.sent_celsius > 21.49 && s.sent_celsius < 21.51);
    s.unsubscribe_vehicle_controls();
}
