module protocol.zigbee.nwk.layer;

version (zigbee_nwk):

import urt.crypto.random;
import urt.log;
import urt.mem : memzero;
import urt.rand;
import urt.time;

import manager;

import protocol.zigbee.iface : is_zigbee_broadcast;
import protocol.zigbee.nwk.aps;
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

// what a frame is waiting for; from backoff on, only until it is due
enum Wait : ubyte
{
    none,       // the slot is free
    building,
    turn,       // the radio
    air,        // the radio's result
    backoff,    // another try at the air
    jitter,     // a broadcast's retransmission delay
    route,      // a route to its destination
    poll,       // its sleepy destination's next data request
    ack,        // the APS acknowledgement
    self,       // the next turn of the loop, being addressed to us
}

// a frame from the time it is built or relayed until nobody needs it. data is the MAC frame as it goes on the air, but
// not yet secured: that is done on a copy when its turn comes, so it can be sent again
struct Frame
{
nothrow @nogc:
    uint due;
    Wait wait;
    TxKind kind;
    ubyte tag;          // whose frame it is, to the interface; or the node it admits. 0 is nobody's
    ubyte counter;      // the APS counter
    ubyte retries;
    bool acked;
    ushort order;
    ubyte length;
    ubyte security;     // where the auxiliary header goes, 0 if the frame is not secured
    ubyte[mac_max_frame] data;

    inout(ubyte)* nwk() inout pure
        => &data[mac_data_header];
    ushort dst() const pure
        => get16(nwk + NwkField.dst);
}

// a frame as it was received, in the clear
struct Received
{
nothrow @nogc:
    ubyte[] nwk;
    ubyte[] payload;
    size_t header;
    size_t route;       // where its source route starts, 0 if it has none
    Node* sender;       // the neighbour it came from, null if it was not secured
    ushort dst;
    ushort src;
    ubyte lqi;
    byte rssi;
}

// sets next to t if t is sooner; 0 is no time at all
void sooner(ref uint next, uint t) pure
{
    if (t && (!next || !reached(t, next)))
        next = t;
}

// true once for a time that has come
bool expire(ref uint at, uint now) pure
{
    if (!at || !reached(now, at))
        return false;
    at = 0;
    return true;
}

// one signature for every line, since each other set of argument types would instantiate the formatter again
void report(Severity severity, const(char)[] fmt, uint a, uint b = 0, uint c = 0)
{
    const(char)[] tag = "zigbee.nwk";
    write_logf_from(severity, tag, fmt, a, b, c);
}

// only the coordinator takes children; an end device and a router join by MAC association
struct NwkLayer
{
nothrow @nogc:

    // up to the NWK payload of a secured data frame, whose header carries no extended address
    enum size_t data_payload = mac_data_header + NwkField.end + AuxField.network_end;
    enum size_t max_payload = mac_max_frame - data_payload - mic_length;

    @disable this(this);

    NwkState state() const pure
        => _state;
    ushort pan_id() const pure
        => _state == NwkState.idle ? wpan_broadcast_pan : _pan_id;
    ushort address() const pure
        => _state == NwkState.idle ? wpan_no_short_address : _address;
    EUI64 eui() const pure
        => _eui;
    EUI64 extended_pan_id() const pure
        => _extended_pan_id;
    ubyte channel() const pure
        => _wpan ? _wpan.channel : 0;
    ubyte capabilities() const pure
        => MacCapability.mains_power | MacCapability.rx_on_when_idle | MacCapability.allocate_address |
           (_role ? MacCapability.full_function : 0) | (_role == NwkRole.coordinator ? MacCapability.alternate_coordinator : 0);

    version (unittest)
    size_t children() const pure
    {
        size_t count;
        foreach (ref n; _tables.nodes)
            count += n.child || n.admission;
        return count;
    }

    // pan names the network to join, or the one to form; a coordinator picks whatever is left unset
    void start(ApsLayer* aps, WpanInterface wpan, EUI64 pan, ushort pan_id, NwkRole role)
    {
        assert(_state == NwkState.idle);

        _aps = aps;
        _wpan = wpan;
        _role = role;
        _extended_pan_id = pan;
        _any_pan = pan == EUI64();
        _eui = reverse_eui(wpan.extended_address);
        _mac_sequence = cast(ubyte)rand();
        _sequence = cast(ubyte)rand();

        wpan.subscribe(&on_frame, PacketFilter(type: PacketType.wpan));
        if (role == NwkRole.coordinator)
            form(pan == EUI64.broadcast, pan_id);
        else
            scan();
        arm();
    }

    // radio is false when the radio is going down: nothing is sent, but what it holds of ours is taken back
    void stop(bool leave, bool radio = true)
    {
        if (_state == NwkState.idle)
            return;

        Frame* sending = _sending;
        _sending = null;
        if (sending && sending.wait == Wait.air)
            _wpan.abort(_tx_handle);
        if (radio)
        {
            if (leave && _state == NwkState.up)
            {
                // a leave of our own doing: no request, no rejoin, no children to remove
                static immutable ubyte[2] command = [NwkCommand.leave, 0x00];
                Frame* f = &_frames[0];
                f.wait = Wait.none;
                f = compose(command_control, nwk_broadcast_rx_on, 1, command[]);
                set_hop(f, _role ? wpan_broadcast_short : _parent);
                if (seal(f))
                    submit(f.length, null);
            }
            reset_radio();
        }
        _wpan.unsubscribe(&on_frame);
        _wpan = null;

        memzero(&_session, Session.sizeof);
        ++_sessions;
        arm();
        _state = NwkState.idle;
    }

    enum ushort data_control = NwkControl.version_ | NwkControl.security;
    enum ushort command_control = NwkControl.version_ | NwkControl.security | NwkControl.src_eui | NwkFrameType.command;

    // takes a slot and fills in the NWK frame; more is added by extending length before it is dispatched
    Frame* compose(uint control, ushort dst, ubyte radius, const(ubyte)[] payload, TxKind kind = TxKind.frame, ubyte tag = 0)
    {
        Frame* f = take(kind, tag);
        if (!f)
            return null;
        ubyte* p = f.nwk;
        put16(p + NwkField.control, control);
        put16(p + NwkField.dst, dst);
        put16(p + NwkField.src, _address);
        p[NwkField.radius] = radius;
        p[NwkField.sequence] = _sequence++;
        p += NwkField.end;
        if (control & NwkControl.src_eui)
            p = put(p, _eui.b.ptr, 8);
        size_t mic;
        if (control & NwkControl.security)
        {
            f.security = cast(ubyte)(p - f.data.ptr);
            p += AuxField.network_end;
            mic = mic_length;
        }
        if (p - f.data.ptr + payload.length + mic > mac_max_frame)
        {
            f.wait = Wait.none;
            return null;
        }
        f.length = cast(ubyte)(put(p, payload.ptr, payload.length) - f.data.ptr + mic);
        return f;
    }

    // sends a frame on its way, or has it wait for one
    void dispatch(Frame* f)
    {
        ushort dst = f.dst;
        if (!_role)
            return send(f, _parent);
        if (is_nwk_broadcast(dst))
            return send(f, wpan_broadcast_short);
        if (const(Node)* c = _tables.find(dst, true))
        {
            ubyte capability = c.child && f.kind != TxKind.key ? c.capability : c.offered;
            if (capability & MacCapability.rx_on_when_idle)
                return send(f, dst);
            return hold(f, Wait.poll, indirect_timeout);
        }

        ushort hop = _tables.next_hop(dst);
        if (hop == RoutingTables.none)
        {
            bool underway;
            foreach (ref other; _frames)
                underway |= other.wait == Wait.route && other.dst == dst;
            hold(f, Wait.route, route_discovery_time);
            if (!underway)
                discover(dst);
            return;
        }

        // a concentrator cannot answer until it has been told the way back
        const(RoutingTables.Route)* r = _tables.route(dst);
        if (f.kind == TxKind.frame && r && (r.flags & RouteFlags.record_required))
        {
            static immutable ubyte[2] record = [NwkCommand.route_record, 0];
            if (Frame* first = compose(command_control, dst, nwk_max_radius, record[]))
            {
                set_hop(first, hop);
                line_up(first);
            }
        }
        send(f, hop);
    }

    pragma(inline, false) void hold(Frame* f, Wait wait, uint time)
    {
        f.wait = wait;
        f.due = ticks() + time | 1;
        f.order = _tx_order++;
    }

    // readies a frame that has been out already to be dispatched again
    void renew(Frame* f)
    {
        f.nwk[NwkField.sequence] = _sequence++;
    }

    // whoever asked for the frame has lost interest
    void cancel(ubyte tag)
    {
        Frame* f = find(tag);
        if (!f)
            return;
        f.tag = 0;
        if (f.wait == Wait.building || f.wait == Wait.air)
            return; // whoever has it at the moment lets it go
        if (f is _sending)
            _sending = null;
        f.wait = Wait.none;
        next_turn();
    }

    void set_network_key(const(ubyte)* key, ubyte sequence)
    {
        NetworkKey* k = find_key(sequence);
        if (!k)
            k = &_keys[_keys[_active_key].valid ? _active_key ^ 1 : _active_key];
        put(k.key.ptr, key, 16);
        k.sequence = sequence;
        k.valid = true;

        if (_state != NwkState.awaiting_key)
            return;
        _active_key = cast(ubyte)(k - _keys.ptr);
        _deadline = 0;
        report(Severity.notice, "joined PAN {0,04x} as {1,04x} under parent {2,04x}", _pan_id, _address, _parent);

        if (_role)
        {
            // it has no entry of its own until it is heard from under the key
            Node* parent = _tables.node(_eui.b.ptr, _parent);
            parent.address = _parent;
            _tables.heard(*parent, _parent_lqi, 0);
        }
        else
            send_timeout_request();
        come_up();
    }

