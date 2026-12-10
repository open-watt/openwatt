module protocol.zigbee.nwk.layer;

version (zigbee_nwk):

import urt.crypto.random;
import urt.endian;
import urt.log;
import urt.rand;
import urt.time;

import manager;

import protocol.zigbee.iface : is_zigbee_broadcast;
import protocol.zigbee.nwk.frame;
import protocol.zigbee.nwk.mac;
import protocol.zigbee.nwk.routing;
import protocol.zigbee.nwk.security;

import router.iface;
import router.iface.mac;
import router.iface.packet;
import router.iface.wpan;

nothrow @nogc:


enum NwkState : ubyte
{
    idle,
    scanning,
    associating,
    response_wait,
    polling,
    awaiting_key,
    up,
    failed,
}

enum NwkRole : ubyte
{
    end_device,
    router,
    coordinator,
}

// only the coordinator takes children; an end device and a router join by MAC association
struct NwkLayer
{
nothrow @nogc:

    enum ChildEvent : ubyte
    {
        keying,
        joined,
        left,
    }

    alias ChildHandler = void delegate(ushort address, EUI64 eui, ubyte capability, ChildEvent event) nothrow @nogc;

    alias DataHandler = void delegate(ref const NwkHeader hdr, const(ubyte)[] payload, bool secured, ubyte lqi, byte rssi) nothrow @nogc;
    alias SentHandler = void delegate(ubyte cookie, bool delivered) nothrow @nogc;
    alias StateHandler = void delegate(NwkState state) nothrow @nogc;

    enum size_t data_overhead = 8 + 14 + mic_length;
    enum size_t max_payload = mac_max_frame - mac_data_header - data_overhead;

    @disable this(this);

    NwkState state() const pure
        => _state;
    ushort pan_id() const pure
        => _pan_id;
    ushort address() const pure
        => _address;

    uint key_transport_start() const pure
        => _key_transport_start;
    ushort parent() const pure
        => _parent;
    EUI64 eui() const pure
        => _eui;
    EUI64 extended_pan_id() const pure
        => _extended_pan_id;
    ubyte channel() const pure
        => _wpan ? _wpan.channel : 0;
    ubyte capabilities() const pure
        => MacCapability.mains_power | MacCapability.rx_on_when_idle | MacCapability.allocate_address |
           (_router ? MacCapability.full_function : 0) | (_coordinator ? MacCapability.alternate_coordinator : 0);

    ref const(ubyte[16]) network_key(out ubyte sequence) const pure
    {
        sequence = _keys[_active_key].sequence;
        return _keys[_active_key].key;
    }

    // pan names the network to join, or the one to form; a coordinator picks whatever is left unset
    void start(WpanInterface wpan, EUI64 pan, ushort pan_id, NwkRole role, DataHandler on_data, SentHandler on_sent, StateHandler on_state, ChildHandler on_child)
    {
        assert(_state == NwkState.idle);

        _wpan = wpan;
        _join_pan = pan;
        _router = role != NwkRole.end_device;
        _coordinator = role == NwkRole.coordinator;
        _on_data = on_data;
        _on_sent = on_sent;
        _on_state = on_state;
        _on_child = on_child;

        _eui = reverse_eui(wpan.extended_address);
        _mac_sequence = cast(ubyte)rand();
        _sequence = cast(ubyte)rand();
        _scan_attempts = 0;

        wpan.subscribe(&on_frame, PacketFilter(type: PacketType.wpan));
        if (_coordinator)
            return form(pan_id);
        reset_radio();
        scan();
    }

    // radio is false when the radio is going down: nothing is sent, but what it holds of ours is taken back
    void stop(bool leave, bool radio = true)
    {
        if (_state == NwkState.idle)
            return;

        if (_tx_waiting)
        {
            _tx_waiting = false;
            _wpan.abort(_tx_handle);
        }
        if (radio)
        {
            if (leave && _state == NwkState.up)
            {
                // a leave of our own doing: no request, no rejoin, no children to remove
                static immutable ubyte[2] command = [NwkCommand.leave, 0x00];
                ubyte[mac_max_frame] frame = void;
                NwkHeader hdr = originate(nwk_broadcast_rx_on, NwkFrameType.command, 1);
                size_t length = build_frame(frame[], _router ? wpan_broadcast_short : _parent, hdr, command[]);
                if (length)
                    submit(frame[0 .. length], null);
            }
            reset_radio();
        }
        _wpan.unsubscribe(&on_frame);
        _wpan = null;

        if (_timer_armed)
        {
            g_app.cancel(&on_timer);
            _timer_armed = false;
        }
        _deadline = _retry_at = _poll_at = MonoTime();
        _tx_waiting = false;
        _tx_head = _tx_count = 0;

        _keys[] = NetworkKey();
        _counters[] = FrameCounter();
        _btt[] = Broadcast();
        _held[] = Held();
        _children[] = Child();
        _routes.clear();
        _candidate = Candidate();
        _parent_failures = 0;
        _keepalive_by_request = false;
        _pan_id = wpan_broadcast_pan;
        _address = _parent = wpan_no_short_address;
        _state = NwkState.idle;
    }

    bool send(ushort dst, NwkFrameType type, const(ubyte)[] payload, ubyte cookie, ubyte radius = nwk_max_radius)
    {
        if (_state != NwkState.up)
            return false;
        NwkHeader hdr = originate(dst, type, radius);
        return route(hdr, payload, TxKind.frame, cookie);
    }

    // the one frame that travels without network security: the key itself, to a child being admitted
    void send_key(ushort dst, const(ubyte)[] payload)
    {
        foreach (i, ref c; _children)
        {
            if (c.address != dst || c.admission != Admission.keying)
                continue;
            NwkHeader hdr = originate(dst, NwkFrameType.data, nwk_max_radius);
            hdr.security = false;
            if (!payload.length || _state != NwkState.up || !route(hdr, payload, TxKind.key, cast(ubyte)i))
                key_sent(cast(ubyte)i, false);
            return;
        }
    }

    void set_network_key(ref const ubyte[16] key, ubyte sequence)
    {
        size_t slot = _keys[_active_key].valid ? _active_key ^ 1 : _active_key;
        foreach (i, ref k; _keys)
        {
            if (k.valid && k.sequence == sequence)
                slot = i;
        }
        _keys[slot] = NetworkKey(key, sequence, true);

        if (_state != NwkState.awaiting_key)
            return;
        _active_key = cast(ubyte)slot;
        _deadline = MonoTime();
        _state = NwkState.up;
        log_noticef("zigbee.nwk", "joined PAN {0,04x} as {1,04x} under parent {2,04x}", _pan_id, _address, _parent);

        if (_router)
        {
            _routes.heard(_parent, _candidate.lqi, 0);
            send_link_status();
            _poll_at = getTime() + link_status_period;
        }
        else
        {
            send_timeout_request();
            _poll_at = getTime() + keepalive_interval;
        }
        arm();
        _on_state(_state);
    }

    void switch_key(ubyte sequence)
    {
        foreach (i, ref k; _keys)
        {
            if (k.valid && k.sequence == sequence)
                _active_key = cast(ubyte)i;
        }
    }

private:

    enum TxKind : ubyte
    {
        frame,
        relay,
        beacon,
        association_response,
        beacon_request,
        association,
        poll,
        keepalive,
        key,
    }

    enum tx_jobs = 8;
    enum mac_max_frame_retries = 3;
    enum mac_max_csma_backoffs = 4;
    enum parent_failure_limit = 5;
    enum scan_attempt_limit = 3;

    enum Duration scan_duration = 600.msecs;
    // macResponseWaitTime: 32 * aBaseSuperframeDuration symbols
    enum Duration response_wait_time = 492.msecs;
    enum Duration step_timeout = 2.seconds;
    enum Duration key_timeout = 10.seconds;
    enum Duration broadcast_delivery_time = 9.seconds;
    // nwkcMaxBroadcastJitter, in milliseconds
    enum broadcast_jitter = 64;
    // macTransactionPersistenceTime as Zigbee sets it
    enum Duration indirect_timeout = 7680.msecs;
    enum Duration keepalive_interval = dur!"minutes"(5);
    // 32 minutes, as the end device timeout request enumerates it
    enum ubyte requested_timeout = 5;

    struct TxJob
    {
        ubyte[mac_max_frame] frame;
        ubyte length;
        TxKind kind;
        ubyte cookie;
        ubyte no_ack;
        ubyte busy;
    }

    struct NetworkKey
    {
        ubyte[16] key;
        ubyte sequence;
        bool valid;
    }

    struct FrameCounter
    {
        ubyte[8] source;
        uint counter;
        ubyte key_seq;
        bool valid;

        // each key counts afresh, and a source that has moved to a newer key is not heard under the old one
        bool accepts(ref const AuxHeader aux) const pure nothrow @nogc
            => !valid || (aux.key_seq == key_seq ? aux.frame_counter > counter : cast(byte)(aux.key_seq - key_seq) > 0);
    }

    struct Broadcast
    {
        MonoTime expiry;
        ushort src;
        ubyte sequence;
    }

    enum HeldFor : ubyte
    {
        jitter,     // a broadcast's retransmission delay
        route,      // a route to its destination
        poll,       // its sleepy destination's next data request
    }