    void switch_key(ubyte sequence)
    {
        if (NetworkKey* k = find_key(sequence))
            _active_key = cast(ubyte)(k - _keys.ptr);
    }

    ref const(NetworkKey) network_key() const pure
        => _keys[_active_key];

    // a child is one, or is replaced by its new self, only once it has the key; until then what it was before stands
    void key_sent(ref Node n, bool delivered)
    {
        if (n.admission != Admission.keying)
            return;
        n.admission = Admission.none;
        if (!delivered)
            return;
        n.child = true;
        n.capability = n.offered;
        n.counted = false; // it counts afresh under the key
        _aps.child(n, true);
    }

    struct NetworkKey
    {
        ubyte[16] key;
        ubyte sequence;
        bool valid;
    }

package:

    enum mac_max_frame_retries = 3;
    enum mac_max_csma_backoffs = 4;
    enum parent_failure_limit = 5;
    enum scan_attempt_limit = 3;
    enum relay_frames = 8;

    // in milliseconds from here on
    enum uint scan_duration = 600;
    // macResponseWaitTime: 32 * aBaseSuperframeDuration symbols
    enum uint response_wait_time = 492;
    enum uint step_timeout = 2_000;
    enum uint key_timeout = 10_000;
    // long enough for a broadcast to die out, and for an APS sender to have given up
    enum uint duplicate_window = 9_000;
    // nwkcMaxBroadcastJitter
    enum uint broadcast_jitter = 64;
    // macTransactionPersistenceTime as Zigbee sets it
    enum uint indirect_timeout = 7_680;
    enum uint keepalive_interval = 300_000;
    // 32 minutes, as the end device timeout request enumerates it
    enum ubyte requested_timeout = 5;

    struct Recent
    {
        uint key;
        uint at;
    }

    // what a network leaves behind when it goes; all of it starts as zero
    struct Session
    {
        Frame* _sending;        // the frame in _air, whether the radio has it or it waits to try again
        int _tx_handle;
        uint _deadline;         // of the step of joining under way
        uint _poll_at;
        ushort _pan_id;
        ushort _address;
        ushort _parent;
        ushort _tx_order;
        ubyte _parent_lqi;      // of the best beacon while scanning
        ubyte _scan_attempts;
        ubyte _parent_failures;
        ubyte _no_ack;
        ubyte _busy;
        ubyte _active_key;
        ubyte _recent_next;
        bool _found;
        bool _keepalive_by_request;

        NetworkKey[2] _keys;
        ubyte[mac_max_frame] _air;
        Recent[32] _recent;
        RoutingTables _tables;
        Frame[relay_frames + 6] _frames;
    }
    static assert(__traits(isZeroInit, Session));

    WpanInterface _wpan;
    ApsLayer* _aps;
    uint _armed;                // when the timer is set to go off, 0 if it is not
    uint _frame_counter;
    EUI64 _eui;                 // both in on-air order
    EUI64 _extended_pan_id;
    NwkState _state;
    NwkRole _role;
    ubyte _mac_sequence;
    ubyte _sequence;
    ubyte _route_request_id;
    ubyte _sessions;            // tells a call out that comes back whether the frames are still those it left
    bool _any_pan;

    Session _session;
    alias _session this;

    void reset_radio()
    {
        _wpan.pan_id = wpan_broadcast_pan;
        _wpan.short_address = wpan_no_short_address;
    }

    pragma(inline, false) void enter(NwkState state, uint timeout)
    {
        _state = state;
        _deadline = ticks() + timeout | 1;
    }

    void come_up()
    {
        _state = NwkState.up;
        if (_role)
            send_link_status();
        _poll_at = ticks() + (_role ? link_status_period : keepalive_interval) | 1;
        _aps.state_changed(NwkState.up);
    }

    void fail(const(char)[] reason)
    {
        log_warning("zigbee.nwk", reason);
        _deadline = _poll_at = 0;
        _state = NwkState.failed;
        _aps.state_changed(NwkState.failed);
    }

    void arm()
    {
        // a unittest has no loop: it steps the deadlines by hand
        version (unittest)
            if (!g_app)
                return;
        uint next = _deadline;
        next.sooner(_poll_at);
        foreach (ref f; _frames)
        {
            if (f.wait >= Wait.backoff)
                next.sooner(f.due);
        }
        if (next == _armed)
            return;
        if (_armed)
            g_app.cancel(&on_timer);
        _armed = next;
        if (next)
        {
            int left = next - ticks();
            g_app.schedule(getTime() + msecs(left > 0 ? left : 0), &on_timer);
        }
    }

    void on_timer(MonoTime)
    {
        _armed = 0;
        uint now = ticks();
        if (_poll_at.expire(now))
            periodic(now);
        release(now);
        if (_deadline.expire(now))
            on_deadline();
        arm();
    }

    // moves on every frame whose wait is over
    void release(uint now)
    {
        foreach (ref f; _frames)
        {
            if (f.wait < Wait.backoff || !reached(now, f.due))
                continue;
            switch (f.wait)
            {
                case Wait.backoff:
                    transmit();
                    break;
                case Wait.jitter:
                    dispatch(&f);
                    break;
                case Wait.ack:
                    _aps.retry(&f);
                    break;
                case Wait.self:
                    _aps.loop_back(&f);
                    break;
                default:
                    lose(&f, NwkStatus.no_route_available);
                    break;
            }
        }
    }

    // sends on whatever waited for a route that is there now
    void release_routes()
    {
        foreach (ref f; _frames)
        {
            if (f.wait == Wait.route && _tables.next_hop(f.dst) != RoutingTables.none)
                dispatch(&f);
        }
    }

    // a sleepy child is given one frame each time it asks, and told whether to ask again
    void answer_poll(ushort address)
    {
        bool more;
        Frame* f = oldest(Wait.poll, address, more);
        if (!f)
            return;
        set_hop(f, address);
        if (more)
            f.data[0] |= MacControl.frame_pending;
        queue(f);
    }

    void on_deadline()
    {
        switch (_state)
        {
            case NwkState.scanning:
                if (_found)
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
                enter(NwkState.polling, step_timeout);
                poll(MacControl.poll_unnamed, TxKind.poll);
                break;
            case NwkState.polling:
                fail("the parent sent no association response");
                break;
            case NwkState.awaiting_key:
                fail("the trust center did not deliver the network key");
                break;
            default:
                break;
        }
    }

    void periodic(uint now)
    {
        _poll_at = now + (_role ? link_status_period + rand() % 1000 : keepalive_interval) | 1;
        if (_role)
        {
            _tables.age();
            send_link_status();
        }
        else if (_keepalive_by_request)
            send_timeout_request();
        else
            poll(MacControl.poll, TxKind.keepalive);
    }


    void form(bool any, ushort pan_id)
    {
        // TODO: keep the key and the key-transport counter across restarts
        ubyte[20] entropy = void;
        if (!crypto_random_bytes(entropy[]).succeeded)
            return fail("no cryptographic random source for the network key");

        if (_any_pan || any)
        {
            put32(&_extended_pan_id.b[0], rand());
            put32(&_extended_pan_id.b[4], rand() | 1);
        }
        _pan_id = pan_id != wpan_broadcast_pan ? pan_id : cast(ushort)(rand() % wpan_no_short_address);
        _wpan.pan_id = _pan_id;
        _wpan.short_address = 0x0000;

        set_network_key(entropy.ptr, 0);
        // nothing persists yet, so a random start keeps a restart from reusing a key-transport nonce
        _aps.become_trust_center(_eui, get32(&entropy[16]) & 0x7FFF_FFFF);
        report(Severity.notice, "formed PAN {0,04x} on channel {1}", _pan_id, _wpan.channel);
        come_up();
    }

    void scan()
    {
        reset_radio();
        _pan_id = wpan_broadcast_pan;
        _address = wpan_no_short_address;
        enter(NwkState.scanning, scan_duration);
        if (Frame* f = mac_frame(TxKind.beacon_request, MacControl.beacon_request, wpan_broadcast_short, 8))
        {
            f.data[7] = MacCommand.beacon_request;
            queue(f);
        }
    }

    void on_beacon(ref const WpanFrame mhr, const(ubyte)[] payload, ubyte lqi)
    {
        const(ubyte)* beacon = zigbee_beacon(payload);
        if (!beacon || mhr.src_mode != WpanAddressMode.short_ || !(get16(payload.ptr) & superframe_permit_join))
            return;
        if (!(beacon[BeaconField.capacity] & (_role ? beacon_router_capacity : beacon_end_device_capacity)))
            return;
        if (!_any_pan && !same(beacon + BeaconField.extended_pan_id, _extended_pan_id.b.ptr))
            return;
        if (_found && lqi <= _parent_lqi)
            return;
        _found = true;
        _parent_lqi = lqi;
        _pan_id = mhr.src_pan;
        _parent = cast(ushort)mhr.src.ul;
        put(_extended_pan_id.b.ptr, beacon + BeaconField.extended_pan_id, 8);
    }

    void associate()
    {
        _wpan.pan_id = _pan_id;
        report(Severity.info, "associating with {0,04x} in PAN {1,04x}", _parent, _pan_id);

        enter(NwkState.associating, step_timeout);
        if (Frame* f = mac_frame(TxKind.association, MacControl.association_request, _parent, 19))
        {
            put(put16(&f.data[7], wpan_broadcast_pan), _eui.b.ptr, 8);
            f.data[17] = MacCommand.association_request;
            f.data[18] = capabilities;
            queue(f);
        }
    }