    struct Held
    {
        MonoTime at;        // unset marks a free slot
        NwkHeader hdr;
        ubyte length;
        ubyte cookie;
        TxKind kind;
        HeldFor reason;
        ubyte[max_payload] payload;
    }

    enum Admission : ubyte
    {
        polling,
        responding,
        keying,
        joined,
    }

    struct Child
    {
        EUI64 eui;
        ushort address = RoutingTables.none;
        ubyte capability;
        Admission admission;
    }

    struct Candidate
    {
        EUI64 extended_pan_id;
        ushort pan_id;
        ushort address;
        ubyte lqi;
        bool valid;
    }

    WpanInterface _wpan;
    DataHandler _on_data;
    SentHandler _on_sent;
    StateHandler _on_state;
    ChildHandler _on_child;

    MonoTime _deadline;
    MonoTime _retry_at;
    MonoTime _poll_at;
    MonoTime _timer_at;

    EUI64 _eui;
    EUI64 _join_pan;
    EUI64 _extended_pan_id;
    uint _frame_counter;
    uint _key_transport_start;
    int _tx_handle;
    ushort _pan_id = wpan_broadcast_pan;
    ushort _address = wpan_no_short_address;
    ushort _parent = wpan_no_short_address;
    NwkState _state;
    ubyte _mac_sequence;
    ubyte _sequence;
    ubyte _scan_attempts;
    ubyte _active_key;
    ubyte _parent_failures;
    ubyte _tx_head;
    ubyte _tx_count;
    ubyte _route_request_id;
    bool _tx_waiting;
    bool _timer_armed;
    bool _keepalive_by_request;
    bool _router;
    bool _coordinator;

    Candidate _candidate;
    NetworkKey[2] _keys;
    FrameCounter[16] _counters;
    Broadcast[16] _btt;
    RoutingTables _routes;
    Child[16] _children;
    Held[6] _held;
    TxJob[tx_jobs] _tx;

    void reset_radio()
    {
        _wpan.pan_id = wpan_broadcast_pan;
        _wpan.short_address = wpan_no_short_address;
    }

    void fail(const(char)[] reason)
    {
        log_warning("zigbee.nwk", reason);
        _deadline = _poll_at = MonoTime();
        _state = NwkState.failed;
        arm();
        _on_state(_state);
    }


    void arm()
    {
        // a unittest has no loop: it steps the deadlines by hand
        version (unittest)
            if (!g_app)
                return;
        MonoTime[3] times = [_deadline, _retry_at, _poll_at];
        MonoTime next;
        foreach (t; times)
        {
            if (t != MonoTime() && (next == MonoTime() || t < next))
                next = t;
        }
        foreach (ref h; _held)
        {
            if (h.at != MonoTime() && (next == MonoTime() || h.at < next))
                next = h.at;
        }
        if (_timer_armed)
        {
            if (_timer_at == next)
                return;
            g_app.cancel(&on_timer);
            _timer_armed = false;
        }
        if (next != MonoTime())
        {
            g_app.schedule(next, &on_timer);
            _timer_at = next;
            _timer_armed = true;
        }
    }

    void on_timer(MonoTime)
    {
        _timer_armed = false;
        MonoTime now = getTime();
        if (_retry_at != MonoTime() && now >= _retry_at)
        {
            _retry_at = MonoTime();
            transmit_head();
        }
        if (_poll_at != MonoTime() && now >= _poll_at)
            periodic(now);
        release_held(now);
        if (_deadline != MonoTime() && now >= _deadline)
        {
            _deadline = MonoTime();
            on_deadline();
        }
        if (_state != NwkState.idle)
            arm();
    }

    void on_deadline()
    {
        final switch (_state)
        {
            case NwkState.scanning:
                if (_candidate.valid)
                    associate();
                else if (++_scan_attempts < scan_attempt_limit)
                    scan();
                else
                    fail("no joinable network answered the beacon request");
                break;
            case NwkState.associating:
                fail("the association request was never sent");
                break;
            case NwkState.response_wait:
            {
                TxJob* job = next_job();
                size_t length = format_data_request(job.frame[], _mac_sequence++, _pan_id, _parent, _eui);
                _state = NwkState.polling;
                _deadline = getTime() + step_timeout;
                commit(job, length, TxKind.poll);
                break;
            }
            case NwkState.polling:
                fail("the parent sent no association response");
                break;
            case NwkState.awaiting_key:
                fail("the trust center did not deliver the network key");
                break;
            case NwkState.idle, NwkState.up, NwkState.failed:
                break;
        }
    }


    void form(ushort pan_id)
    {
        _extended_pan_id = _join_pan;
        while (_extended_pan_id == EUI64() || _extended_pan_id == EUI64.broadcast)
        {
            foreach (ref b; _extended_pan_id.b)
                b = cast(ubyte)rand();
        }
        _pan_id = pan_id != wpan_broadcast_pan ? pan_id : cast(ushort)(rand() % wpan_no_short_address);
        _address = 0x0000;
        _wpan.pan_id = _pan_id;
        _wpan.short_address = _address;

        // TODO: keep the key and the key-transport counter across restarts
        ubyte[20] entropy = void;
        if (!crypto_random_bytes(entropy[]).succeeded)
        {
            fail("no cryptographic random source for the network key");
            return;
        }
        NetworkKey key;
        key.key = entropy[0 .. 16];
        key.valid = true;
        // nothing persists yet, so a random start keeps a restart from reusing a key-transport nonce
        _key_transport_start = entropy[16 .. 20].littleEndianToNative!uint & 0x7FFF_FFFF;
        _keys[0] = key;
        _active_key = 0;

        _state = NwkState.up;
        log_noticef("zigbee.nwk", "formed PAN {0,04x} on channel {1}", _pan_id, _wpan.channel);
        send_link_status();
        _poll_at = getTime() + link_status_period;
        arm();
        _on_state(_state);
    }

    void send_beacon()
    {
        if (_tx_count == tx_jobs)
            return;
        ZigbeeBeacon beacon;
        beacon.extended_pan_id = _extended_pan_id;
        // no superframe, PAN coordinator, association permitted
        beacon.superframe = 0xCFFF;
        beacon.stack_profile = zigbee_stack_profile_pro;
        beacon.protocol_version = nwk_protocol_version;
        // depth 0 with room for routers and end devices
        beacon.capacity = 0x84;
        TxJob* job = next_job();
        commit(job, format_beacon(job.frame[], _mac_sequence++, _pan_id, _address, beacon), TxKind.beacon);
    }

    inout(Child)* child(ushort address) inout pure
    {
        foreach (ref c; _children)
        {
            if (c.address == address && c.admission >= Admission.keying)
                return &c;
        }
        return null;
    }

    inout(Child)* child(ref const EUI64 eui) inout pure
    {
        foreach (ref c; _children)
        {
            if (c.address != RoutingTables.none && c.eui == eui)
                return &c;
        }
        return null;
    }

    // the association response waits for the device's data request, as an indirect transmission must
    void admit(EUI64 eui, ubyte capability)
    {
        if (eui == EUI64() || eui == _eui || eui.is_zigbee_broadcast)
            return;
        Child* c = child(eui);
        if (c && (c.admission == Admission.responding || c.admission == Admission.keying))
            return;
        if (!c)
        {
            foreach (ref candidate; _children)
            {
                if (candidate.address == RoutingTables.none)
                {
                    c = &candidate;
                    break;
                }
            }
            // TODO: answer with "PAN at capacity" instead of leaving the device to time out
            if (!c)
                return;
            ushort address;
            do
                address = cast(ushort)rand();
            while (address == 0 || address >= 0xFFF8 || child(address) || _routes.next_hop(address) != RoutingTables.none);
            c.eui = eui;
            c.address = address;
        }
        c.capability = capability;
        c.admission = Admission.polling;
    }

    void on_mac_command(ref const WpanFrame mhr, const(ubyte)[] payload)
    {
        switch (payload[0])
        {
            case MacCommand.beacon_request:
                send_beacon();
                break;

            case MacCommand.association_request:
                if (payload.length >= 2 && mhr.src_mode == WpanAddressMode.extended && mhr.dst_pan == _pan_id)
                    admit(reverse_eui(mhr.src), payload[1]);
                break;

            case MacCommand.data_request:
            {
                if (mhr.src_mode == WpanAddressMode.short_)
                {
                    release_held(getTime(), HeldFor.poll, cast(ushort)mhr.src.ul);
                    break;
                }
                EUI64 eui = reverse_eui(mhr.src);
                Child* c = child(eui);
                if (!c || c.admission != Admission.polling || _tx_count == tx_jobs)
                    break;
                c.admission = Admission.responding;
                TxJob* job = next_job();
                size_t length = format_association_response(job.frame[], _mac_sequence++, _pan_id, eui, _eui, c.address, 0);
                commit(job, length, TxKind.association_response, cast(ubyte)(c - _children.ptr));
                break;
            }

            default:
                break;
        }
    }