    // asks the parent for what it holds for us, by our extended address until we have been given a short one
    void poll(MacControl control, TxKind kind)
    {
        Frame* f = mac_frame(kind, control, _parent, 0);
        if (!f)
            return;
        ubyte* p = &f.data[7];
        p = control == MacControl.poll ? put16(p, _address) : put(p, _eui.b.ptr, 8);
        *p = MacCommand.data_request;
        f.length = cast(ubyte)(p - f.data.ptr + 1);
        queue(f);
    }

    // response is the command from its identifier on
    void on_association_response(const(ubyte)* response)
    {
        ushort address = get16(response + 1);
        if (response[3] != 0)
            return fail(response[3] == 1 ? "association refused: the PAN is at capacity" : "association refused: access denied");
        if (is_nwk_broadcast(address))
            return fail("association gave no usable address");
        _address = address;
        _wpan.short_address = address;
        enter(NwkState.awaiting_key, key_timeout);
    }

    void send_beacon()
    {
        Frame* f = mac_frame(TxKind.beacon, MacControl.beacon, _address, 26);
        if (!f)
            return;
        // no superframe, slots or pending addresses; the PAN coordinator, association permitted; depth 0 with room for
        // routers and end devices
        static immutable ubyte[7] start = [0xFF, 0xCF, 0x00, 0x00, 0x00, zigbee_stack_profile_pro | (nwk_protocol_version << 4), 0x84];
        put32(put(put(&f.data[7], start.ptr, 7), _extended_pan_id.b.ptr, 8), 0x00FF_FFFF);
        queue(f);
    }

    // the association response waits for the device's data request, as an indirect transmission must. nothing vouches for
    // the request, so a device already known keeps its address and everything else until the key has reached it
    void admit(EUI64 device, ubyte capability)
    {
        if (device == EUI64() || device.is_zigbee_broadcast || device == _eui)
            return;
        // TODO: answer with "PAN at capacity" instead of leaving the device to time out
        Node* n = _tables.node(device.b.ptr, RoutingTables.none);
        if (!n || n.admission >= Admission.responding)
            return;
        if (!n.known)
        {
            ushort address;
            do
                address = cast(ushort)rand();
            while (address == 0 || address >= 0xFFF8 || _tables.taken(address));
            n.eui = device;
            n.address = address;
            n.life = 0;
        }
        n.offered = capability;
        n.admission = Admission.polling;
        n.unclaimed = admission_periods;
    }

    void on_mac_command(ref const WpanFrame mhr, const(ubyte)[] payload)
    {
        if (payload[0] == MacCommand.beacon_request)
        {
            if (mhr.dst_mode == WpanAddressMode.short_ && mhr.dst.ul == wpan_broadcast_short && (mhr.dst_pan == wpan_broadcast_pan || mhr.dst_pan == _pan_id))
                send_beacon();
            return;
        }
        if (!ours(mhr))
            return;
        bool extended = mhr.src_mode == WpanAddressMode.extended;
        EUI64 device = reverse_eui(mhr.src);
        if (payload[0] == MacCommand.association_request)
        {
            if (payload.length >= 2 && extended)
                admit(device, payload[1]);
        }
        else if (payload[0] == MacCommand.data_request)
        {
            if (!extended)
            {
                if (mhr.src_pan == _pan_id)
                    answer_poll(cast(ushort)mhr.src.ul);
                return;
            }
            Node* n = _tables.node(device.b.ptr, RoutingTables.none);
            if (!n || n.admission != Admission.polling)
                return;
            Frame* f = mac_frame(TxKind.association_response, MacControl.association_response, 0, 25, index(n));
            if (!f)
                return;
            n.admission = Admission.responding;
            ubyte* p = put(put(&f.data[5], device.b.ptr, 8), _eui.b.ptr, 8);
            *p = MacCommand.association_response;
            *put16(p + 1, n.address) = 0;
            queue(f);
        }
    }

    ubyte index(const(Node)* n) const pure
        => cast(ubyte)(n - _tables.nodes.ptr);


    Frame* find(ubyte tag)
    {
        foreach (ref f; _frames)
        {
            if (f.wait && f.kind == TxKind.frame && f.tag == tag)
                return &f;
        }
        return null;
    }

    // the one that has waited longest for this, for an address or for any, and whether there are others
    Frame* oldest(Wait wait, int dst, out bool more)
    {
        Frame* first;
        foreach (ref f; _frames)
        {
            if (f.wait != wait || (dst >= 0 && f.dst != dst))
                continue;
            more = first !is null;
            if (!first || cast(short)(f.order - first.order) < 0)
                first = &f;
        }
        return first;
    }

    // traffic we only carry cannot take every slot from our own
    Frame* take(TxKind kind, ubyte tag)
    {
        foreach (ref f; _frames[0 .. kind == TxKind.relay ? relay_frames : $])
        {
            if (f.wait)
                continue;
            memzero(&f, Frame.data.offsetof);
            f.wait = Wait.building;
            f.kind = kind;
            f.tag = tag;
            return &f;
        }
        return null;
    }

    Frame* mac_frame(TxKind kind, MacControl control, ushort dst, ubyte length, ubyte tag = 0)
    {
        Frame* f = take(kind, tag);
        if (f)
        {
            f.length = length;
            set_mac_header(f, control, dst);
        }
        return f;
    }

    void set_mac_header(Frame* f, MacControl control, ushort dst)
    {
        put16(&f.data[0], control);
        f.data[2] = _mac_sequence++;
        put16(put16(&f.data[3], _pan_id), dst);
    }

    void set_hop(Frame* f, ushort hop)
    {
        set_mac_header(f, hop == wpan_broadcast_short ? MacControl.broadcast : MacControl.data, hop);
        put16(&f.data[7], _address);
    }

    void send(Frame* f, ushort hop)
    {
        set_hop(f, hop);
        queue(f);
    }

    void line_up(Frame* f)
    {
        f.wait = Wait.turn;
        f.order = _tx_order++;
    }

    void queue(Frame* f)
    {
        line_up(f);
        next_turn();
    }

    void next_turn()
    {
        while (!_sending)
        {
            bool more;
            Frame* next = oldest(Wait.turn, -1, more);
            if (!next)
                return;
            if (!seal(next))
            {
                finish(next, false);
                continue;
            }
            _sending = next;
            _no_ack = _busy = 0;
            transmit();
        }
    }

    // network security is hop by hop: every frame leaves under our own counter, whoever originated it
    bool seal(const(Frame)* f)
    {
        put(_air.ptr, f.data.ptr, f.length);
        if (!f.security)
            return true;
        ref const NetworkKey key = _keys[_active_key];
        if (!key.valid || _frame_counter == uint.max)
            return false;
        ubyte* aux = &_air[f.security];
        aux[AuxField.control] = aux_network;
        put(put32(aux + AuxField.counter, _frame_counter++), _eui.b.ptr, 8);
        aux[AuxField.key_seq] = key.sequence;
        return crypt(key.key, _air[mac_data_header .. f.length], f.security - mac_data_header,
                     f.security + AuxField.network_end - mac_data_header, _eui.b.ptr, false);
    }

    int submit(size_t length, MessageCallback callback)
    {
        StackPacket p;
        const(ubyte)[] frame = _air[0 .. length];
        p.init!WpanFrame(frame).parse(frame);
        return _wpan.forward(&p.packet, callback);
    }

    void transmit()
    {
        _sending.wait = Wait.air;
        _tx_handle = 0;
        int handle = submit(_sending.length, &on_mac_result);
        // a synchronous completion may have moved on to the next frame, whose handle this is by now
        if (!_tx_handle)
            _tx_handle = handle;
    }

    void on_mac_result(int handle, MessageState result)
    {
        Frame* f = _sending;
        if (result <= MessageState.in_flight || !f || f.wait != Wait.air || (_tx_handle && handle != _tx_handle))
            return;

        bool delivered = result == MessageState.complete;
        bool no_ack = result == MessageState.delivery_failed;
        if (delivered)
            _parent_failures = 0;
        else if (no_ack ? ++_no_ack <= mac_max_frame_retries : ++_busy <= mac_max_csma_backoffs)
        {
            hold(f, Wait.backoff, 1 + rand() % 8);
            return arm();
        }
        _sending = null;
        if (no_ack && _role && f.kind <= TxKind.relay)
        {
            _tables.link_failed(get16(&f.data[5]));
            lose(f, NwkStatus.non_tree_link_failure);
        }
        else
        {
            _parent_failures += no_ack && !_role;
            finish(f, delivered);
        }
        next_turn();

        if (_state == NwkState.up && _parent_failures >= parent_failure_limit)
            fail("the parent has stopped acknowledging; the network is lost");
        arm();
    }

    // the originator of a frame we carried for it is told that it got no further
    void lose(Frame* f, NwkStatus status)
    {
        if (f.kind != TxKind.relay || (f.nwk[NwkField.control] & 3) || is_nwk_broadcast(f.dst))
            return finish(f, false);
        ubyte[4] command = void;
        put32(command.ptr, NwkCommand.network_status | (status << 8) | (f.dst << 16));
        f.wait = Wait.none;
        send_command(get16(f.nwk + NwkField.src), nwk_max_radius, command[]);
    }

    void finish(Frame* f, bool delivered)
    {
        if (f.kind == TxKind.frame && f.tag)
            return _aps.sent(f, delivered);
        f.wait = Wait.none;

        Node* n = &_tables.nodes[f.tag];
        switch (f.kind)
        {
            case TxKind.association_response:
                if (n.admission != Admission.responding)
                    break;
                n.admission = delivered ? Admission.keying : Admission.none;
                if (delivered)
                    _aps.send_network_key(*n, index(n));
                break;
            case TxKind.key:
                key_sent(*n, delivered);
                break;
            case TxKind.association:
                if (_state != NwkState.associating)
                    break;
                if (!delivered)
                    return fail("the parent did not acknowledge the association request");
                enter(NwkState.response_wait, response_wait_time);
                break;
            case TxKind.poll:
                if (_state == NwkState.polling && !delivered)
                    fail("the parent did not acknowledge the association poll");
                break;
            default:
                break;
        }
    }