    void scan()
    {
        _candidate = Candidate();
        _state = NwkState.scanning;
        _deadline = getTime() + scan_duration;
        TxJob* job = next_job();
        commit(job, format_beacon_request(job.frame[], _mac_sequence++), TxKind.beacon_request);
        arm();
    }

    void associate()
    {
        _pan_id = _candidate.pan_id;
        _parent = _candidate.address;
        _extended_pan_id = _candidate.extended_pan_id;
        _wpan.pan_id = _pan_id;

        log_infof("zigbee.nwk", "associating with {0,04x} in PAN {1,04x}", _parent, _pan_id);

        _state = NwkState.associating;
        _deadline = getTime() + step_timeout;
        TxJob* job = next_job();
        commit(job, format_association_request(job.frame[], _mac_sequence++, _pan_id, _parent, _eui, capabilities), TxKind.association);
    }

    void on_beacon(ref const WpanFrame mhr, const(ubyte)[] payload, ubyte lqi)
    {
        ZigbeeBeacon beacon;
        if (mhr.src_mode != WpanAddressMode.short_ || !beacon.parse(payload))
            return;
        if (beacon.stack_profile != zigbee_stack_profile_pro || beacon.protocol_version < nwk_protocol_version)
            return;
        if (!beacon.permit_join || !(_router ? beacon.router_capacity : beacon.end_device_capacity))
            return;
        if (_join_pan != EUI64() && beacon.extended_pan_id != _join_pan)
            return;
        if (_candidate.valid && lqi <= _candidate.lqi)
            return;
        _candidate = Candidate(beacon.extended_pan_id, mhr.src_pan, cast(ushort)mhr.src.ul, lqi, true);
    }

    void on_association_response(const(ubyte)[] payload)
    {
        ubyte status = payload[3];
        if (status != 0)
        {
            fail(status == 1 ? "association refused: the PAN is at capacity" : "association refused: access denied");
            return;
        }
        ushort address = cast(ushort)(payload[1] | (payload[2] << 8));
        if (is_nwk_broadcast(address))
        {
            fail("association gave no usable address");
            return;
        }
        _address = address;
        _wpan.short_address = _address;
        _state = NwkState.awaiting_key;
        _deadline = getTime() + key_timeout;
        arm();
        _on_state(_state);
    }


    TxJob* next_job()
    {
        assert(_tx_count < tx_jobs);
        return &_tx[(_tx_head + _tx_count) % tx_jobs];
    }

    void commit(TxJob* job, size_t length, TxKind kind, ubyte cookie = 0)
    {
        job.length = cast(ubyte)length;
        job.kind = kind;
        job.cookie = cookie;
        job.no_ack = job.busy = 0;
        if (++_tx_count == 1)
            transmit_head();
    }

    int submit(const(ubyte)[] frame, MessageCallback callback)
    {
        StackPacket p;
        p.init!WpanFrame(frame).parse(frame);
        return _wpan.forward(&p.packet, callback);
    }

    void transmit_head()
    {
        if (_tx_count == 0 || _tx_waiting)
            return;
        ubyte head = _tx_head;
        TxJob* job = &_tx[head];
        _tx_waiting = true;
        int handle = submit(job.frame[0 .. job.length], &on_mac_result);
        // a synchronous completion may have moved on to the next job, which holds the handle now
        if (_tx_waiting && _tx_head == head)
            _tx_handle = handle;
    }

    void on_mac_result(int, MessageState result)
    {
        if (result <= MessageState.in_flight || !_tx_waiting)
            return;
        _tx_waiting = false;

        TxJob* job = &_tx[_tx_head];
        bool delivered = result == MessageState.complete;
        ushort lost_hop = RoutingTables.none;
        NwkHeader lost;
        if (!delivered)
        {
            bool no_ack = result == MessageState.delivery_failed;
            if (no_ack ? ++job.no_ack <= mac_max_frame_retries : ++job.busy <= mac_max_csma_backoffs)
            {
                _retry_at = getTime() + msecs(1 + rand() % 8);
                arm();
                return;
            }
            if (no_ack && !_router)
                ++_parent_failures;
            else if (no_ack && job.kind <= TxKind.relay)
            {
                lost_hop = cast(ushort)(job.frame[5] | (job.frame[6] << 8));
                if (job.kind == TxKind.relay)
                    lost.parse(job.frame[mac_data_header .. job.length]);
            }
        }
        else
            _parent_failures = 0;

        TxKind kind = job.kind;
        ubyte cookie = job.cookie;
        _tx_head = (_tx_head + 1) % tx_jobs;
        --_tx_count;
        transmit_head();

        if (lost_hop != RoutingTables.none)
        {
            _routes.link_failed(lost_hop);
            if (kind == TxKind.relay && lost.type == NwkFrameType.data)
                send_status(lost.src, NwkStatus.non_tree_link_failure, lost.dst);
        }

        final switch (kind)
        {
            case TxKind.beacon_request, TxKind.keepalive, TxKind.relay, TxKind.beacon:
                break;
            case TxKind.association_response:
            {
                Child* c = &_children[cookie];
                if (c.admission != Admission.responding)
                    break;
                if (!delivered)
                {
                    *c = Child();
                    break;
                }
                c.admission = Admission.keying;
                forget_counter(c.eui.b);
                _on_child(c.address, c.eui, c.capability, ChildEvent.keying);
                break;
            }
            case TxKind.key:
                key_sent(cookie, delivered);
                break;
            case TxKind.association:
                if (_state != NwkState.associating)
                    break;
                if (!delivered)
                    return fail("the parent did not acknowledge the association request");
                _state = NwkState.response_wait;
                _deadline = getTime() + response_wait_time;
                arm();
                break;
            case TxKind.poll:
                if (_state == NwkState.polling && !delivered)
                    return fail("the parent did not acknowledge the association poll");
                break;
            case TxKind.frame:
                if (cookie != 0)
                    _on_sent(cookie, delivered);
                break;
        }

        if (_state == NwkState.up && _parent_failures >= parent_failure_limit)
            fail("the parent has stopped acknowledging; the network is lost");
    }


    NwkHeader originate(ushort dst, NwkFrameType type, ubyte radius)
    {
        NwkHeader hdr;
        hdr.type = type;
        hdr.security = true;
        hdr.dst = dst;
        hdr.src = _address;
        hdr.radius = radius;
        hdr.sequence = _sequence++;
        if (type == NwkFrameType.command)
            hdr.set_src_eui(_eui);
        else if (!is_nwk_broadcast(dst))
            hdr.discover_route = NwkDiscoverRoute.enable;
        return hdr;
    }

    // network security is hop by hop: every frame leaves under our own counter, whoever originated it
    size_t build_frame(ubyte[] frame, ushort hop, ref const NwkHeader hdr, const(ubyte)[] payload)
    {
        if (!hdr.security)
        {
            size_t plain = mac_data_header + hdr.length + payload.length;
            if (plain > frame.length || plain > mac_max_frame)
                return 0;
            format_mac_data_header(frame, _mac_sequence++, _pan_id, hop, _address, hop != wpan_broadcast_short);
            hdr.format(frame[mac_data_header .. plain]);
            frame[plain - payload.length .. plain] = payload[];
            return plain;
        }

        const(NetworkKey)* key = &_keys[_active_key];
        if (!key.valid)
            return 0;

        AuxHeader aux;
        aux.control = 0x20 | (SecurityKeyId.network << 3);
        aux.frame_counter = _frame_counter;
        aux.source = _eui.b;
        aux.key_seq = key.sequence;

        size_t header = hdr.length, security = aux.length;
        size_t total = mac_data_header + header + security + payload.length + mic_length;
        if (total > frame.length || total > mac_max_frame || _frame_counter == uint.max)
            return 0;
        ++_frame_counter;

        format_mac_data_header(frame, _mac_sequence++, _pan_id, hop, _address, hop != wpan_broadcast_short);
        ubyte[] nwk = frame[mac_data_header .. total];
        hdr.format(nwk);
        aux.format(nwk[header .. $]);
        nwk[header + security .. header + security + payload.length] = payload[];
        secure_frame(key.key, nwk, header, header + security, payload.length, aux);
        return total;
    }

    unittest
    {
        NwkLayer layer;
        layer._keys[0].valid = true;
        NwkHeader hdr;
        hdr.security = true;
        ubyte[mac_max_frame] frame = void;
        layer._frame_counter = uint.max - 1;
        assert(layer.build_frame(frame[], 0x0000, hdr, null) != 0);
        assert(layer._frame_counter == uint.max);
        assert(layer.build_frame(frame[], 0x0000, hdr, null) == 0);
    }

    bool enqueue(ushort hop, ref const NwkHeader hdr, const(ubyte)[] payload, TxKind kind, ubyte cookie)
    {
        if (_tx_count == tx_jobs)
            return false;
        TxJob* job = next_job();
        size_t length = build_frame(job.frame[], hop, hdr, payload);
        if (length == 0)
            return false;
        commit(job, length, kind, cookie);
        return true;
    }