    void send_command(ushort dst, ubyte radius, const(ubyte)[] command)
    {
        if (Frame* f = compose(command_control, dst, radius, command))
            dispatch(f);
    }

    void discover(ushort dst)
    {
        ubyte id = _route_request_id++;
        _tables.add_discovery(_address, id, dst, _address, 0, ticks());
        ubyte[6] request = void;
        put32(request.ptr, NwkCommand.route_request | (id << 16) | (dst << 24));
        put16(&request[4], dst >> 8);
        send_command(nwk_broadcast_routers, nwk_max_radius, request[]);
    }

    void send_link_status()
    {
        ubyte[2 + RoutingTables.nodes.length * 3] command = void;
        send_command(nwk_broadcast_routers, 1, command[0 .. _tables.format_link_status(command[])]);
    }

    void send_timeout_request()
    {
        static immutable ubyte[3] command = [NwkCommand.end_device_timeout_request, requested_timeout, 0x00];
        send_command(_parent, 1, command[]);
    }

    // a frame of someone else's to pass on, one hop shorter of life; null when it has none left
    Frame* copy(ref const Received r)
    {
        if (r.nwk[NwkField.radius] <= 1)
            return null;
        Frame* f = take(TxKind.relay, 0);
        if (!f)
            return null;
        ubyte* end = put(f.nwk, r.nwk.ptr, r.nwk.length);
        f.security = cast(ubyte)(mac_data_header + r.header);
        --f.nwk[NwkField.radius];

        // each relay of a route record signs the path
        if ((r.nwk[0] & 3) == NwkFrameType.command && r.payload.length >= 2 && r.payload[0] == NwkCommand.route_record)
        {
            if (end - f.data.ptr + 2 > mac_max_frame)
            {
                f.wait = Wait.none;
                return null;
            }
            ++f.data[f.security + AuxField.network_end + 1];
            end = put16(end - mic_length, _address) + mic_length;
        }
        f.length = cast(ubyte)(end - f.data.ptr);
        return f;
    }

    void repeat(ref const Received r)
    {
        if (Frame* f = copy(r))
            hold(f, Wait.jitter, rand() % broadcast_jitter);
    }

    void relay(ref Received r)
    {
        ushort hop = r.dst;
        if (r.route)
        {
            // the relays are listed from the destination's end, and the index counts down to it
            ubyte* route = &r.nwk[r.route];
            uint at = route[1];
            if (at >= route[0] || get16(route + 2 + at * 2) != _address)
                return;
            if (at != 0)
            {
                --route[1];
                hop = get16(route + at * 2);
            }
            if (is_nwk_broadcast(hop) || hop == _address)
                return;
        }
        Frame* f = copy(r);
        if (!f)
            return;
        if (r.route)
            send(f, hop);
        else
            dispatch(f);
    }

    // false for a repeat of something heard lately
    bool fresh(uint key)
    {
        uint now = ticks();
        foreach (ref r; _recent)
        {
            if (r.key == key && now - r.at < duplicate_window)
                return false;
        }
        _recent[_recent_next++ % $] = Recent(key, now);
        return true;
    }


    void on_frame(const(Packet)* p, BaseInterface, PacketDirection, void*)
    {
        const(ubyte)[] frame = cast(const(ubyte)[])p.data;
        WpanFrame mhr;
        size_t offset = mhr.parse(frame);
        // Zigbee never secures at the MAC
        if (offset == 0 || (mhr.frame_control & 0x0008) || frame.length > mac_max_frame)
            return;
        const(ubyte)[] payload = frame[offset .. $];
        ref const info = p.hdr!WpanFrame;

        if (mhr.frame_type == WpanFrameType.data)
            on_mac_data(mhr, payload, info.lqi, info.rssi);
        else if (mhr.frame_type == WpanFrameType.beacon)
        {
            if (_state == NwkState.scanning)
                on_beacon(mhr, payload, info.lqi);
        }
        else if (mhr.frame_type == WpanFrameType.command && payload.length)
        {
            if (_state == NwkState.up && _role == NwkRole.coordinator)
                on_mac_command(mhr, payload);
            else if (_state >= NwkState.associating && _state <= NwkState.polling && payload.length >= 4 && payload[0] == MacCommand.association_response &&
                     mhr.dst_mode == WpanAddressMode.extended && ours(mhr))
                on_association_response(payload.ptr);
        }
        arm();
    }

    bool ours(ref const WpanFrame mhr) const pure
        => mhr.dst_pan == _pan_id && (mhr.dst_mode == WpanAddressMode.extended ? mhr.dst == reverse_eui(_eui)
                                                                               : mhr.dst_mode == WpanAddressMode.short_ && mhr.dst.ul == _address);

    void on_mac_data(ref const WpanFrame mhr, const(ubyte)[] payload, ubyte lqi, byte rssi)
    {
        if (_state != NwkState.awaiting_key && _state != NwkState.up)
            return;
        if (mhr.dst_pan != _pan_id || mhr.dst_mode != WpanAddressMode.short_ || mhr.src_mode != WpanAddressMode.short_)
            return;
        ushort hop = cast(ushort)mhr.dst.ul, from = cast(ushort)mhr.src.ul;
        if ((hop != _address && hop != wpan_broadcast_short) || is_nwk_broadcast(from) || from == _address || (!_role && from != _parent))
            return;

        ubyte[mac_max_frame] buffer = void;
        put(buffer.ptr, payload.ptr, payload.length);
        Received r;
        r.nwk = buffer[0 .. payload.length];
        r.lqi = lqi;
        r.rssi = rssi;
        r.header = nwk_header(r.nwk, r.route);
        if (r.header == 0)
            return;
        // data or a command, of our protocol version
        uint control = get16(buffer.ptr);
        if ((control & 0x3E) != NwkControl.version_)
            return;
        r.dst = get16(&buffer[NwkField.dst]);
        r.src = get16(&buffer[NwkField.src]);
        if (r.src == _address || is_nwk_broadcast(r.src))
            return;
        bool broadcast = r.dst == nwk_broadcast_all || r.dst == nwk_broadcast_rx_on || (_role && r.dst == nwk_broadcast_routers);
        if (!broadcast && (is_nwk_broadcast(r.dst) || (r.dst != _address && !_role)))
            return;

        r.payload = r.nwk[r.header .. $];
        if (control & NwkControl.security)
        {
            if (!open(r, from))
                return;
        }
        else if (_state == NwkState.up)
            return; // only the network key itself travels without network security

        if (!broadcast && r.dst != _address)
        {
            if (r.sender && hop == _address)
                relay(r);
            return;
        }

        bool command = (control & 3) == NwkFrameType.command;
        // a route request is told apart by its discovery, not by the broadcast it rode in on
        if (broadcast && !(command && r.sender && r.payload.length && r.payload[0] == NwkCommand.route_request))
        {
            if (!fresh((1 << 24) | (r.src << 8) | buffer[NwkField.sequence]))
                return;
            if (_role && r.sender && !r.route)
                repeat(r);
        }

        if (r.route)
        {
            RoutingTables.Route* back = _tables.route(r.src);
            if (back && !(back.flags & RouteFlags.no_record_table))
                back.flags &= ~RouteFlags.record_required;
        }

        if (!command)
            _aps.receive(r);
        else if (r.sender)
            on_command(r);
    }

    // checks and removes the network security of a frame from a neighbour
    bool open(ref Received r, ushort from)
    {
        if (r.payload.length < AuxField.network_end + mic_length)
            return false;
        ubyte* aux = r.payload.ptr;
        if ((*aux & ~7) != aux_network)
            return false;
        ubyte key_seq = aux[AuxField.key_seq];
        uint counter = get32(aux + AuxField.counter);
        NetworkKey* key = find_key(key_seq);
        Node* n = _tables.node(aux + AuxField.source, from);
        if (!key || !n)
            return false;
        // each key counts afresh, and a source that has moved to a newer key is not heard under the old one
        if (n.counted && (key_seq == n.key_seq ? counter <= n.counter : cast(byte)(key_seq - n.key_seq) < 0))
            return false;
        if (!crypt(key.key, r.nwk, r.header, r.header + AuxField.network_end, aux + AuxField.source, true))
            return false;

        put(n.eui.b.ptr, aux + AuxField.source, 8);
        n.counter = counter;
        n.key_seq = key_seq;
        n.counted = true;
        if (!n.child && !n.admission)
            n.address = from;
        if (cast(byte)(key_seq - _keys[_active_key].sequence) > 0)
            switch_key(key_seq);
        r.sender = n;
        r.payload = r.payload[AuxField.network_end .. $ - mic_length];
        return true;
    }