    bool route(ref const NwkHeader hdr, const(ubyte)[] payload, TxKind kind, ubyte cookie)
    {
        if (!_router)
            return enqueue(_parent, hdr, payload, kind, cookie);
        if (is_nwk_broadcast(hdr.dst))
            return enqueue(wpan_broadcast_short, hdr, payload, kind, cookie);
        if (const(Child)* c = child(hdr.dst))
        {
            if (c.capability & MacCapability.rx_on_when_idle)
                return enqueue(c.address, hdr, payload, kind, cookie);
            return hold(hdr, payload, kind, cookie, getTime() + indirect_timeout, HeldFor.poll);
        }

        ushort hop = _routes.next_hop(hdr.dst);
        if (hop == RoutingTables.none)
        {
            bool underway = awaiting_route(hdr.dst);
            if (!hold(hdr, payload, kind, cookie, getTime() + route_discovery_time, HeldFor.route))
                return false;
            if (!underway)
                discover(hdr.dst);
            return true;
        }

        // a concentrator cannot answer until it has been told the way back
        const(RoutingTables.Route)* r = kind == TxKind.frame ? _routes.route(hdr.dst) : null;
        if (r && (r.flags & RouteFlags.record_required))
        {
            static immutable ubyte[2] record = [NwkCommand.route_record, 0];
            NwkHeader command = originate(hdr.dst, NwkFrameType.command, nwk_max_radius);
            enqueue(hop, command, record[], TxKind.frame, 0);
        }
        return enqueue(hop, hdr, payload, kind, cookie);
    }

    void discover(ushort dst)
    {
        ubyte id = _route_request_id++;
        _routes.add_discovery(_address, id, dst, _address, 0, getTime());
        ubyte[6] request = [NwkCommand.route_request, 0, id, cast(ubyte)dst, cast(ubyte)(dst >> 8), 0];
        send(nwk_broadcast_routers, NwkFrameType.command, request[], 0);
    }

    bool hold(ref const NwkHeader hdr, const(ubyte)[] payload, TxKind kind, ubyte cookie, MonoTime at, HeldFor reason)
    {
        if (payload.length > max_payload || hdr.source_route)
            return false;
        foreach (ref h; _held)
        {
            if (h.at != MonoTime())
                continue;
            h.at = at;
            h.hdr = hdr;
            h.length = cast(ubyte)payload.length;
            h.cookie = cookie;
            h.kind = kind;
            h.reason = reason;
            h.payload[0 .. payload.length] = payload[];
            arm();
            return true;
        }
        return false;
    }

    bool awaiting_route(ushort dst) const pure
    {
        foreach (ref h; _held)
        {
            if (h.at != MonoTime() && h.reason == HeldFor.route && h.hdr.dst == dst)
                return true;
        }
        return false;
    }

    // sends the broadcasts whose jitter has run out and whatever was waiting on address for reason; the rest that has come due is lost
    void release_held(MonoTime now, HeldFor reason = HeldFor.jitter, ushort address = RoutingTables.none)
    {
        foreach (ref h; _held)
        {
            if (h.at == MonoTime())
                continue;
            bool found = h.reason == reason && h.hdr.dst == address;
            if (!found && now < h.at)
                continue;
            Held frame = h;
            h.at = MonoTime();
            const(ubyte)[] payload = frame.payload[0 .. frame.length];
            bool sent = found && reason == HeldFor.poll ? enqueue(address, frame.hdr, payload, frame.kind, frame.cookie)
                      : found || frame.reason == HeldFor.jitter ? route(frame.hdr, payload, frame.kind, frame.cookie) : false;
            if (!sent)
                undeliverable(frame.hdr, frame.kind, frame.cookie);
        }
    }

    void undeliverable(ref const NwkHeader hdr, TxKind kind, ubyte cookie)
    {
        if (kind == TxKind.relay)
        {
            if (hdr.type == NwkFrameType.data && !is_nwk_broadcast(hdr.dst))
                send_status(hdr.src, NwkStatus.no_route_available, hdr.dst);
        }
        else if (kind == TxKind.key)
            key_sent(cookie, false);
        else if (cookie != 0)
            _on_sent(cookie, false);
    }

    void key_sent(ubyte index, bool delivered)
    {
        Child* c = &_children[index];
        if (c.admission != Admission.keying)
            return;
        if (!delivered)
        {
            *c = Child();
            return;
        }
        c.admission = Admission.joined;
        _on_child(c.address, c.eui, c.capability, ChildEvent.joined);
    }

    void send_status(ushort to, NwkStatus status, ushort subject)
    {
        ubyte[4] command = [NwkCommand.network_status, status, cast(ubyte)subject, cast(ubyte)(subject >> 8)];
        send(to, NwkFrameType.command, command[], 0);
    }

    void send_link_status()
    {
        ubyte[2 + 16 * 3] command = void;
        size_t length = _routes.format_link_status(command[]);
        send(nwk_broadcast_routers, NwkFrameType.command, command[0 .. length], 0, 1);
    }

    void relay(ref const NwkHeader hdr, const(ubyte)[] content)
    {
        if (hdr.radius <= 1)
            return;
        NwkHeader onward = hdr;
        --onward.radius;

        // each relay of a route record signs the path
        ubyte[max_payload] record = void;
        if (hdr.type == NwkFrameType.command && content.length >= 2 && content[0] == NwkCommand.route_record)
        {
            if (content.length + 2 > record.length)
                return;
            record[0 .. content.length] = content[];
            ++record[1];
            record[content.length] = cast(ubyte)_address;
            record[content.length + 1] = cast(ubyte)(_address >> 8);
            content = record[0 .. content.length + 2];
        }

        if (!hdr.source_route)
        {
            if (!route(onward, content, TxKind.relay, 0))
                undeliverable(onward, TxKind.relay, 0);
            return;
        }

        size_t at = hdr.relay_index * 2;
        if (at + 2 > hdr.relays.length || (hdr.relays[at] | (hdr.relays[at + 1] << 8)) != _address)
            return;
        ushort hop = hdr.dst;
        if (hdr.relay_index != 0)
        {
            --onward.relay_index;
            hop = cast(ushort)(hdr.relays[onward.relay_index * 2] | (hdr.relays[onward.relay_index * 2 + 1] << 8));
        }
        if (is_nwk_broadcast(hop) || hop == _address)
            return;
        enqueue(hop, onward, content, TxKind.relay, 0);
    }

    void send_timeout_request()
    {
        static immutable ubyte[3] command = [NwkCommand.end_device_timeout_request, requested_timeout, 0x00];
        send(_parent, NwkFrameType.command, command[], 0, 1);
    }

    void periodic(MonoTime now)
    {
        _poll_at = now + (_router ? link_status_period + msecs(rand() % 1000) : keepalive_interval);
        if (_state != NwkState.up)
            return;
        if (_router)
        {
            _routes.age();
            send_link_status();
        }
        else if (_keepalive_by_request)
            send_timeout_request();
        else if (_tx_count < tx_jobs)
        {
            TxJob* job = next_job();
            commit(job, format_data_request(job.frame[], _mac_sequence++, _pan_id, _parent, _address), TxKind.keepalive);
        }
    }


    void on_frame(const(Packet)* p, BaseInterface, PacketDirection, void*)
    {
        const(ubyte)[] frame = cast(const(ubyte)[])p.data;
        WpanFrame mhr;
        size_t offset = mhr.parse(frame);
        // Zigbee never secures at the MAC
        if (offset == 0 || (mhr.frame_control & 0x0008))
            return;
        const(ubyte)[] payload = frame[offset .. $];
        ref const info = p.hdr!WpanFrame;

        switch (mhr.frame_type)
        {
            case WpanFrameType.beacon:
                if (_state == NwkState.scanning)
                    on_beacon(mhr, payload, info.lqi);
                break;
            case WpanFrameType.command:
                bool associating = _state >= NwkState.associating && _state <= NwkState.polling;
                if (associating && payload.length >= 4 && payload[0] == MacCommand.association_response &&
                    mhr.dst_pan == _pan_id && mhr.dst_mode == WpanAddressMode.extended && reverse_eui(mhr.dst) == _eui)
                    on_association_response(payload);
                else if (_coordinator && _state == NwkState.up && payload.length != 0)
                    on_mac_command(mhr, payload);
                break;
            case WpanFrameType.data:
                on_mac_data(mhr, payload, info.lqi, info.rssi);
                break;
            default:
                break;
        }
    }

    void on_mac_data(ref const WpanFrame mhr, const(ubyte)[] payload, ubyte lqi, byte rssi)
    {
        if (_state != NwkState.awaiting_key && _state != NwkState.up)
            return;
        if (mhr.dst_pan != _pan_id || mhr.dst_mode != WpanAddressMode.short_ || mhr.src_mode != WpanAddressMode.short_)
            return;
        if (mhr.dst.ul != _address && mhr.dst.ul != wpan_broadcast_short)
            return;
        if (is_nwk_broadcast(cast(ushort)mhr.src.ul) || (!_router && mhr.src.ul != _parent))
            return;

        NwkHeader hdr;
        size_t header = hdr.parse(payload);
        if (header == 0 || hdr.protocol_version != nwk_protocol_version || hdr.type > NwkFrameType.command || hdr.src == _address || is_nwk_broadcast(hdr.src))
            return;
        bool broadcast = hdr.dst == nwk_broadcast_all || hdr.dst == nwk_broadcast_rx_on || (_router && hdr.dst == nwk_broadcast_routers);
        if (!broadcast && (is_nwk_broadcast(hdr.dst) || (hdr.dst != _address && !_router)))
            return;

        ubyte[mac_max_frame] plain = void;
        const(ubyte)[] content = payload[header .. $];
        if (hdr.security)
        {
            AuxHeader aux;
            size_t security = aux.parse(content);
            if (security == 0 || aux.key_id != SecurityKeyId.network || !aux.extended_nonce)
                return;
            NetworkKey* key = find_key(aux.key_seq);
            FrameCounter* counter = find_counter(aux.source);
            if (!key || !counter || !counter.accepts(aux))
                return;

            plain[0 .. payload.length] = payload[];
            ptrdiff_t length = unsecure_frame(key.key, plain[0 .. payload.length], header, header + security, aux);
            if (length < 0)
                return;
            content = plain[header + security .. header + security + length];

            *counter = FrameCounter(aux.source, aux.frame_counter, aux.key_seq, true);
            if (cast(byte)(key.sequence - _keys[_active_key].sequence) > 0)
                _active_key = cast(ubyte)(key - _keys.ptr);
        }
        else if (_state == NwkState.up)
            return; // only the network key itself travels without network security

        if (!broadcast && hdr.dst != _address)
        {
            if (hdr.security && mhr.dst.ul == _address)
                relay(hdr, content);
            return;
        }

        // a route request is told apart by its discovery, not by the broadcast it rode in on
        bool request = hdr.type == NwkFrameType.command && hdr.security && content.length != 0 && content[0] == NwkCommand.route_request;
        if (broadcast && !request)
        {
            if (!note_broadcast(hdr.src, hdr.sequence))
                return;
            if (_router && hdr.security && hdr.radius > 1)
            {
                NwkHeader onward = hdr;
                --onward.radius;
                hold(onward, content, TxKind.relay, 0, getTime() + msecs(rand() % broadcast_jitter), HeldFor.jitter);
            }
        }

        if (hdr.source_route)
        {
            RoutingTables.Route* r = _routes.route(hdr.src);
            if (r && !(r.flags & RouteFlags.no_record_table))
                r.flags &= ~RouteFlags.record_required;
        }

        if (hdr.type == NwkFrameType.command)
        {
            if (hdr.security)
                on_command(hdr, content, cast(ushort)mhr.src.ul, lqi);
        }
        else
            _on_data(hdr, content, hdr.security, lqi, rssi);
    }

    void on_command(ref const NwkHeader hdr, const(ubyte)[] payload, ushort sender, ubyte lqi)
    {
        if (payload.length < 1)
            return;
        switch (payload[0])
        {
            case NwkCommand.leave:
                if (payload.length < 2)
                    break;
                // a request tells us to go; otherwise the sender announces its own leaving
                if (payload[1] & 0x40)
                {
                    if (!_coordinator && hdr.dst == _address && (hdr.src == _parent || hdr.src == 0x0000))
                        fail("told to leave the network");
                }
                else if (!_router && hdr.src == _parent)
                    fail("the parent left the network");
                else if (Child* c = child(hdr.src))
                {
                    // a keying child's slot is released only by its key's completion, held or not
                    if (c.admission != Admission.joined)
                        break;
                    Child gone = *c;
                    *c = Child();
                    forget_counter(gone.eui.b);
                    _on_child(gone.address, gone.eui, gone.capability, ChildEvent.left);
                }
                break;

            case NwkCommand.end_device_timeout_request:
            {
                if (!child(hdr.src))
                    break;
                // any timeout is accepted, since children are never aged out; a data poll keeps the child alive
                static immutable ubyte[3] response = [NwkCommand.end_device_timeout_response, 0x00, 0x01];
                send(hdr.src, NwkFrameType.command, response[], 0, 1);
                break;
            }

            case NwkCommand.route_request:
            {
                if (!_router || payload.length < 6)
                    break;
                // a parent answers for its end devices
                ushort wanted = cast(ushort)(payload[3] | (payload[4] << 8));
                ushort responder = child(wanted) ? wanted : _address;
                ubyte cost;
                RequestAction action = _routes.on_route_request(responder, hdr.src, sender, lqi, payload, getTime(), cost);
                if (action == RequestAction.reply)
                {
                    ubyte[8] reply = [NwkCommand.route_reply, 0, payload[2], cast(ubyte)hdr.src, cast(ubyte)(hdr.src >> 8),
                                      cast(ubyte)responder, cast(ubyte)(responder >> 8), _routes.cost(sender, lqi)];
                    NwkHeader command = originate(sender, NwkFrameType.command, nwk_max_radius);
                    enqueue(sender, command, reply[], TxKind.frame, 0);
                }
                else if (action == RequestAction.relay && hdr.radius > 1 && payload.length <= max_payload)
                {
                    ubyte[max_payload] request = void;
                    request[0 .. payload.length] = payload[];
                    request[5] = cost;
                    NwkHeader onward = hdr;
                    --onward.radius;
                    hold(onward, request[0 .. payload.length], TxKind.relay, 0, getTime() + msecs(rand() % broadcast_jitter), HeldFor.jitter);
                }
                break;
            }

            case NwkCommand.route_reply:
            {
                if (!_router || hdr.dst != _address || payload.length > max_payload)
                    break;
                ushort forward_to;
                ubyte cost;
                if (!_routes.on_route_reply(_address, sender, lqi, payload, getTime(), forward_to, cost))
                    break;
                if (forward_to != RoutingTables.none)
                {
                    ubyte[max_payload] reply = void;
                    reply[0 .. payload.length] = payload[];
                    reply[7] = cost;
                    NwkHeader command = originate(forward_to, NwkFrameType.command, cast(ubyte)(hdr.radius > 1 ? hdr.radius - 1 : 1));
                    enqueue(forward_to, command, reply[0 .. payload.length], TxKind.frame, 0);
                }
                release_held(getTime(), HeldFor.route, cast(ushort)(payload[5] | (payload[6] << 8)));
                break;
            }

            case NwkCommand.link_status:
                if (_router && sender == hdr.src)
                    _routes.on_link_status(_address, sender, lqi, payload);
                break;

            case NwkCommand.network_status:
            {
                if (payload.length < 4)
                    break;
                ushort subject = cast(ushort)(payload[2] | (payload[3] << 8));
                if (payload[1] == NwkStatus.address_conflict && subject == _address && !_coordinator)
                    fail("our network address is in conflict");
                else if (_router && hdr.dst == _address && payload[1] != NwkStatus.address_conflict)
                    _routes.drop_route(subject);
                else
                    log_debugf("zigbee.nwk", "network status {0,02x} for {1,04x} from {2,04x}", payload[1], subject, hdr.src);
                break;
            }

            case NwkCommand.end_device_timeout_response:
                if (payload.length < 3)
                    break;
                if (payload[1] != 0)
                    log_warning("zigbee.nwk", "the parent refused the end device timeout: status ", payload[1]);
                else
                    _keepalive_by_request = (payload[2] & 0x03) == 0x02;
                break;

            case NwkCommand.rejoin_response, NwkCommand.network_update, NwkCommand.network_report, NwkCommand.link_power_delta:
                log_warningf("zigbee.nwk", "TODO: NWK command {0,02x} from {1,04x} is not handled", payload[0], hdr.src);
                break;

            default:
                break;
        }
    }

    NetworkKey* find_key(ubyte sequence)
    {
        foreach (ref k; _keys)
        {
            if (k.valid && k.sequence == sequence)
                return &k;
        }
        return null;
    }

    void forget_counter(ref const ubyte[8] source)
    {
        foreach (ref c; _counters)
        {
            if (c.valid && c.source == source)
                c = FrameCounter();
        }
    }

    FrameCounter* find_counter(ref const ubyte[8] source)
    {
        FrameCounter* empty;
        foreach (ref c; _counters)
        {
            if (c.valid && c.source == source)
                return &c;
            if (!c.valid && !empty)
                empty = &c;
        }
        // a full table refuses a new source; forgetting one it holds would reopen that source to replay
        return empty;
    }

    bool note_broadcast(ushort src, ubyte sequence)
    {
        MonoTime now = getTime();
        Broadcast* slot = &_btt[0];
        foreach (ref b; _btt)
        {
            if (b.expiry > now && b.src == src && b.sequence == sequence)
                return false;
            if (b.expiry < slot.expiry)
                slot = &b;
        }
        *slot = Broadcast(now + broadcast_delivery_time, src, sequence);
        return true;
    }
}