    void on_command(ref Received r)
    {
        ubyte[] payload = r.payload;
        // the shortest of each that can be read, by identifier
        static immutable ubyte[14] shortest = [0xFF, 6, 8, 4, 2, 0xFF, 1, 1, 2, 1, 1, 1, 3, 1];
        if (!payload.length || payload[0] >= shortest.length || payload.length < shortest[payload[0]])
            return;
        ref Node sender = *r.sender;
        switch (payload[0])
        {
            case NwkCommand.leave:
                // a request tells us to go; otherwise the sender announces its own leaving
                if (payload[1] & 0x40)
                {
                    if (_role != NwkRole.coordinator && r.dst == _address && (r.src == _parent || r.src == 0x0000))
                        fail("told to leave the network");
                }
                else if (!_role && r.src == _parent)
                    fail("the parent left the network");
                else if (Node* n = _tables.find(r.src, true))
                {
                    // only the child itself can say so, and not while a frame of its admission still refers to its place
                    if (n !is r.sender || n.admission >= Admission.responding)
                        break;
                    Node gone = *n;
                    memzero(n, Node.sizeof);
                    _aps.child(gone, false);
                }
                break;

            case NwkCommand.end_device_timeout_request:
                // any timeout is accepted, since children are never aged out; a data poll keeps the child alive
                static immutable ubyte[3] response = [NwkCommand.end_device_timeout_response, 0x00, 0x01];
                if (_tables.find(r.src, true))
                    send_command(r.src, 1, response[]);
                break;

            case NwkCommand.route_request:
                if (!_role)
                    break;
                // a parent answers for its end devices
                ushort wanted = get16(&payload[3]);
                ushort responder = _tables.find(wanted, true) ? wanted : _address;
                RequestAction action = _tables.on_route_request(responder, r.src, sender, r.lqi, payload, ticks());
                if (action == RequestAction.relay)
                    repeat(r);
                else if (action == RequestAction.reply)
                {
                    ubyte[8] reply = void;
                    put32(reply.ptr, NwkCommand.route_reply | (payload[2] << 16) | (r.src << 24));
                    reply[4] = r.src >> 8;
                    *put16(&reply[5], responder) = RoutingTables.path_cost(sender, r.lqi, 0);
                    send_reply(sender.address, nwk_max_radius, reply[]);
                }
                release_routes();
                break;

            case NwkCommand.route_reply:
                ushort forward_to;
                if (!_role || r.dst != _address || !_tables.on_route_reply(_address, sender, r.lqi, payload, ticks(), forward_to))
                    break;
                ubyte radius = r.nwk[NwkField.radius];
                if (forward_to != RoutingTables.none)
                    send_reply(forward_to, radius > 1 ? cast(ubyte)(radius - 1) : 1, payload);
                release_routes();
                break;

            case NwkCommand.link_status:
                if (!_role || sender.address != r.src)
                    break;
                _tables.on_link_status(_address, sender, r.lqi, payload);
                release_routes();
                break;

            case NwkCommand.network_status:
                ushort subject = get16(&payload[2]);
                if (payload[1] == NwkStatus.address_conflict && subject == _address && _role != NwkRole.coordinator)
                    fail("our network address is in conflict");
                else if (_role && r.dst == _address && payload[1] != NwkStatus.address_conflict)
                    _tables.drop(subject, false);
                else
                    report(Severity.debug_, "network status {0,02x} for {1,04x} from {2,04x}", payload[1], subject, r.src);
                break;

            case NwkCommand.end_device_timeout_response:
                if (payload[1] != 0)
                    report(Severity.warning, "the parent refused the end device timeout: status {0}", payload[1]);
                else
                    _keepalive_by_request = (payload[2] & 0x03) == 0x02;
                break;

            case NwkCommand.rejoin_response, NwkCommand.network_update, NwkCommand.network_report, NwkCommand.link_power_delta:
                report(Severity.warning, "TODO: NWK command {0,02x} from {1,04x} is not handled", payload[0], r.src);
                break;

            default:
                break;
        }
    }

    // a route reply goes to the neighbour the request came from, whether or not it is known to be one
    void send_reply(ushort to, ubyte radius, const(ubyte)[] reply)
    {
        if (Frame* f = compose(command_control, to, radius, reply))
            send(f, to);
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
}


unittest
{
    // the frame counter is never reused: at its end the layer stops securing
    NwkLayer layer;
    layer._keys[0].valid = true;
    Frame* f = layer.compose(NwkLayer.command_control, 0x0000, 1, null);
    layer._frame_counter = uint.max - 1;
    assert(layer.seal(f));
    assert(layer._frame_counter == uint.max);
    assert(!layer.seal(f));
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
        size_t lost;
        bool lose_data;
        ushort lose_to = wpan_no_short_address;
        int handles;
        int held_handle;
        size_t aborted;
        bool defer;
        MessageCallback held;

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
            int handle = ++handles;
            if ((lose_data && (data[0] & 0x7) == 1) || data[5 .. 7] == lose_to.nativeToLittleEndian)
            {
                ++lost;
                packet_free(packet);
                if (callback)
                    callback(handle, MessageState.delivery_failed);
                return handle;
            }
            sent[sent_count % $][0 .. data.length] = data[];
            sent_length[sent_count % $] = data.length;
            ++sent_count;
            packet_free(packet);
            if (defer)
            {
                assert(!held);
                held = callback;
                held_handle = handle;
            }
            else if (callback)
                callback(handle, MessageState.complete);
            return handle;
        }
        override void abort(int handle, MessageState reason = MessageState.aborted)
        {
            assert(held && handle == held_handle);
            ++aborted;
            finish(reason);
        }
        void finish(MessageState state)
        {
            MessageCallback callback = held;
            held = null;
            callback(held_handle, state);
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
        ApsLayer* cancels;      // cancels each frame from the report that it was accepted
        ApsLayer* restarts;     // is started again from the call restart_on names
        WpanInterface restart_radio;
        char restart_on;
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
            called('r');
        }

        void sent(ubyte tag, MessageState state, ubyte)
        {
            tx_tag = tag;
            tx_states[tx_events++ % $] = state;
            if (cancels && state == MessageState.in_flight)
                cancels.cancel(tag);
            if (state == MessageState.in_flight)
                called('s');
        }

        void state_changed(NwkState state)
        {
            this.state = state;
            called('u');
        }