unittest
{
    import urt.endian;
    import manager.base;
    import manager.collection;
    import protocol.zigbee : ZigbeeResult;
    import protocol.zigbee.aps;
    import protocol.zigbee.nwk.aps;

    static final class TestRadio : WpanInterface
    {
        enum type_name = "zigbee-nwk-test-radio";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TestRadio, id, flags); }

        ubyte[mac_max_frame][4] sent;
        size_t[4] sent_length;
        size_t sent_count;
        size_t delivered;

        void start(EUI64 eui)
        {
            adopt_extended_address(eui);
            set_state(State.running);
        }

        void receive(const(ubyte)[] frame, ubyte lqi = 200)
        {
            StackPacket p;
            ref hdr = p.init!WpanFrame(frame);
            assert(hdr.parse(frame) != 0);
            hdr.lqi = lqi;
            fire_subscribers(&p.packet);
        }

        ubyte[] last(size_t back = 0)
            => sent[(sent_count - 1 - back) % $][0 .. sent_length[(sent_count - 1 - back) % $]];

        bool deliver(TestRadio to)
        {
            if (delivered == sent_count)
                return false;
            assert(sent_count - delivered <= sent.length);
            ubyte[mac_max_frame] frame = sent[delivered % $];
            size_t length = sent_length[delivered++ % $];
            to.receive(frame[0 .. length]);
            return true;
        }

        override CompletionStatus startup() => CompletionStatus.complete;
        override int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null)
        {
            const(ubyte)[] data = cast(const(ubyte)[])packet.data;
            sent[sent_count % $][0 .. data.length] = data[];
            sent_length[sent_count % $] = data.length;
            ++sent_count;
            packet_free(packet);
            if (callback)
                callback(1, MessageState.complete);
            return 1;
        }
    }

    static struct Harness
    {
    nothrow @nogc:
        APSFrame aps;
        EUI64 src_eui;
        ubyte[32] payload;
        size_t payload_length;
        size_t received;
        MessageState[2] tx_states;
        size_t tx_events;
        ubyte tx_tag;
        NwkState state;
        EUI64 child_eui;
        ushort child_address;
        ubyte child_capability;
        bool child_joined;
        ubyte child_events;

        void child(ushort address, EUI64 eui, ubyte capability, bool joined)
        {
            child_address = address;
            child_eui = eui;
            child_capability = capability;
            child_joined = joined;
            ++child_events;
        }

        void receive(ref const APSFrame aps, const(ubyte)[] payload, EUI64 src_eui)
        {
            this.aps = aps;
            this.src_eui = src_eui;
            this.payload[0 .. payload.length] = payload[];
            payload_length = payload.length;
            ++received;
        }

        void sent(ubyte tag, MessageState state, ubyte)
        {
            tx_tag = tag;
            tx_states[tx_events++ % $] = state;
        }

        void state_changed(NwkState state)
        {
            this.state = state;
        }
    }

    enum ushort pan = 0x1A62;
    enum ushort assigned = 0x4E21;
    static immutable ubyte[16] network_key = [0x01, 0x03, 0x05, 0x07, 0x09, 0x0B, 0x0D, 0x0F, 0x00, 0x02, 0x04, 0x06, 0x08, 0x0A, 0x0C, 0x0D];
    enum ubyte key_sequence = 4;
    static immutable EUI64 parent_eui = EUI64(0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11);

    // a frame as the parent, which is also the trust center, would put it on the air
    static size_t parent_frame(ubyte[] buffer, ushort mac_dst, ref const NwkHeader hdr, const(ubyte)[] payload, uint counter, ushort mac_src = 0x0000)
    {
        size_t mac = format_mac_data_header(buffer, cast(ubyte)counter, pan, mac_dst, mac_src, false);
        ubyte[] nwk = buffer[mac .. $];
        size_t header = hdr.format(nwk);
        if (!hdr.security)
        {
            nwk[header .. header + payload.length] = payload[];
            return mac + header + payload.length;
        }
        AuxHeader aux;
        aux.control = 0x28;
        aux.frame_counter = counter;
        aux.source = parent_eui.b;
        aux.key_seq = key_sequence;
        size_t security = aux.format(nwk[header .. $]);
        nwk[header + security .. header + security + payload.length] = payload[];
        return mac + secure_frame(network_key, nwk[0 .. header + security + payload.length + mic_length], header, header + security, payload.length, aux);
    }

    // decrypts a frame the layer sent, in place
    static const(ubyte)[] open_frame(ubyte[] frame, out NwkHeader hdr)
    {
        ubyte[] nwk = frame[mac_data_header .. $];
        size_t header = hdr.parse(nwk);
        assert(header != 0 && hdr.security);
        AuxHeader aux;
        size_t security = aux.parse(nwk[header .. $]);
        assert(security != 0 && aux.key_seq == key_sequence);
        ptrdiff_t length = unsecure_frame(network_key, nwk, header, header + security, aux);
        assert(length >= 0);
        return nwk[header + security .. header + security + length];
    }

    // the network key as the trust center sends it: without network security, under the key-transport key of the well-known link key
    static size_t transport_key(ubyte[] command, EUI64 self)
    {
        command[0] = 0x21;
        command[1] = 0x10;
        AuxHeader transport;
        transport.control = 0x20 | (SecurityKeyId.key_transport << 3);
        transport.frame_counter = 1;
        transport.source = parent_eui.b;
        assert(transport.format(command[2 .. $]) == 13);
        command[15] = 0x05;
        command[16] = 0x01;
        command[17 .. 33] = network_key;
        command[33] = key_sequence;
        command[34 .. 42] = self.b;
        command[42 .. 50] = parent_eui.b;
        ubyte[16] key = derive_key(default_link_key, SecurityKeyId.key_transport);
        return secure_frame(key, command[0 .. 54], 2, 15, 35, transport);
    }

    TestRadio radio = Collection!TestRadio().alloc("zigbee-nwk-test-radio");
    Collection!TestRadio().add(radio);
    radio.start(EUI64(0x00, 0x12, 0x4B, 0x00, 0x01, 0x02, 0x03, 0x04));

    Harness h;
    ApsLayer aps;
    aps.start(radio, EUI64(), wpan_broadcast_pan, NwkRole.end_device, &h.receive, &h.sent, &h.state_changed, null);
    EUI64 self = aps.nwk.eui;
    assert(self == EUI64(0x04, 0x03, 0x02, 0x01, 0x00, 0x4B, 0x12, 0x00));

    // the scan asks for beacons with the radio on the broadcast PAN
    assert(aps.nwk.state == NwkState.scanning && radio.pan_id == wpan_broadcast_pan);
    assert(radio.sent_count == 1 && radio.last.length == 8 && radio.last[7] == MacCommand.beacon_request);

    ubyte[mac_max_frame] frame = void;
    static immutable ubyte[19] beacon = [0xFF, 0xCF, 0x00, 0x00, 0x00, 0x22, 0x84, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 0xFF, 0xFF, 0xFF, 0x00];
    static immutable ubyte[7] beacon_header = [0x00, 0x80, 0x01, 0x99, 0x99, 0x00, 0x00];
    frame[0 .. 7] = beacon_header;
    frame[7 .. 26] = beacon;
    frame[8] = 0x4F; // a louder network that is closed to joining
    radio.receive(frame[0 .. 26], 250);
    frame[3 .. 5] = pan.nativeToLittleEndian;
    frame[8] = 0xCF;
    radio.receive(frame[0 .. 26], 120);

    aps.nwk.on_deadline();
    assert(aps.nwk.state == NwkState.response_wait && radio.pan_id == pan && aps.nwk.parent == 0x0000);
    assert(radio.last.length == 19 && radio.last[17] == MacCommand.association_request && radio.last[9 .. 17] == self.b);

    aps.nwk.on_deadline();
    assert(aps.nwk.state == NwkState.polling);
    assert(radio.last.length == 16 && radio.last[15] == MacCommand.data_request);

    static immutable ubyte[3] response_header = [0x63, 0xCC, 0x02];
    frame[0 .. 3] = response_header;
    frame[3 .. 5] = pan.nativeToLittleEndian;
    frame[5 .. 13] = self.b;
    frame[13 .. 21] = parent_eui.b;
    frame[21] = MacCommand.association_response;
    frame[22 .. 24] = assigned.nativeToLittleEndian;
    frame[24] = 0x00;
    radio.receive(frame[0 .. 25]);
    assert(aps.nwk.state == NwkState.awaiting_key && h.state == NwkState.awaiting_key);
    assert(aps.nwk.address == assigned && radio.short_address == assigned);

    ubyte[80] command = void;
    assert(transport_key(command[], self) == 54);

    NwkHeader hdr;
    hdr.dst = assigned;
    hdr.radius = 30;
    hdr.sequence = 1;
    size_t length = parent_frame(frame[], assigned, hdr, command[0 .. 54], 1);
    frame[length - 1] ^= 1;
    radio.receive(frame[0 .. length]);
    assert(aps.nwk.state == NwkState.awaiting_key);
    frame[length - 1] ^= 1;
    size_t before = radio.sent_count;
    radio.receive(frame[0 .. length]);
    assert(aps.nwk.state == NwkState.up && h.state == NwkState.up);

    // coming up sends the end device timeout request to the parent and announces the device
    assert(radio.sent_count == before + 2);
    NwkHeader sent;
    const(ubyte)[] content = open_frame(radio.last(1), sent);
    assert(sent.type == NwkFrameType.command && sent.dst == 0x0000 && sent.src == assigned && sent.radius == 1);
    assert(sent.has_src_eui && sent.src_eui == self && content.length == 3 && content[0] == NwkCommand.end_device_timeout_request);
    content = open_frame(radio.last, sent);
    assert(sent.type == NwkFrameType.data && sent.dst == nwk_broadcast_rx_on && sent.src == assigned);
    APSFrame parsed;
    assert(parse_aps_frame(content, parsed) == 8);
    assert(parsed.delivery_mode == APSDeliveryMode.broadcast && parsed.cluster_id == 0x0013 && parsed.profile_id == 0);
    assert(content.length == 20 && content[9 .. 11] == assigned.nativeToLittleEndian && content[11 .. 19] == self.b);
    assert(content[19] == 0x8C && aps.nwk.capabilities == 0x8C);

    // a unicast is acknowledged end to end: in flight once the parent has it, complete on the APS ack
    APSFrame data;
    data.type = APSFrameType.data;
    data.dst = 0x0000;
    data.dst_endpoint = 1;
    data.src_endpoint = 2;
    data.cluster_id = 0x0006;
    data.profile_id = 0x0104;
    static immutable ubyte[3] body = [0x01, 0x02, 0x03];
    assert(aps.send(7, data, body[]) == ZigbeeResult.success);
    assert(h.tx_tag == 7 && h.tx_events == 1 && h.tx_states[0] == MessageState.in_flight);
    assert(radio.last[0] == 0x61 && radio.last[5 .. 7] == ushort(0x0000).nativeToLittleEndian);
    content = open_frame(radio.last, sent);
    assert(sent.dst == 0x0000 && sent.discover_route == NwkDiscoverRoute.enable);
    assert(parse_aps_frame(content, parsed) == 8 && parsed.ack_request && content[8 .. $] == body);

    APSFrame ack;
    ack.type = APSFrameType.ack;
    ack.dst_endpoint = 2;
    ack.src_endpoint = 1;
    ack.cluster_id = 0x0006;
    ack.profile_id = 0x0104;
    ack.counter = parsed.counter;
    ubyte[16] aps_frame = void;
    assert(ack.format_aps_frame(aps_frame[]) == 8);
    hdr.security = true;
    hdr.sequence = 2;
    length = parent_frame(frame[], assigned, hdr, aps_frame[0 .. 8], 5);
    radio.receive(frame[0 .. length]);
    assert(h.tx_events == 2 && h.tx_states[1] == MessageState.complete);

    // incoming data is delivered once and acknowledged; a replayed frame is refused by its frame counter
    data.ack_request = true;
    data.counter = 0x55;
    assert(data.format_aps_frame(aps_frame[]) == 8);
    aps_frame[8 .. 11] = body;
    hdr.sequence = 3;
    hdr.set_src_eui(parent_eui);
    length = parent_frame(frame[], assigned, hdr, aps_frame[0 .. 11], 6);
    before = radio.sent_count;
    radio.receive(frame[0 .. length], 180);
    assert(h.received == 1 && h.payload[0 .. h.payload_length] == body && h.src_eui == parent_eui);
    assert(h.aps.src == 0x0000 && h.aps.dst == assigned && h.aps.pan_id == pan && h.aps.cluster_id == 0x0006 && h.aps.last_hop_lqi == 180);
    assert(radio.sent_count == before + 1);
    content = open_frame(radio.last, sent);
    assert(parse_aps_frame(content, parsed) == 8 && parsed.type == APSFrameType.ack && parsed.counter == 0x55 && parsed.dst_endpoint == 2);
    radio.receive(frame[0 .. length]);
    assert(h.received == 1 && radio.sent_count == before + 1);

    // an APS retransmission is acknowledged again but not delivered twice
    length = parent_frame(frame[], assigned, hdr, aps_frame[0 .. 11], 7);
    radio.receive(frame[0 .. length]);
    assert(h.received == 1 && radio.sent_count == before + 2);

    // a ZDO request is ours to answer; a broadcast heard twice is taken once
    APSFrame zdo;
    zdo.type = APSFrameType.data;
    zdo.delivery_mode = APSDeliveryMode.broadcast;
    zdo.cluster_id = 0x0000;
    assert(zdo.format_aps_frame(aps_frame[]) == 8);
    NwkHeader broadcast;
    broadcast.security = true;
    broadcast.dst = nwk_broadcast_rx_on;
    broadcast.src = 0x1111;
    broadcast.radius = 29;
    broadcast.sequence = 9;
    length = parent_frame(frame[], wpan_broadcast_short, broadcast, aps_frame[0 .. 11], 8);
    radio.receive(frame[0 .. length]);
    assert(h.received == 2 && h.aps.src == 0x1111 && h.aps.dst == nwk_broadcast_rx_on && (h.aps.flags & APSFlags.zdo_response_required));
    length = parent_frame(frame[], wpan_broadcast_short, broadcast, aps_frame[0 .. 11], 9);
    radio.receive(frame[0 .. length]);
    assert(h.received == 2);
    broadcast.dst = nwk_broadcast_routers;
    broadcast.sequence = 10;
    length = parent_frame(frame[], wpan_broadcast_short, broadcast, aps_frame[0 .. 11], 10);
    radio.receive(frame[0 .. length]);
    assert(h.received == 2);

    // once keyed, nothing is accepted without network security
    hdr.security = false;
    length = parent_frame(frame[], assigned, hdr, aps_frame[0 .. 11], 11);
    radio.receive(frame[0 .. length]);
    assert(h.received == 2);

    // a leave request from the parent ends the membership
    static immutable ubyte[2] leave = [NwkCommand.leave, 0x40];
    NwkHeader told;
    told.type = NwkFrameType.command;
    told.security = true;
    told.dst = assigned;
    told.radius = 1;
    told.sequence = 11;
    length = parent_frame(frame[], assigned, told, leave[], 12);
    radio.receive(frame[0 .. length]);
    assert(aps.nwk.state == NwkState.failed && h.state == NwkState.failed);

    aps.stop(false);
    assert(aps.nwk.state == NwkState.idle && radio.pan_id == wpan_broadcast_pan && radio.short_address == wpan_no_short_address);

    // a router asks for router capacity, and comes up reporting its links instead of asking its parent for a timeout
    Harness r;
    aps.start(radio, EUI64(), wpan_broadcast_pan, NwkRole.router, &r.receive, &r.sent, &r.state_changed, null);
    frame[0 .. 7] = beacon_header;
    frame[3 .. 5] = pan.nativeToLittleEndian;
    frame[7 .. 26] = beacon;
    radio.receive(frame[0 .. 26], 210);
    aps.nwk.on_deadline();
    assert(radio.last.length == 19 && radio.last[18] == 0x8E);
    aps.nwk.on_deadline();
    frame[0 .. 3] = response_header;
    frame[3 .. 5] = pan.nativeToLittleEndian;
    frame[5 .. 13] = self.b;
    frame[13 .. 21] = parent_eui.b;
    frame[21] = MacCommand.association_response;
    frame[22 .. 24] = assigned.nativeToLittleEndian;
    frame[24] = 0x00;
    radio.receive(frame[0 .. 25]);
    assert(transport_key(command[], self) == 54);
    hdr = NwkHeader();
    hdr.dst = assigned;
    hdr.radius = 30;
    hdr.sequence = 1;
    length = parent_frame(frame[], assigned, hdr, command[0 .. 54], 20);
    before = radio.sent_count;
    radio.receive(frame[0 .. length]);
    assert(aps.nwk.state == NwkState.up && aps.nwk.capabilities == 0x8E && radio.sent_count == before + 2);

    static immutable ubyte[2] everyone = [0xFF, 0xFF];
    static immutable ubyte[5] links = [NwkCommand.link_status, 0x61, 0x00, 0x00, 0x01];
    assert(radio.last(1)[0] == 0x41 && radio.last(1)[5 .. 7] == everyone);
    content = open_frame(radio.last(1), sent);
    assert(sent.type == NwkFrameType.command && sent.dst == nwk_broadcast_routers && sent.radius == 1 && content == links);
    assert(radio.last[0] == 0x41 && radio.last[5 .. 7] == everyone);
    content = open_frame(radio.last, sent);
    assert(sent.dst == nwk_broadcast_rx_on && content[19] == 0x8E);

    // a neighbour is reached directly
    APSFrame routed;
    routed.type = APSFrameType.data;
    routed.dst = 0x0000;
    routed.dst_endpoint = 1;
    routed.src_endpoint = 2;
    routed.cluster_id = 0x0006;
    routed.profile_id = 0x0104;
    assert(aps.send(9, routed, body[]) == ZigbeeResult.success);
    assert(radio.last[0] == 0x61 && radio.last[5 .. 7] == ushort(0x0000).nativeToLittleEndian);

    // anything else waits while a route is discovered, and leaves by the hop the reply came from
    routed.dst = 0x5000;
    before = radio.sent_count;
    assert(aps.send(10, routed, body[]) == ZigbeeResult.success);
    assert(radio.sent_count == before + 1 && radio.last[5 .. 7] == everyone);
    content = open_frame(radio.last, sent);
    assert(sent.type == NwkFrameType.command && sent.dst == nwk_broadcast_routers && content.length == 6);
    assert(content[0] == NwkCommand.route_request && content[3 .. 5] == ushort(0x5000).nativeToLittleEndian && content[5] == 0);
    ubyte request_id = content[2];

    NwkHeader link;
    link.type = NwkFrameType.command;
    link.security = true;
    link.dst = nwk_broadcast_routers;
    link.src = 0x2222;
    link.radius = 1;
    link.sequence = 40;
    static immutable ubyte[5] hears_us = [NwkCommand.link_status, 0x61, 0x21, 0x4E, 0x12];
    length = parent_frame(frame[], wpan_broadcast_short, link, hears_us[], 21, 0x2222);
    before = radio.sent_count;
    radio.receive(frame[0 .. length], 150);
    assert(radio.sent_count == before);

    ubyte[8] reply = [NwkCommand.route_reply, 0, request_id, 0x21, 0x4E, 0x00, 0x50, 0x01];
    NwkHeader answer;
    answer.type = NwkFrameType.command;
    answer.security = true;
    answer.dst = assigned;
    answer.src = 0x2222;
    answer.radius = 30;
    answer.sequence = 41;
    length = parent_frame(frame[], assigned, answer, reply[], 22, 0x2222);
    radio.receive(frame[0 .. length], 150);
    assert(radio.sent_count == before + 1 && radio.last[0] == 0x61 && radio.last[5 .. 7] == ushort(0x2222).nativeToLittleEndian);
    content = open_frame(radio.last, sent);
    assert(sent.type == NwkFrameType.data && sent.dst == 0x5000 && sent.src == assigned && content[8 .. $] == body);
    assert(r.tx_tag == 10 && r.tx_states[(r.tx_events - 1) % $] == MessageState.in_flight);

    // another device's frame is carried a hop onward under our own security, until its radius runs out
    NwkHeader passing;
    passing.security = true;
    passing.discover_route = NwkDiscoverRoute.enable;
    passing.dst = 0x5000;
    passing.src = 0x0000;
    passing.radius = 5;
    passing.sequence = 50;
    length = parent_frame(frame[], assigned, passing, body[], 23);
    before = radio.sent_count;
    size_t delivered = r.received;
    radio.receive(frame[0 .. length]);
    assert(radio.sent_count == before + 1 && r.received == delivered);
    assert(radio.last[0] == 0x61 && radio.last[5 .. 7] == ushort(0x2222).nativeToLittleEndian);
    content = open_frame(radio.last, sent);
    assert(sent.dst == 0x5000 && sent.src == 0x0000 && sent.radius == 4 && sent.sequence == 50 && content == body);
    passing.radius = 1;
    passing.sequence = 51;
    length = parent_frame(frame[], assigned, passing, body[], 24);
    radio.receive(frame[0 .. length]);
    assert(radio.sent_count == before + 1);

    // a source route names the next relay itself
    static immutable ubyte[4] path = [0x00, 0x60, 0x21, 0x4E];
    passing.frame_control |= 0x0400;
    passing.relays = path[];
    passing.relay_index = 1;
    passing.dst = 0x7000;
    passing.radius = 5;
    passing.sequence = 52;
    length = parent_frame(frame[], assigned, passing, body[], 25);
    radio.receive(frame[0 .. length]);
    assert(radio.sent_count == before + 2 && radio.last[5 .. 7] == ushort(0x6000).nativeToLittleEndian);
    content = open_frame(radio.last, sent);
    assert(sent.dst == 0x7000 && sent.source_route && sent.relay_index == 0 && sent.relays == path && content == body);

    // a broadcast is delivered and, after its jitter, passed on once
    NwkHeader shout;
    shout.security = true;
    shout.dst = nwk_broadcast_rx_on;
    shout.src = 0x2222;
    shout.radius = 3;
    shout.sequence = 60;
    assert(zdo.format_aps_frame(aps_frame[]) == 8);
    length = parent_frame(frame[], wpan_broadcast_short, shout, aps_frame[0 .. 11], 26, 0x2222);
    before = radio.sent_count;
    radio.receive(frame[0 .. length]);
    assert(r.received == delivered + 1 && radio.sent_count == before);
    aps.nwk.release_held(getTime() + 1.seconds);
    assert(radio.sent_count == before + 1 && radio.last[0] == 0x41 && radio.last[5 .. 7] == everyone);
    content = open_frame(radio.last, sent);
    assert(sent.dst == nwk_broadcast_rx_on && sent.src == 0x2222 && sent.radius == 2 && sent.sequence == 60);
    aps.nwk.release_held(getTime() + 1.seconds);
    assert(radio.sent_count == before + 1);

    // a route request for us is answered to the hop it came from; one for another device is passed on with the cost so far
    NwkHeader seek;
    seek.type = NwkFrameType.command;
    seek.security = true;
    seek.dst = nwk_broadcast_routers;
    seek.src = 0x3333;
    seek.radius = 10;
    seek.sequence = 70;
    static immutable ubyte[6] for_us = [NwkCommand.route_request, 0, 5, 0x21, 0x4E, 0x02];
    length = parent_frame(frame[], wpan_broadcast_short, seek, for_us[], 27, 0x2222);
    before = radio.sent_count;
    radio.receive(frame[0 .. length], 150);
    assert(radio.sent_count == before + 1 && radio.last[5 .. 7] == ushort(0x2222).nativeToLittleEndian);
    content = open_frame(radio.last, sent);
    assert(sent.type == NwkFrameType.command && sent.dst == 0x2222 && content.length == 8 && content[0] == NwkCommand.route_reply);
    assert(content[2] == 5 && content[3 .. 5] == ushort(0x3333).nativeToLittleEndian && content[5 .. 7] == assigned.nativeToLittleEndian && content[7] == 3);

    static immutable ubyte[6] for_another = [NwkCommand.route_request, 0, 6, 0x00, 0x90, 0x02];
    seek.sequence = 71;
    length = parent_frame(frame[], wpan_broadcast_short, seek, for_another[], 28, 0x2222);
    radio.receive(frame[0 .. length], 150);
    assert(radio.sent_count == before + 1);
    aps.nwk.release_held(getTime() + 1.seconds);
    assert(radio.sent_count == before + 2 && radio.last[5 .. 7] == everyone);
    content = open_frame(radio.last, sent);
    assert(sent.src == 0x3333 && sent.radius == 9 && sent.sequence == 71 && content[0] == NwkCommand.route_request && content[5] == 5);

    // leaving is announced to every neighbour
    aps.stop(true);
    assert(radio.last[0] == 0x41 && radio.last[5 .. 7] == everyone);
    content = open_frame(radio.last, sent);
    assert(content.length == 2 && content[0] == NwkCommand.leave);
    assert(aps.nwk.state == NwkState.idle);

    // a coordinator forms a network, and an end device of our own joins it over the air
    TestRadio zc_radio = Collection!TestRadio().alloc("zigbee-nwk-test-coordinator");
    Collection!TestRadio().add(zc_radio);
    zc_radio.start(EUI64(0x00, 0x12, 0x4B, 0x00, 0x0A, 0x0B, 0x0C, 0x0D));
    static void exchange(TestRadio a, TestRadio b)
    {
        while (a.deliver(b) || b.deliver(a)) {}
    }

    Harness zc, zed;
    ApsLayer former, joiner;
    former.start(zc_radio, EUI64(), pan, NwkRole.coordinator, &zc.receive, &zc.sent, &zc.state_changed, &zc.child);
    assert(zc.state == NwkState.up && former.nwk.address == 0x0000 && former.nwk.pan_id == pan);
    assert(zc_radio.pan_id == pan && zc_radio.short_address == 0x0000 && former.nwk.extended_pan_id != EUI64());

    radio.sent_count = radio.delivered = 0;
    joiner.start(radio, former.nwk.extended_pan_id, wpan_broadcast_pan, NwkRole.end_device, &zed.receive, &zed.sent, &zed.state_changed, null);
    exchange(radio, zc_radio);
    assert(zc_radio.last.length == 26 && zc_radio.last[0] == 0x00 && zc_radio.last[3 .. 5] == pan.nativeToLittleEndian);
    joiner.nwk.on_deadline();
    exchange(radio, zc_radio);
    assert(zc.child_events == 0);

    // the response waits for the data request, and the key follows its acknowledgement
    joiner.nwk.on_deadline();
    exchange(radio, zc_radio);
    assert(zc.child_events == 1 && zc.child_joined && zc.child_eui == self && zc.child_capability == 0x8C);
    assert(zed.state == NwkState.up && joiner.nwk.address == zc.child_address && joiner.nwk.pan_id == pan && joiner.nwk.parent == 0x0000);
    assert(zc.received == 1 && zc.aps.cluster_id == 0x0013);

    data.dst = 0x0000;
    assert(joiner.send(3, data, body[]) == ZigbeeResult.success);
    exchange(radio, zc_radio);
    assert(zc.received == 2 && zc.aps.cluster_id == 0x0006 && zc.aps.src == zc.child_address && zc.payload[0 .. zc.payload_length] == body[]);

    data.dst = zc.child_address;
    assert(former.send(4, data, body[]) == ZigbeeResult.success);
    exchange(radio, zc_radio);
    assert(zed.received == 1 && zed.aps.src == 0x0000 && zed.payload[0 .. zed.payload_length] == body[]);

    joiner.stop(true);
    exchange(radio, zc_radio);
    assert(zc.child_events == 2 && !zc.child_joined && zc.child_eui == self);
    former.stop(false);
}