        void called(char from)
        {
            if (restart_on != from)
                return;
            restart_on = 0;
            restarts.stop(false);
            restarts.start(restart_radio, EUI64(), wpan_broadcast_pan, NwkRole.end_device, &receive, &sent, &state_changed, null);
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
        size_t mac = mac_data_header;
        buffer[0] = 0x41;
        buffer[1] = 0x88;
        buffer[2] = cast(ubyte)counter;
        buffer[3 .. 5] = pan.nativeToLittleEndian;
        buffer[5 .. 7] = mac_dst.nativeToLittleEndian;
        buffer[7 .. 9] = mac_src.nativeToLittleEndian;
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
        command[0] = 0x61;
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
        ubyte[16] key, link_key = default_link_key;
        derive_key(key, link_key, SecurityKeyId.key_transport);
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
    static immutable ubyte[5] to_everyone = [0xFF, 0xFF, 0xFF, 0xFF, MacCommand.beacon_request];
    assert(radio.sent_count == 1 && radio.last.length == 8 && radio.last[0] == 0x03 && radio.last[1] == 0x08 && radio.last[3 .. 8] == to_everyone);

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
    assert(aps.nwk.state == NwkState.response_wait && radio.pan_id == pan && aps.nwk._parent == 0x0000);
    static immutable ubyte[6] parent_from_nowhere = [0x62, 0x1A, 0x00, 0x00, 0xFF, 0xFF];
    assert(radio.last.length == 19 && radio.last[0] == 0x23 && radio.last[1] == 0xC8 && radio.last[3 .. 9] == parent_from_nowhere && radio.last[9 .. 17] == self.b);
    assert(radio.last[17] == MacCommand.association_request && radio.last[18] == 0x8C);

    aps.nwk.on_deadline();
    assert(aps.nwk.state == NwkState.polling);
    assert(radio.last.length == 16 && radio.last[0] == 0x63 && radio.last[1] == 0xC8 && radio.last[3 .. 7] == parent_from_nowhere[0 .. 4]);
    assert(radio.last[7 .. 15] == self.b && radio.last[15] == MacCommand.data_request);

    static immutable ubyte[3] response_header = [0x63, 0xCC, 0x02];
    frame[0 .. 3] = response_header;
    frame[3 .. 5] = pan.nativeToLittleEndian;
    frame[5 .. 13] = self.b;
    frame[13 .. 21] = parent_eui.b;
    frame[21] = MacCommand.association_response;
    frame[22 .. 24] = assigned.nativeToLittleEndian;
    frame[24] = 0x00;
    foreach (wrong; 0 .. 2)
    {
        size_t at = wrong ? 3 : 5; // the PAN, or the device
        frame[at] ^= 1;
        radio.receive(frame[0 .. 25]);
        assert(aps.nwk.state == NwkState.polling);
        frame[at] ^= 1;
    }
    radio.receive(frame[0 .. 25]);
    assert(aps.nwk.state == NwkState.awaiting_key);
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

    // coming up sends the end device timeout request to the parent and announces the device,
    // then acknowledges the key, secured with it
    assert(radio.sent_count == before + 3);
    NwkHeader sent;
    const(ubyte)[] content = open_frame(radio.last(2), sent);
    assert(sent.type == NwkFrameType.command && sent.dst == 0x0000 && sent.src == assigned && sent.radius == 1);
    assert(sent.has_src_eui && sent.src_eui == self && content.length == 3 && content[0] == NwkCommand.end_device_timeout_request);
    content = open_frame(radio.last(1), sent);
    assert(sent.type == NwkFrameType.data && sent.dst == nwk_broadcast_rx_on && sent.src == assigned);
    APSFrame parsed;
    assert(parse_aps_frame(content, parsed) == 8);
    assert(parsed.delivery_mode == APSDeliveryMode.broadcast && parsed.cluster_id == 0x0013 && parsed.profile_id == 0);
    assert(content.length == 20 && content[9 .. 11] == assigned.nativeToLittleEndian && content[11 .. 19] == self.b);
    assert(content[19] == 0x8C && aps.nwk.capabilities == 0x8C);
    content = open_frame(radio.last, sent);
    assert(sent.type == NwkFrameType.data && sent.dst == 0x0000 && content.length == 2);
    assert(parse_aps_frame(content, parsed) == 2 && parsed.type == APSFrameType.ack && parsed.counter == 0x10 && (parsed.flags & APSFlags.command_ack));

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

    // unanswered it goes out again, as a new network frame, until the retries run out; an acknowledgement it no longer needs is ignored
    h.tx_events = 0;
    assert(aps.send(8, data, body[]) == ZigbeeResult.success);
    content = open_frame(radio.last, sent);
    ubyte first_sequence = sent.sequence, first_counter = content[7];
    before = radio.sent_count;
    foreach (i; 0 .. ApsLayer.ack_retries)
    {
        aps.nwk.release(ticks() + 1000);
        assert(radio.sent_count == before + i);
        aps.nwk.release(ticks() + 2000);
        assert(radio.sent_count == before + i + 1);
        content = open_frame(radio.last, sent);
        assert(sent.sequence == cast(ubyte)(first_sequence + i + 1) && content[7] == first_counter && content[8 .. $] == body);
    }
    assert(h.tx_events == 1 && h.tx_states[0] == MessageState.in_flight);
    aps.nwk.release(ticks() + 2000);
    assert(h.tx_events == 2 && h.tx_tag == 8 && h.tx_states[1] == MessageState.delivery_failed && radio.sent_count == before + ApsLayer.ack_retries);

    // a cancelled frame is neither repeated nor reported
    assert(aps.send(8, data, body[]) == ZigbeeResult.success);
    aps.cancel(8);
    aps.nwk.release(ticks() + 2000);
    assert(h.tx_events == 3 && radio.sent_count == before + ApsLayer.ack_retries + 1);

    // one to ourselves comes back without the radio, once its sender has returned
    data.dst = assigned;
    data.dst_endpoint = 9;
    assert(aps.send(8, data, body[]) == ZigbeeResult.success && h.received == 0 && h.tx_events == 3);
    aps.nwk.release(ticks() + 2000);
    assert(h.received == 1 && h.aps.src == assigned && h.aps.dst == assigned && h.aps.dst_endpoint == 9 && h.payload[0 .. h.payload_length] == body && h.src_eui == self);
    assert(h.tx_events == 5 && h.tx_states[0] == MessageState.complete && radio.sent_count == before + ApsLayer.ack_retries + 1);
    // a sender that cancels it on hearing it was accepted is told no more, and it is not delivered
    h.cancels = &aps;
    h.tx_events = 0;
    assert(aps.send(8, data, body[]) == ZigbeeResult.success);
    aps.nwk.release(ticks() + 2000);
    assert(h.tx_events == 1 && h.received == 1);
    data.dst = 0x0000;
    data.dst_endpoint = 1;
    assert(aps.send(8, data, body[]) == ZigbeeResult.success && h.tx_events == 2);
    aps.nwk.release(ticks() + 2000);
    assert(h.tx_events == 2 && !aps.nwk.find(8));
    h.cancels = null;
    h.received = 0;

    // a parent that keeps children by their polls is polled from our short address
    aps.nwk.periodic(ticks());
    static immutable ubyte[7] polled = [0x62, 0x1A, 0x00, 0x00, 0x21, 0x4E, MacCommand.data_request];
    assert(radio.last.length == 10 && radio.last[0] == 0x63 && radio.last[1] == 0x88 && radio.last[3 .. 10] == polled);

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

    // nor what names another PAN or another device, or ends within its header
    hdr.security = true;
    hdr.sequence = 12;
    data.counter = 0x56;
    assert(data.format_aps_frame(aps_frame[]) == 8);
    length = parent_frame(frame[], assigned, hdr, aps_frame[0 .. 11], 12);
    foreach (at; [3, 5])
    {
        frame[at] ^= 1;
        radio.receive(frame[0 .. length]);
        frame[at] ^= 1;
    }
    foreach (n; mac_data_header .. mac_data_header + NwkField.end)
        radio.receive(frame[0 .. n]);
    assert(h.received == 2);
    radio.receive(frame[0 .. length]);
    assert(h.received == 3);

    // only the result of the frame the radio holds counts, and one cancelled in the queue behind it never goes out
    h.tx_events = 0;
    before = radio.sent_count;
    radio.defer = true;
    aps.send(20, data, body[]);
    aps.send(21, data, body[]);
    aps.send(22, data, body[]);
    aps.cancel(21);
    aps.nwk.on_mac_result(radio.held_handle - 1, MessageState.complete);
    assert(h.tx_events == 0 && radio.sent_count == before + 1);
    radio.finish(MessageState.complete);
    assert(h.tx_events == 1 && h.tx_tag == 20 && radio.sent_count == before + 2);
    aps.cancel(20);
    // cancelled in the radio's hands it keeps its slot until the radio lets go; cancelled between tries it makes way at once
    aps.cancel(22);
    aps.send(23, data, body[]);
    assert(radio.sent_count == before + 2);
    radio.finish(MessageState.complete);
    assert(h.tx_events == 1 && radio.sent_count == before + 3);
    radio.finish(MessageState.delivery_failed);
    aps.send(24, data, body[]);
    assert(radio.sent_count == before + 3);
    aps.cancel(23);
    assert(h.tx_events == 1 && radio.sent_count == before + 4);

    // an acknowledgement that overtakes the radio's result is reported with it, and one that finds the next try still queued stops it
    ack.counter = aps.nwk.find(24).counter;
    assert(ack.format_aps_frame(aps_frame[]) == 8);
    length = parent_frame(frame[], assigned, hdr, aps_frame[0 .. 8], 13);
    radio.receive(frame[0 .. length]);
    assert(h.tx_events == 1);
    radio.finish(MessageState.complete);
    assert(h.tx_events == 3 && h.tx_tag == 24 && h.tx_states[0] == MessageState.complete && !aps.nwk.find(24));
    aps.send(25, data, body[]);
    radio.finish(MessageState.complete);
    aps.send(26, data, body[]);
    aps.nwk.find(25).due = 5; // the clock wraps while it waits
    aps.nwk.release(0xFFFF_FF00);
    assert(aps.nwk.find(25).wait == Wait.ack);
    aps.nwk.release(7);
    assert(aps.nwk.find(25).wait == Wait.turn);
    ack.counter = aps.nwk.find(25).counter;
    assert(ack.format_aps_frame(aps_frame[]) == 8);
    length = parent_frame(frame[], assigned, hdr, aps_frame[0 .. 8], 14);
    before = radio.sent_count;
    radio.receive(frame[0 .. length]);
    assert(h.tx_events == 5 && h.tx_tag == 25 && !aps.nwk.find(25));
    radio.finish(MessageState.complete);
    assert(h.tx_events == 6 && h.tx_tag == 26 && radio.sent_count == before);
    aps.cancel(26);
    radio.defer = false;
    h.tx_events = 0;

    // a leave request from the parent ends the membership
    static immutable ubyte[2] leave = [NwkCommand.leave, 0x40];
    NwkHeader told;
    told.type = NwkFrameType.command;
    told.security = true;
    told.dst = assigned;
    told.radius = 1;
    told.sequence = 11;
    length = parent_frame(frame[], assigned, told, leave[], 15);
    radio.defer = true;
    aps.send(27, data, body[]);
    radio.receive(frame[0 .. length]);
    assert(aps.nwk.state == NwkState.failed && h.state == NwkState.failed);

    // the frame whose result never came is taken back from the radio, without a word to a sender that is going too
    aps.stop(false);
    assert(radio.aborted == 1 && !radio.held && h.tx_events == 0);
    assert(aps.nwk.state == NwkState.idle && radio.pan_id == wpan_broadcast_pan && radio.short_address == wpan_no_short_address);
    before = radio.sent_count;
    aps.start(radio, EUI64(), wpan_broadcast_pan, NwkRole.end_device, &h.receive, &h.sent, &h.state_changed, null);
    assert(radio.sent_count == before + 1);
    radio.finish(MessageState.failed);
    aps.stop(false);
    assert(radio.aborted == 1 && radio.sent_count == before + 1);

    // whoever is called may start the layer again there and then; what was under way then leaves the new session alone
    h.restarts = &aps;
    h.restart_radio = radio;
    foreach (i, from; "ssru")
    {
        aps.start(radio, EUI64(), wpan_broadcast_pan, NwkRole.end_device, &h.receive, &h.sent, &h.state_changed, null);
        radio.finish(MessageState.complete);
        aps.nwk._pan_id = pan;
        aps.nwk._address = assigned;
        aps.nwk._deadline = 0;
        h.restart_on = from;
        h.tx_events = 0;
        if (from == 'u')
        {
            aps.nwk._state = NwkState.awaiting_key;
            assert(transport_key(command[], self) == 54);
            hdr = NwkHeader();
            hdr.dst = assigned;
            hdr.radius = 30;
            length = parent_frame(frame[], assigned, hdr, command[0 .. 54], 1);
            radio.receive(frame[0 .. length]);
        }
        else
        {
            aps.nwk._state = NwkState.up;
            aps.nwk.set_network_key(network_key.ptr, key_sequence);
            data.dst = i == 0 ? 0x0000 : assigned;
            assert(aps.send(30, data, body[]) == ZigbeeResult.success);
            if (i == 0)
                radio.finish(MessageState.complete);
            else
                aps.nwk.release(ticks() + 2000);
        }
        assert(h.restart_on == 0 && h.tx_events == (from != 'u') && aps.nwk.state == NwkState.scanning);
        assert(aps.nwk._sending is &aps.nwk._frames[0] && aps.nwk._sending.wait == Wait.air && aps.nwk._sending.kind == TxKind.beacon_request);
        foreach (ref f; aps.nwk._frames[1 .. $])
            assert(f.wait == Wait.none);
        radio.finish(MessageState.complete);
        assert(aps.nwk._sending is null && h.tx_events == (from != 'u'));
        aps.stop(false);
    }
    radio.defer = false;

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
    assert(aps.nwk.state == NwkState.up && aps.nwk.capabilities == 0x8E && radio.sent_count == before + 3);

    static immutable ubyte[2] everyone = [0xFF, 0xFF];
    static immutable ubyte[5] links = [NwkCommand.link_status, 0x61, 0x00, 0x00, 0x01];
    assert(radio.last(2)[0] == 0x41 && radio.last(2)[5 .. 7] == everyone);
    content = open_frame(radio.last(2), sent);
    assert(sent.type == NwkFrameType.command && sent.dst == nwk_broadcast_routers && sent.radius == 1 && content == links);
    assert(radio.last(1)[0] == 0x41 && radio.last(1)[5 .. 7] == everyone);
    content = open_frame(radio.last(1), sent);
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

    // nobody else sends from our address
    passing.radius = 5;
    length = parent_frame(frame[], assigned, passing, body[], 25, assigned);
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
    aps.nwk.release(ticks() + 1000);
    assert(radio.sent_count == before + 1 && radio.last[0] == 0x41 && radio.last[5 .. 7] == everyone);
    content = open_frame(radio.last, sent);
    assert(sent.dst == nwk_broadcast_rx_on && sent.src == 0x2222 && sent.radius == 2 && sent.sequence == 60);
    aps.nwk.release(ticks() + 1000);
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
    aps.nwk.release(ticks() + 1000);
    assert(radio.sent_count == before + 2 && radio.last[5 .. 7] == everyone);
    content = open_frame(radio.last, sent);
    assert(sent.src == 0x3333 && sent.radius == 9 && sent.sequence == 71 && content[0] == NwkCommand.route_request && content[5] == 5);

    // a concentrator is told the way back ahead of the first frame, until it shows that it knows
    static immutable ubyte[6] many_to_one = [NwkCommand.route_request, 0x08, 9, 0xFC, 0xFF, 0x00];
    seek.src = 0x4444;
    seek.sequence = 72;
    length = parent_frame(frame[], wpan_broadcast_short, seek, many_to_one[], 29, 0x2222);
    radio.receive(frame[0 .. length], 150);
    aps.nwk.release(ticks() + 1000);
    routed.dst = 0x4444;
    before = radio.sent_count;
    assert(aps.send(11, routed, body[]) == ZigbeeResult.success && radio.sent_count == before + 2);
    static immutable ubyte[2] empty_record = [NwkCommand.route_record, 0];
    content = open_frame(radio.last(1), sent);
    assert(sent.type == NwkFrameType.command && sent.dst == 0x4444 && content == empty_record && radio.last(1)[5 .. 7] == ushort(0x2222).nativeToLittleEndian);
    content = open_frame(radio.last, sent);
    assert(sent.type == NwkFrameType.data && sent.dst == 0x4444 && content[8 .. $] == body);
    aps.cancel(11);

    // each relay of a route record signs it
    NwkHeader record;
    record.type = NwkFrameType.command;
    record.security = true;
    record.dst = 0x5000;
    record.src = 0x3333;
    record.radius = 5;
    record.sequence = 73;
    static immutable ubyte[4] signed_once = [NwkCommand.route_record, 1, 0x11, 0x11];
    static immutable ubyte[6] signed_twice = [NwkCommand.route_record, 2, 0x11, 0x11, 0x21, 0x4E];
    length = parent_frame(frame[], assigned, record, signed_once[], 30, 0x2222);
    radio.receive(frame[0 .. length], 150);
    content = open_frame(radio.last, sent);
    assert(sent.dst == 0x5000 && sent.src == 0x3333 && content == signed_twice);

    // a frame we could not carry on is reported to its originator, and the link is no longer a hop
    passing = NwkHeader();
    passing.security = true;
    passing.dst = 0x5000;
    passing.src = 0x0000;
    passing.radius = 5;
    passing.sequence = 74;
    radio.lose_to = 0x2222;
    length = parent_frame(frame[], assigned, passing, body[], 31, 0x2222);
    radio.receive(frame[0 .. length], 150);
    foreach (_; 0 .. NwkLayer.mac_max_frame_retries)
    {
        assert(aps.nwk._tables.next_hop(0x5000) == 0x2222);
        aps.nwk.release(ticks() + 1000);
    }
    assert(aps.nwk._tables.next_hop(0x5000) == RoutingTables.none && aps.nwk._tables.next_hop(0x2222) == RoutingTables.none);
    radio.lose_to = wpan_no_short_address;
    static immutable ubyte[4] no_further = [NwkCommand.network_status, NwkStatus.non_tree_link_failure, 0x00, 0x50];
    content = open_frame(radio.last, sent);
    assert(sent.type == NwkFrameType.command && sent.dst == 0x0000 && sent.src == assigned && content == no_further);

    // relayed frames that wait for a route leave slots for our own
    foreach (i; 0 .. 20)
    {
        passing.dst = cast(ushort)(0x6100 + i);
        passing.sequence = cast(ubyte)(80 + i);
        length = parent_frame(frame[], assigned, passing, body[], 32 + i, 0x2222);
        radio.receive(frame[0 .. length], 150);
    }
    assert(aps.nwk.take(TxKind.relay, 0) is null);
    before = radio.sent_count;
    aps.nwk.send_link_status();
    assert(radio.sent_count == before + 1);

    // they are given up when none is found
    foreach (ubyte tag; 9 .. 12)
        aps.cancel(tag);
    aps.nwk.release(ticks() + 10_500);
    content = open_frame(radio.last, sent);
    assert(sent.dst == 0x0000 && content.length == 4 && content[0] == NwkCommand.network_status && content[1] == NwkStatus.no_route_available && content[3] == 0x61);
    foreach (ref f; aps.nwk._frames)
        assert(f.wait == Wait.none);

    // a frame need not wait for the reply when its destination turns out to be a neighbour
    routed.dst = 0x2222;
    before = radio.sent_count;
    assert(aps.send(12, routed, body[]) == ZigbeeResult.success && radio.sent_count == before + 1 && aps.nwk.find(12).wait == Wait.route);
    link.sequence = 100;
    length = parent_frame(frame[], wpan_broadcast_short, link, hears_us[], 60, 0x2222);
    radio.receive(frame[0 .. length], 150);
    assert(radio.sent_count == before + 2 && radio.last[5 .. 7] == ushort(0x2222).nativeToLittleEndian);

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
    static immutable ubyte[11] our_beacon = [0x62, 0x1A, 0x00, 0x00, 0xFF, 0xCF, 0x00, 0x00, 0x00, 0x22, 0x84];
    static immutable ubyte[4] beacon_end = [0xFF, 0xFF, 0xFF, 0x00];
    assert(zc_radio.last.length == 26 && zc_radio.last[0] == 0x00 && zc_radio.last[1] == 0x80 && zc_radio.last[3 .. 14] == our_beacon);
    assert(zc_radio.last[14 .. 22] == former.nwk.extended_pan_id.b && zc_radio.last[22 .. 26] == beacon_end);
    joiner.nwk.on_deadline();
    exchange(radio, zc_radio);
    assert(zc.child_events == 0);

    // the response waits for the data request, and the key follows its acknowledgement
    joiner.nwk.on_deadline();
    exchange(radio, zc_radio);
    assert(zc.child_events == 1 && zc.child_joined && zc.child_eui == self && zc.child_capability == 0x8C);
    assert(zed.state == NwkState.up && joiner.nwk.address == zc.child_address && joiner.nwk.pan_id == pan && joiner.nwk._parent == 0x0000);
    assert(zc.received == 1 && zc.aps.cluster_id == 0x0013);

    data.dst = 0x0000;
    assert(joiner.send(3, data, body[]) == ZigbeeResult.success);
    exchange(radio, zc_radio);
    assert(zc.received == 2 && zc.aps.cluster_id == 0x0006 && zc.aps.src == zc.child_address && zc.payload[0 .. zc.payload_length] == body[]);

    data.dst = zc.child_address;
    assert(former.send(4, data, body[]) == ZigbeeResult.success);
    exchange(radio, zc_radio);
    assert(zed.received == 1 && zed.aps.src == 0x0000 && zed.payload[0 .. zed.payload_length] == body[]);

    // one frame is on the air at a time, and the others follow in order; an acknowledgement may overtake the radio's own result
    zc.tx_events = 0;
    zed.received = 0;
    zc_radio.defer = true;
    before = zc_radio.sent_count;
    assert(former.send(5, data, body[]) == ZigbeeResult.success && former.send(6, data, body[]) == ZigbeeResult.success);
    assert(zc_radio.sent_count == before + 1 && zc.tx_events == 0);
    exchange(radio, zc_radio);
    assert(zed.received == 1 && zc.tx_events == 0);
    zc_radio.finish(MessageState.complete);
    assert(zc.tx_events == 2 && zc.tx_tag == 5 && zc.tx_states[1] == MessageState.complete && zc_radio.sent_count == before + 2);
    zc_radio.defer = false;
    zc_radio.finish(MessageState.complete);
    exchange(radio, zc_radio);
    assert(zed.received == 2 && zc.tx_events == 4 && zc.tx_tag == 6);

    // a sleepy child is sent what waits for it when it asks
    Node* sleepy = former.nwk._tables.find(zc.child_address, true);
    sleepy.capability = MacCapability.allocate_address;
    before = zc_radio.sent_count;
    assert(former.send(7, data, body[]) == ZigbeeResult.success && zc_radio.sent_count == before);
    joiner.nwk.poll(MacControl.poll, TxKind.keepalive);
    exchange(radio, zc_radio);
    assert(zed.received == 3 && zc.tx_tag == 7 && zc.tx_events == 6);
    former.send(7, data, body[]);
    former.cancel(7);
    joiner.nwk.poll(MacControl.poll, TxKind.keepalive);
    exchange(radio, zc_radio);
    assert(zed.received == 3 && zc.tx_events == 6);

    // with more than one waiting, each request brings the next and says whether to ask again
    assert(former.send(8, data, body[]) == ZigbeeResult.success && former.send(9, data, body[]) == ZigbeeResult.success);
    before = zc_radio.sent_count;
    joiner.nwk.poll(MacControl.poll, TxKind.keepalive);
    radio.deliver(zc_radio);
    assert(zc_radio.sent_count == before + 1 && zc_radio.last[0] == 0x71 && zc.tx_tag == 8);
    exchange(radio, zc_radio);
    assert(zed.received == 4);
    joiner.nwk.poll(MacControl.poll, TxKind.keepalive);
    radio.deliver(zc_radio);
    assert(zc_radio.last[0] == 0x61 && zc.tx_tag == 9);
    exchange(radio, zc_radio);
    assert(zed.received == 5);

    // however much else is sent while they wait
    former.nwk._tx_order = 0xFFC0;
    foreach (ubyte tag; 8 .. 10)
    {
        assert(former.send(tag, data, body[]) == ZigbeeResult.success);
        foreach (_; 0 .. 200)
            former.nwk.send_link_status();
    }
    zc_radio.delivered = zc_radio.sent_count;
    foreach (ubyte tag; 8 .. 10)
    {
        joiner.nwk.poll(MacControl.poll, TxKind.keepalive);
        radio.deliver(zc_radio);
        assert(zc.tx_tag == tag);
        exchange(radio, zc_radio);
    }
    assert(zed.received == 7);
    sleepy.capability = 0x8C;

    // MAC commands as a stranger sends them, who may give any extended address as its own
    static size_t request(ubyte[] buffer, ref const ubyte[8] eui, bool association, ushort pan_id = pan, ushort dst = 0x0000)
    {
        static immutable ubyte[3] start = [0x23, 0xC8, 0x01];
        buffer[0 .. 3] = start;
        put16(put16(&buffer[3], pan_id), dst);
        ubyte* p = association ? put16(&buffer[7], wpan_broadcast_pan) : &buffer[7];
        if (!association)
            buffer[0] = 0x63;
        p = put(p, eui.ptr, 8);
        *p++ = association ? MacCommand.association_request : MacCommand.data_request;
        if (association)
            *p++ = 0x80;
        return p - buffer.ptr;
    }
    static size_t admissions(ref ApsLayer aps)
    {
        size_t count;
        foreach (ref n; aps.nwk._tables.nodes)
            count += n.admission != Admission.none;
        return count;
    }

    // only what is addressed to this coordinator in this PAN is heard
    ubyte[8] stranger = 0x51;
    zc_radio.receive(frame[0 .. request(frame[], stranger, true, pan ^ 1)]);
    zc_radio.receive(frame[0 .. request(frame[], stranger, true, pan, 0x0001)]);
    assert(former.nwk.children == 1 && admissions(former) == 0);
    before = zc_radio.sent_count;
    static immutable ubyte[3] unaddressed = [0x03, 0x08, 0x01];
    frame[0 .. 3] = unaddressed;
    frame[3 .. 8] = to_everyone;
    foreach (at; [3, 5])
    {
        frame[at] ^= 1;
        zc_radio.receive(frame[0 .. 8]);
        frame[at] ^= 1;
    }
    assert(zc_radio.sent_count == before);

    // every pending association holds an address of its own, and one that is not claimed lapses
    foreach (i; 0 .. 30)
    {
        stranger = cast(ubyte)(0x60 + i);
        zc_radio.receive(frame[0 .. request(frame[], stranger, true)]);
        assert(former.nwk.children == (i < 23 ? 2 + i : 24));
    }
    foreach (i, ref a; former.nwk._tables.nodes)
    {
        foreach (ref b; former.nwk._tables.nodes[i + 1 .. $])
            assert(a.address != b.address);
    }
    assert(sleepy.child && sleepy.address == zc.child_address && admissions(former) == 23);
    zc_radio.receive(frame[0 .. request(frame[], stranger, false)]);
    assert(zc_radio.sent_count == before);
    former.nwk._tables.age();
    assert(admissions(former) == 23);
    former.nwk._tables.age();
    assert(admissions(former) == 0 && former.nwk.children == 1);

    // a child is not disturbed by a request in its name that goes no further
    ubyte events = zc.child_events;
    uint child_counter = sleepy.counter;
    zc_radio.receive(frame[0 .. request(frame[], self.b, true)]);
    assert(sleepy.admission == Admission.polling && sleepy.child && sleepy.counted && sleepy.counter == child_counter && sleepy.capability == 0x8C);
    former.nwk._tables.age();
    former.nwk._tables.age();
    assert(sleepy.child && sleepy.admission == Admission.none && zc.child_events == events);

    // nor by one whose key is not delivered
    zc_radio.receive(frame[0 .. request(frame[], self.b, true)]);
    zc_radio.lose_data = true;
    zc_radio.receive(frame[0 .. request(frame[], self.b, false)]);
    assert(sleepy.admission == Admission.keying);
    foreach (_; 0 .. NwkLayer.mac_max_frame_retries + 1)
        former.nwk.release(ticks() + 8000);
    zc_radio.lose_data = false;
    zc_radio.lost = 0;
    assert(sleepy.child && sleepy.admission == Admission.none && sleepy.counter == child_counter && zc.child_events == events);

    joiner.stop(true);
    exchange(radio, zc_radio);
    assert(zc.child_events == 2 && !zc.child_joined && zc.child_eui == self);

    // a child whose key is not delivered was never announced, and its place is free for it to try again
    static void join(ref ApsLayer joiner, ref ApsLayer former, ref Harness zed, TestRadio radio, TestRadio zc_radio)
    {
        joiner.start(radio, former.nwk.extended_pan_id, wpan_broadcast_pan, NwkRole.end_device, &zed.receive, &zed.sent, &zed.state_changed, null);
        exchange(radio, zc_radio);
        foreach (_; 0 .. 2)
        {
            joiner.nwk.on_deadline();
            exchange(radio, zc_radio);
        }
    }
    // the joiner's announcement goes out again first, so that only the key is left to retry
    former.nwk.release(ticks() + 1000);
    exchange(radio, zc_radio);
    zc_radio.lose_data = true;
    join(joiner, former, zed, radio, zc_radio);
    foreach (i; 0 .. NwkLayer.mac_max_frame_retries)
    {
        assert(zc_radio.lost == 1 + i && former.nwk.children == 1);
        former.nwk.release(ticks() + 1000);
    }
    assert(zc_radio.lost == 1 + NwkLayer.mac_max_frame_retries && former.nwk.children == 0);
    assert(joiner.nwk.state == NwkState.awaiting_key && zc.child_events == 2);
    joiner.stop(false);

    zc_radio.lose_data = false;
    join(joiner, former, zed, radio, zc_radio);
    assert(zed.state == NwkState.up && zc.child_events == 3 && zc.child_joined && zc.child_eui == self && former.nwk.children == 1);

    // started afresh it is given its old place, and counts from the beginning
    joiner.stop(false);
    joiner.nwk._frame_counter = 0;
    zed.state = NwkState.idle;
    // its random sequence could repeat one of a moment ago
    former.nwk._recent[] = NwkLayer.Recent();
    size_t heard = zc.received;
    ushort place = zc.child_address;
    join(joiner, former, zed, radio, zc_radio);
    assert(zed.state == NwkState.up && zc.child_events == 4 && zc.child_address == place && former.nwk.children == 1 && zc.received == heard + 1);

    // while it is being admitted again it is still the child it was, until the key it is sent has reached it
    Node* back = former.nwk._tables.find(place, true);
    data.dst = 0x0000;
    foreach (reaches; [false, true])
    {
        events = zc.child_events;
        heard = zc.received;
        zc_radio.receive(frame[0 .. request(frame[], self.b, true)]);
        zc_radio.receive(frame[0 .. request(frame[], self.b, false)]);
        assert(back.admission == Admission.keying && back.offered == 0x80);
        former.nwk._recent[] = NwkLayer.Recent();
        assert(joiner.send(3, data, body[]) == ZigbeeResult.success);
        exchange(radio, zc_radio);
        assert(zc.received == heard + 1 && back.admission == Admission.keying && back.capability == 0x8C && zc.child_events == events);
        data.dst = place;
        before = zc_radio.sent_count;
        assert(former.send(4, data, body[]) == ZigbeeResult.success && zc_radio.sent_count == before + 1);
        exchange(radio, zc_radio);
        data.dst = 0x0000;
        // an old frame of its own is still refused
        child_counter = back.counter;
        uint next_counter = joiner.nwk._frame_counter;
        joiner.nwk._frame_counter = 0;
        assert(joiner.send(3, data, body[]) == ZigbeeResult.success);
        exchange(radio, zc_radio);
        assert(zc.received == heard + 1 && back.counter == child_counter);
        if (reaches)
        {
            joiner.nwk.poll(MacControl.poll, TxKind.keepalive);
            exchange(radio, zc_radio);
            assert(back.admission == Admission.none && back.child && back.capability == 0x80 && zc.child_events == events + 1);
            // and now it counts afresh
            assert(joiner.send(3, data, body[]) == ZigbeeResult.success);
            exchange(radio, zc_radio);
            assert(zc.received == heard + 2 && back.counter < child_counter);
        }
        else
        {
            former.nwk.release(ticks() + 8000);
            assert(back.admission == Admission.none && back.child && back.capability == 0x8C && back.counter == child_counter && zc.child_events == events);
            joiner.nwk._frame_counter = next_counter;
        }
    }
    joiner.stop(false);
    former.stop(false);
}
