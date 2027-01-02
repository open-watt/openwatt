module protocol.ble.client;

version (ble):

import urt.array;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.string;
import urt.time;
import urt.uuid;

import manager;
import manager.base;
import manager.collection;

import router.iface;
import router.iface.mac;
import router.iface.packet;

import protocol.ble.att;
import protocol.ble.iface;

version = DebugBLEClient;

nothrow @nogc:


alias NotifyDelegate = void delegate(ushort handle, const(ubyte)[] value) nothrow @nogc;
alias DiscoveryDoneDelegate = void delegate() nothrow @nogc;


class BLEClient : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("peer", peer));
nothrow @nogc:

    ~this() {}

    enum type_name = "ble-client";
    enum path = "/protocol/ble/client";
    enum collection_id = CollectionType.ble_client;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!BLEClient, id, flags);
    }

    // Properties

    inout(BaseInterface) iface() inout pure
        => _iface;
    void iface(BaseInterface value)
    {
        if (_iface is value)
            return;
        release_link();
        _iface = value;
        mark_set!(typeof(this), "interface")();
        restart();
    }

    final MACAddress peer() const pure
        => _peer;
    final void peer(MACAddress value)
    {
        if (_peer == value)
            return;
        release_link();
        _peer = value;
        mark_set!(typeof(this), "peer")();
        restart();
    }

    // API

    final bool discovery_complete() const pure
        => _connected && _att_phase == ATTPhase.ready;

    final ushort att_mtu() const pure
        => _mtu;

    final const(GattService)[] services() const pure
        => _services[];

    final const(GattChar)[] characteristics() const pure
        => _chars[];

    final ushort find_characteristic(GUID service, GUID char_uuid) const
    {
        foreach (ref c; _chars[])
        {
            if (c.uuid == char_uuid && _services[c.service].uuid == service)
                return c.value_handle;
        }
        return 0;
    }

    bool write(ushort handle, const(ubyte)[] data, bool with_response = true, ATTResponseDelegate callback = null)
    {
        if (!_connected || handle == 0 || _att_phase != ATTPhase.ready)
            return false;
        if (3 + data.length > _mtu)
            return false;

        version (DebugBLEClient)
            log.trace("write ", with_response ? "req" : "cmd", " handle=", handle, " ", data.length, " bytes");

        if (with_response)
            return submit_op(ATTOpcode.write_req, handle, data, callback);

        // a command has no response, and does not wait its turn
        ubyte[max_att_pdu] pdu = void;
        if (!att_send(make_pdu(pdu, ATTOpcode.write_cmd, handle, data)))
            return false;
        if (callback)
            callback(null, ATTError.none);
        return true;
    }

    bool read(ushort handle, ATTResponseDelegate callback = null)
    {
        if (!_connected || handle == 0 || _att_phase != ATTPhase.ready)
            return false;
        return submit_op(ATTOpcode.read_req, handle, null, callback ? callback : &log_read_response);
    }

    final void on_notify(ushort handle, NotifyDelegate callback)
    {
        _notify_handlers ~= NotifyHandler(handle, callback);
        if (_att_phase == ATTPhase.ready)
            att_subscribe(handle, true);
    }

    final void clear_notify(ushort handle)
    {
        for (size_t i = 0; i < _notify_handlers.length;)
        {
            if (_notify_handlers[i].handle == handle)
                _notify_handlers.remove(i);
            else
                ++i;
        }
    }

    final void on_discovery_done(DiscoveryDoneDelegate callback)
    {
        _discovery_handlers ~= callback;
    }

    final void clear_discovery_done(DiscoveryDoneDelegate callback)
    {
        for (size_t i = 0; i < _discovery_handlers.length; ++i)
        {
            if (_discovery_handlers[i] is callback)
            {
                _discovery_handlers.remove(i);
                return;
            }
        }
    }

    override const(char)[] status_message() const
    {
        if (!_iface || !_iface.running)
            return "Waiting for BLE interface";
        if (_connect_handle >= 0)
            return "Connecting to peer";

        switch (_att_phase)
        {
            case ATTPhase.mtu:          return "Negotiating GATT MTU";
            case ATTPhase.services:     return "Discovering GATT services";
            case ATTPhase.chars:        return "Discovering GATT characteristics";
            case ATTPhase.descriptors:  return "Discovering GATT descriptors";
            default:                    return super.status_message();
        }
    }

protected:

    override bool validate() const
        => _iface !is null && cast(bool)_peer && dyn_cast!BLEInterface(_iface.get) !is null;

    override CompletionStatus startup()
    {
        if (!_iface || !_iface.running)
            return CompletionStatus.continue_;

        if (!_subscribed)
        {
            _iface.subscribe(&iface_state_change);
            _subscribed = true;
        }
        if (_connect_result >= MessageState.complete)
        {
            MessageState r = _connect_result;
            _connect_result = MessageState.queued;
            _connect_handle = -1;
            if (r != MessageState.complete)
            {
                log.error("connection to ", _peer, " failed");
                _fail_reason = "Could not connect to peer";
                return CompletionStatus.error;
            }
            _connected = true;
            log.info("connected to ", _peer);
            att_start(_iface.mtu);
        }

        if (_att_phase == ATTPhase.failed)
        {
            _fail_reason = "GATT exchange failed";
            return CompletionStatus.error;
        }
        if (_connect_handle >= 0)
            return CompletionStatus.continue_;
        if (_connected)
        {
            // discovery is part of bring-up; a failed GATT exchange must back off
            if (_att_phase == ATTPhase.ready)
                return CompletionStatus.complete;
            att_update(getTime());
            return CompletionStatus.continue_;
        }

        // send connect_ind to the interface
        StackPacket p;
        ref f = p.init!BLEFrame(null);
        f.src = local_mac;
        f.dst = _peer;
        f.kind = BLEFrameKind.advert;
        f.code = BLEAdvPDU.connect_ind;

        _connect_handle = _iface.forward(&p.packet, &on_connect_complete);

        if (_connect_handle < 0)
        {
            log.error("failed to submit connect request");
            _fail_reason = "Could not submit connect request";
            return CompletionStatus.error;
        }

        return CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        release_link();
        return CompletionStatus.complete;
    }

    final void release_link()
    {
        att_reset();

        // the radio may have opened the link before startup() saw the result
        bool linked = _connected || _connect_result == MessageState.complete;

        if (_connect_handle >= 0 && _connect_result < MessageState.complete)
            _iface.abort(_connect_handle);
        _connect_handle = -1;
        _connect_result = MessageState.queued; // after the abort; its completion records a result

        if (linked)
        {
            // send disconnect to the interface
            StackPacket p;
            ref f = p.init!BLEFrame(null);
            f.src = local_mac;
            f.dst = _peer;
            f.kind = BLEFrameKind.control;
            f.code = BLEControl.disconnect;
            _iface.forward(&p.packet);
            _connected = false;
        }

        if (_subscribed)
        {
            _iface.unsubscribe(&iface_state_change);
            _subscribed = false;
        }
    }

    override void update()
    {
        // retry immediately; a persistent fault fails the next startup and backs off there
        if (_att_phase == ATTPhase.failed)
            return restart();
        att_update(getTime());
    }

    // transmit a complete ATT PDU to the peer; the engine's only transport
    // edge, overridable so tests can drive the protocol without an interface
    bool att_send(const(ubyte)[] pdu)
    {
        if (!_iface)
            return false;
        StackPacket p;
        ref f = p.init!BLEFrame(pdu);
        f.src = local_mac;
        f.dst = _peer;
        f.kind = BLEFrameKind.att;
        f.code = pdu[0];
        return _iface.forward(&p.packet) >= 0;
    }

private:
    struct NotifyHandler
    {
        ushort handle;
        NotifyDelegate callback;
    }

    ObjectRef!BaseInterface _iface;
    MACAddress _peer;
    MACAddress _local_mac;
    int _connect_handle = -1;
    MessageState _connect_result;   // queued = no result yet
    bool _subscribed;
    bool _connected;
    Array!NotifyHandler _notify_handlers;
    Array!DiscoveryDoneDelegate _discovery_handlers;

    final package MACAddress local_mac()
    {
        if (!_local_mac)
        {
            import urt.crc;
            uint crc = name[].calculate_crc!(Algorithm.crc32_iso_hdlc);
            _local_mac = MACAddress(0x02, 0x13, 0x37, crc & 0xFF, (crc >> 8) & 0xFF, (crc >> 16) & 0xFF);
        }
        return _local_mac;
    }

    // may fire inline from forward() or inside the driver's completion sweep; just
    // record the result, startup() consumes it
    void on_connect_complete(int handle, MessageState state)
    {
        if (state < MessageState.complete || handle < 0)
            return;
        _connect_result = state;
    }

    void log_read_response(const(ubyte)[] value, ATTError error)
    {
        if (error != ATTError.none)
            log.warning("read failed: error=", error);
        else
            log.info("read_rsp: [ ", cast(void[])value, " ]");
    }

    final package void incoming_frame(const(Packet)* p, BaseInterface iface)
    {
        ref f = p.hdr!BLEFrame;

        final switch (f.kind)
        {
            case BLEFrameKind.advert:
                break;

            case BLEFrameKind.control:
                if (f.code == BLEControl.disconnected)
                {
                    _connected = false;
                    log.info("disconnected from ", _peer);
                    restart();
                }
                break;

            case BLEFrameKind.att:
                att_on_pdu(cast(const(ubyte)[])p.data);
                break;
        }
    }

    void iface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    // ====================================================================
    // ATT client engine
    //
    // Runs the GATT client procedures over att_send()/att_on_pdu(): MTU
    // exchange, service/characteristic/descriptor discovery, the
    // one-outstanding-request rule, and notification/indication delivery.
    // PDUs are complete real ATT PDUs (opcode byte included), so the same
    // logic runs against a kernel L2CAP socket, a raw HCI backend, or a
    // smart driver emulating an ATT server.
    // ====================================================================

    enum max_att_pdu = 247;

    enum ATTPhase : ubyte
    {
        idle,
        mtu,
        services,
        chars,
        descriptors,
        ready,
        failed,
    }

    struct UserOp
    {
        ubyte[max_att_pdu] buf = void;
        ushort len;
        ATTResponseDelegate cb;
    }

    Array!GattService _services;
    Array!GattChar _chars;
    Array!UserOp _user_ops;

    MonoTime _req_time;
    ushort _preferred_mtu = 247;
    ushort _mtu = 23;
    ushort _svc_cursor;
    ushort _walk_handle;
    ubyte _pending_req;
    ATTPhase _att_phase;

    // begin MTU exchange + discovery against a fresh connection
    void att_start(ushort preferred_mtu)
    {
        att_reset();
        _preferred_mtu = preferred_mtu;

        _att_phase = ATTPhase.mtu;
        ubyte[3] pdu = void;
        pdu[0] = ATTOpcode.exchange_mtu_req;
        pdu[1 .. 3] = _preferred_mtu.nativeToLittleEndian;
        send_request(pdu[]);
    }

    void att_reset()
    {
        _att_phase = ATTPhase.idle;
        _mtu = 23;
        _pending_req = 0;
        _services.clear();
        _chars.clear();
        _user_ops.clear();
        _svc_cursor = 0;
        _walk_handle = 0;
    }

    // drive transaction timeouts
    void att_update(MonoTime now)
    {
        if (_pending_req != 0 && now - _req_time > att_transaction_timeout)
        {
            log.warning("ATT transaction timeout (opcode ", _pending_req, ")");
            att_fail();
        }
    }

    // feed a complete incoming ATT PDU
    void att_on_pdu(const(ubyte)[] pdu)
    {
        if (pdu.length < 1)
            return;

        switch (pdu[0])
        {
            case ATTOpcode.notification:
            case ATTOpcode.indication:
                if (pdu.length < 3)
                    return;
                ushort handle = pdu.ptr[1 .. 3].littleEndianToNative!ushort;
                const(ubyte)[] value = pdu.length > 3 ? pdu[3 .. $] : null;
                bool indication = pdu[0] == ATTOpcode.indication;
                if (indication)
                {
                    ubyte[1] confirm = [ ATTOpcode.confirmation ];
                    att_send(confirm[]);
                }
                att_notify(handle, value, indication);
                return;

            default:
                break;
        }

        if (_pending_req == 0)
            return; // unsolicited response; ignore

        if (pdu[0] == ATTOpcode.error_rsp)
        {
            if (pdu.length < 5 || pdu[1] != _pending_req)
                return;
            ubyte req = _pending_req;
            _pending_req = 0;
            on_error_rsp(req, cast(ATTError)pdu[4]);
            return;
        }

        // responses are req opcode + 1
        if (pdu[0] != _pending_req + 1)
            return;
        _pending_req = 0;
        on_response(pdu);
    }

    // enable/disable notifications or indications by writing the CCCD
    bool att_subscribe(ushort value_handle, bool enable, ATTResponseDelegate cb = null)
    {
        const(GattChar)* c = find_char_by_handle(value_handle);
        if (c is null || c.cccd == 0)
            return false;

        ushort value = 0;
        if (enable)
            value = (c.props & GattProps.notify) ? 0x0001 : 0x0002;

        ubyte[2] v = value.nativeToLittleEndian;
        return write(c.cccd, v[], true, cb);
    }

    void att_notify(ushort handle, const(ubyte)[] value, bool indication)
    {
        size_t matched = 0;
        foreach (ref h; _notify_handlers[])
        {
            if (h.handle == handle)
            {
                ++matched;
                h.callback(handle, value);
            }
        }
        version (DebugBLEClient)
            log.trace(indication ? "indication" : "notification",
                      " handle=", handle, " ", value.length, " bytes, ", matched, " handler(s)");
    }

    void att_fail()
    {
        _pending_req = 0;
        _att_phase = ATTPhase.failed;
        auto failed = _user_ops.move;
        foreach (ref op; failed[])
        {
            if (op.cb)
                op.cb(null, ATTError.send_failed);
        }
        log.error("ATT failure on connection to ", _peer);
    }

    const(GattChar)* find_char_by_handle(ushort value_handle) const
    {
        foreach (ref c; _chars[])
        {
            if (c.value_handle == value_handle)
                return &c;
        }
        return null;
    }

    bool send_request(const(ubyte)[] pdu)
    {
        _pending_req = pdu[0];
        _req_time = getTime();
        if (!att_send(pdu))
        {
            att_fail();
            return false;
        }
        return true;
    }

    static ubyte[] make_pdu(ref ubyte[max_att_pdu] buf, ATTOpcode op, ushort handle, const(ubyte)[] data)
    {
        buf[0] = op;
        buf[1 .. 3] = handle.nativeToLittleEndian;
        buf[3 .. 3 + data.length] = data[];
        return buf[0 .. 3 + data.length];
    }

    bool submit_op(ATTOpcode opcode, ushort handle, const(ubyte)[] data, ATTResponseDelegate callback)
    {
        UserOp op;
        op.len = cast(ushort)make_pdu(op.buf, opcode, handle, data).length;
        op.cb = callback;
        _user_ops ~= op;
        return send_next_op();
    }

    bool send_next_op()
    {
        if (_pending_req != 0 || _user_ops.length == 0)
            return true;
        return send_request(_user_ops[0].buf[0 .. _user_ops[0].len]);
    }

    void complete_op(const(ubyte)[] value, ATTError error)
    {
        debug assert(_user_ops.length > 0);
        ATTResponseDelegate cb = _user_ops[0].cb;
        _user_ops.remove(0);
        if (cb)
            cb(value, error);
        send_next_op();
    }

    // --- discovery walk ---
    //
    // Services first, then the characteristics of each, then the descriptors of each. Every phase asks for the attributes
    // from _walk_handle on until the peer has no more.

    void start_walk()
    {
        _walk_handle = 1;
        _att_phase = ATTPhase.services;
        request_attributes();
    }

    ushort walk_end() const
        => _att_phase == ATTPhase.services ? 0xFFFF : _services[_svc_cursor].end;

    void request_attributes()
    {
        ubyte[7] pdu = void;
        pdu[1 .. 3] = _walk_handle.nativeToLittleEndian;
        pdu[3 .. 5] = walk_end().nativeToLittleEndian;
        if (_att_phase == ATTPhase.descriptors)
        {
            pdu[0] = ATTOpcode.find_information_req;
            send_request(pdu[0 .. 5]);
            return;
        }
        const bool services = _att_phase == ATTPhase.services;
        pdu[0] = services ? ATTOpcode.read_by_group_type_req : ATTOpcode.read_by_type_req;
        pdu[5 .. 7] = nativeToLittleEndian(ushort(services ? GattAttributeType.primary_service : GattAttributeType.characteristic));
        send_request(pdu[]);
    }

    // goes on with the next service, or with the next phase after the last one
    void next_service()
    {
        for (;; _att_phase = cast(ATTPhase)(_att_phase + 1), _svc_cursor = ushort.max)
        {
            if (_att_phase == ATTPhase.services)
                continue;
            while (++_svc_cursor < _services.length)
            {
                ref const GattService s = _services[_svc_cursor];
                if (s.start > s.end)
                    continue;
                _walk_handle = s.start;
                return request_attributes();
            }
            if (_att_phase == ATTPhase.descriptors)
                return att_discovery_ready();
        }
    }

    void att_discovery_ready()
    {
        _att_phase = ATTPhase.ready;
        log.debug_("GATT discovery complete: ", _services.length, " services, ", _chars.length, " characteristics, mtu=", _mtu);

        // subscribe any notify handlers registered ahead of discovery
        foreach (ref h; _notify_handlers[])
            att_subscribe(h.handle, true);

        foreach (cb; _discovery_handlers[])
            cb();
    }

    void on_error_rsp(ubyte req, ATTError error)
    {
        if (_att_phase == ATTPhase.ready)
            complete_op(null, error);
        else if (_att_phase == ATTPhase.mtu) // not supported; the default stands
            start_walk();
        else if (error == ATTError.attribute_not_found)
            next_service();
        else
        {
            log.warning("ATT request ", req, " failed: error=", error);
            att_fail();
        }
    }

    // the opcode is known to match the request, and so the phase
    void on_response(const(ubyte)[] pdu)
    {
        if (_att_phase == ATTPhase.ready)
            complete_op(pdu.length > 1 ? pdu[1 .. $] : null, ATTError.none);
        else if (_att_phase == ATTPhase.mtu)
        {
            if (pdu.length >= 3)
            {
                const ushort server_mtu = pdu.ptr[1 .. 3].littleEndianToNative!ushort;
                const ushort m = server_mtu < _preferred_mtu ? server_mtu : _preferred_mtu;
                _mtu = m > 23 ? m : 23;
            }
            start_walk();
        }
        else
            on_attributes(pdu);
    }

    void on_attributes(const(ubyte)[] pdu)
    {
        if (pdu.length < 2)
            return att_fail();

        // each entry starts with a handle, and ends with a UUID of 2 or 16 bytes
        const uint uuid_at = _att_phase == ATTPhase.services ? 4 : _att_phase == ATTPhase.chars ? 5 : 2;
        const uint entry_len = _att_phase != ATTPhase.descriptors ? pdu[1] : pdu[1] == 1 ? 4 : pdu[1] == 2 ? 18 : 0;
        if (entry_len != uuid_at + 2 && entry_len != uuid_at + 16)
            return att_fail();

        ushort last = 0;
        for (const(ubyte)[] e = pdu[2 .. $]; e.length >= entry_len; e = e[entry_len .. $])
        {
            last = e.ptr[0 .. 2].littleEndianToNative!ushort;
            const GUID uuid = att_uuid_to_guid(e[uuid_at .. entry_len]);
            if (_att_phase == ATTPhase.services)
            {
                const ushort end = e.ptr[2 .. 4].littleEndianToNative!ushort;
                _services ~= GattService(last, end, uuid);
                last = end;
            }
            else if (_att_phase == ATTPhase.chars)
                _chars ~= GattChar(last, e.ptr[3 .. 5].littleEndianToNative!ushort, 0, e[2], _svc_cursor, uuid);
            else if (uuid == uuid16_to_guid(GattAttributeType.cccd))
                assign_cccd(last);
        }

        if (last < _walk_handle)
            return att_fail(); // the walk would never end
        if (last >= walk_end())
            return next_service();
        _walk_handle = cast(ushort)(last + 1);
        request_attributes();
    }

    // a CCCD belongs to the characteristic (in the current service) with the
    // greatest value handle below it
    void assign_cccd(ushort handle)
    {
        GattChar* owner = null;
        foreach (ref c; _chars[])
        {
            if (c.service != _svc_cursor || c.value_handle >= handle)
                continue;
            if (owner is null || c.value_handle > owner.value_handle)
                owner = &c;
        }
        if (owner !is null)
            owner.cccd = handle;
    }
}


// ====================================================================
// Tests
// ====================================================================

unittest
{
    import urt.mem;

    // A BLEClient allocated directly (no Application/collection harness),
    // with the transport edge overridden so the test scripts the peer.
    static class TestClient : BLEClient
    {
    nothrow @nogc:

        ~this() {}
        ubyte[64] last_req;
        size_t req_len;
        uint sends;
        uint ready_count;
        uint notify_count;
        ushort notify_handle;
        uint reads_done;
        ubyte[4] read_value;
        bool sub_done;
        bool send_ok = true;
        uint writes_done;
        uint writes_failed;
        bool write_on_completion;

        this()
        {
            super(CID(1));      // dummy id for the mock; never registered in a table
        }

        override bool att_send(const(ubyte)[] pdu)
        {
            last_req[0 .. pdu.length] = pdu[];
            req_len = pdu.length;
            ++sends;
            return send_ok;
        }

        void on_ready() { ++ready_count; }
        void on_value(ushort handle, const(ubyte)[] value) { ++notify_count; notify_handle = handle; }
        void on_sub(const(ubyte)[] v, ATTError e) { sub_done = e == ATTError.none; }
        void on_read1(const(ubyte)[] v, ATTError e) { ++reads_done; read_value[0 .. v.length] = v[]; }
        void on_read2(const(ubyte)[] v, ATTError e) { ++reads_done; }
        void on_write(const(ubyte)[], ATTError error)
        {
            if (error != ATTError.none)
            {
                ++writes_failed;
                assert(_user_ops.empty && _pending_req == 0);
                return;
            }
            ++writes_done;
            if (write_on_completion)
            {
                write_on_completion = false;
                assert(write(0x0022, null, true, &on_write));
            }
        }
    }

    enum GUID vendor_svc = UUID!"12345678-9ABC-DEF0-1234-56789ABCDEF0";
    enum GUID vendor_chr = UUID!"0FEDCBA9-8765-4321-0FED-CBA987654321";

    TestClient c = alloc!TestClient();
    scope (exit) free(c);

    c.on_discovery_done(&c.on_ready);
    c._connected = true; // the engine is driven below the connect machinery

    // scripted peripheral: battery service (0x180F) with one notifying char
    // (0x2A19 + CCCD), then a 128-bit vendor service with one read/write char
    c.att_start(247);

    // MTU exchange
    static immutable ubyte[3] exp_mtu_req = [ATTOpcode.exchange_mtu_req, 247, 0];
    assert(c.last_req[0 .. 3] == exp_mtu_req[]);
    static immutable ubyte[3] mtu_rsp = [ATTOpcode.exchange_mtu_rsp, 185, 0];
    c.att_on_pdu(mtu_rsp[]);
    assert(c.att_mtu == 185);

    // service discovery: expect read_by_group_type 0x0001-0xFFFF
    static immutable ubyte[4] exp_walk1 = [1, 0, 0xFF, 0xFF];
    assert(c.last_req[0] == ATTOpcode.read_by_group_type_req);
    assert(c.last_req[1 .. 5] == exp_walk1[]);
    // respond: battery service 0x0010-0x001F (16-bit uuid form)
    static immutable ubyte[8] svc_rsp1 = [ATTOpcode.read_by_group_type_rsp, 6,
                                          0x10, 0x00, 0x1F, 0x00, 0x0F, 0x18];
    c.att_on_pdu(svc_rsp1[]);
    // engine continues from 0x0020
    static immutable ubyte[4] exp_walk2 = [0x20, 0, 0xFF, 0xFF];
    assert(c.last_req[0] == ATTOpcode.read_by_group_type_req);
    assert(c.last_req[1 .. 5] == exp_walk2[]);
    // respond: vendor service 0x0020-0xFFFF (128-bit uuid form)
    ubyte[22] svc_rsp2 = void;
    svc_rsp2[0] = ATTOpcode.read_by_group_type_rsp;
    svc_rsp2[1] = 20;
    svc_rsp2[2 .. 4] = nativeToLittleEndian(ushort(0x0020));
    svc_rsp2[4 .. 6] = nativeToLittleEndian(ushort(0xFFFF));
    guid_to_att_uuid(vendor_svc, svc_rsp2[6 .. 22][0 .. 16]);
    c.att_on_pdu(svc_rsp2[]);

    // char discovery for battery service
    static immutable ubyte[6] exp_chars1 = [0x10, 0x00, 0x1F, 0x00, 0x03, 0x28];
    assert(c.last_req[0] == ATTOpcode.read_by_type_req);
    assert(c.last_req[1 .. 7] == exp_chars1[]);
    // respond: battery level char: decl 0x0011, props notify|read, value 0x0012, uuid 0x2A19
    static immutable ubyte[9] chr_rsp1 = [ATTOpcode.read_by_type_rsp, 7,
                                          0x11, 0x00, GattProps.read | GattProps.notify, 0x12, 0x00, 0x19, 0x2A];
    c.att_on_pdu(chr_rsp1[]);
    // continues from 0x0012; respond not found -> next service
    static immutable ubyte[2] exp_cont = [0x12, 0x00];
    assert(c.last_req[0] == ATTOpcode.read_by_type_req);
    assert(c.last_req[1 .. 3] == exp_cont[]);
    static immutable ubyte[5] nf_chars1 = [ATTOpcode.error_rsp, ATTOpcode.read_by_type_req, 0x12, 0x00, ATTError.attribute_not_found];
    c.att_on_pdu(nf_chars1[]);

    // char discovery for vendor service
    static immutable ubyte[4] exp_chars2 = [0x20, 0x00, 0xFF, 0xFF];
    assert(c.last_req[0] == ATTOpcode.read_by_type_req);
    assert(c.last_req[1 .. 5] == exp_chars2[]);
    ubyte[23] chr_rsp2 = void;
    chr_rsp2[0] = ATTOpcode.read_by_type_rsp;
    chr_rsp2[1] = 21;
    chr_rsp2[2 .. 4] = nativeToLittleEndian(ushort(0x0021));
    chr_rsp2[4] = GattProps.read | GattProps.write;
    chr_rsp2[5 .. 7] = nativeToLittleEndian(ushort(0x0022));
    guid_to_att_uuid(vendor_chr, chr_rsp2[7 .. 23][0 .. 16]);
    c.att_on_pdu(chr_rsp2[]);
    static immutable ubyte[5] nf_chars2 = [ATTOpcode.error_rsp, ATTOpcode.read_by_type_req, 0x22, 0x00, ATTError.attribute_not_found];
    c.att_on_pdu(nf_chars2[]);

    // descriptor discovery: battery service range
    static immutable ubyte[4] exp_descs1 = [0x10, 0x00, 0x1F, 0x00];
    assert(c.last_req[0] == ATTOpcode.find_information_req);
    assert(c.last_req[1 .. 5] == exp_descs1[]);
    // respond: CCCD at 0x0013 (16-bit format)
    static immutable ubyte[6] desc_rsp = [ATTOpcode.find_information_rsp, 1, 0x13, 0x00, 0x02, 0x29];
    c.att_on_pdu(desc_rsp[]);
    // continues from 0x0014; not found -> next service
    static immutable ubyte[5] nf_descs1 = [ATTOpcode.error_rsp, ATTOpcode.find_information_req, 0x14, 0x00, ATTError.attribute_not_found];
    c.att_on_pdu(nf_descs1[]);
    // vendor service descriptors: none
    assert(c.last_req[0] == ATTOpcode.find_information_req);
    static immutable ubyte[5] nf_descs2 = [ATTOpcode.error_rsp, ATTOpcode.find_information_req, 0x20, 0x00, ATTError.attribute_not_found];
    c.att_on_pdu(nf_descs2[]);

    // discovery complete
    assert(c.ready_count == 1);
    assert(c.discovery_complete);
    assert(c.services.length == 2);
    assert(c.characteristics.length == 2);
    assert(c.characteristics[0].value_handle == 0x0012);
    assert(c.characteristics[0].cccd == 0x0013);
    assert(c.characteristics[1].value_handle == 0x0022);
    assert(c.characteristics[1].cccd == 0);
    assert(c.find_characteristic(uuid16_to_guid(0x180F), uuid16_to_guid(0x2A19)) == 0x0012);
    assert(c.find_characteristic(vendor_svc, vendor_chr) == 0x0022);

    // subscribe: writes 0x0001 to the CCCD
    c.att_subscribe(0x0012, true, &c.on_sub);
    static immutable ubyte[5] exp_sub = [ATTOpcode.write_req, 0x13, 0x00, 0x01, 0x00];
    assert(c.last_req[0 .. 5] == exp_sub[]);
    static immutable ubyte[1] write_rsp = [ATTOpcode.write_rsp];
    c.att_on_pdu(write_rsp[]);
    assert(c.sub_done);

    // read with queued second op (one outstanding request)
    c.read(0x0012, &c.on_read1);
    c.read(0x0022, &c.on_read2);
    static immutable ubyte[3] exp_read1 = [ATTOpcode.read_req, 0x12, 0x00];
    assert(c.last_req[0 .. 3] == exp_read1[]);
    uint sends_before = c.sends;
    static immutable ubyte[2] read_rsp1 = [ATTOpcode.read_rsp, 64];
    c.att_on_pdu(read_rsp1[]);
    assert(c.reads_done == 1 && c.read_value[0] == 64);
    assert(c.sends == sends_before + 1); // second read sent on completion
    static immutable ubyte[3] exp_read2 = [ATTOpcode.read_req, 0x22, 0x00];
    assert(c.last_req[0 .. 3] == exp_read2[]);
    static immutable ubyte[4] read_rsp2 = [ATTOpcode.read_rsp, 1, 2, 3];
    c.att_on_pdu(read_rsp2[]);
    assert(c.reads_done == 2);

    // notification dispatch + indication confirmation
    c.on_notify(0x0012, &c.on_value); // triggers a CCCD write (already subscribed; harmless)
    c.att_on_pdu(write_rsp[]);
    static immutable ubyte[4] notif = [ATTOpcode.notification, 0x12, 0x00, 99];
    c.att_on_pdu(notif[]);
    assert(c.notify_count == 1 && c.notify_handle == 0x0012);
    sends_before = c.sends;
    static immutable ubyte[4] indic = [ATTOpcode.indication, 0x12, 0x00, 98];
    c.att_on_pdu(indic[]);
    assert(c.notify_count == 2);
    assert(c.sends == sends_before + 1 && c.last_req[0] == ATTOpcode.confirmation);

    c.write_on_completion = true;
    assert(c.write(0x0022, null, true, &c.on_write));
    sends_before = c.sends;
    c.att_on_pdu(write_rsp[]);
    assert(c.writes_done == 1 && c.sends == sends_before + 1);
    assert(c._user_ops.length == 1 && c._pending_req == ATTOpcode.write_req);
    c.att_on_pdu(write_rsp[]);
    assert(c.writes_done == 2 && c._user_ops.empty && c._pending_req == 0);

    c.send_ok = false;
    assert(!c.write(0x0022, null, true, &c.on_write));
    assert(c.writes_failed == 1 && c._att_phase == c.ATTPhase.failed);
    assert(!c.write(0x0022, null, true, &c.on_write));
    assert(c.writes_failed == 1);

    c._att_phase = c.ATTPhase.ready;
    c.send_ok = true;
    assert(c.write(0x0022, null, true, &c.on_write));
    assert(c.write(0x0022, null, true, &c.on_write));
    assert(c.write(0x0022, null, true, &c.on_write));
    c.send_ok = false;
    c.att_on_pdu(write_rsp[]);
    assert(c.writes_done == 3 && c.writes_failed == 3);
    assert(c._user_ops.empty && c._pending_req == 0 && !c.discovery_complete);

    // a peer without MTU exchange or services still completes
    c.send_ok = true;
    c.att_start(247);
    static immutable ubyte[5] no_mtu = [ATTOpcode.error_rsp, ATTOpcode.exchange_mtu_req, 0, 0, ATTError.request_not_supported];
    c.att_on_pdu(no_mtu[]);
    static immutable ubyte[5] no_services = [ATTOpcode.error_rsp, ATTOpcode.read_by_group_type_req, 1, 0, ATTError.attribute_not_found];
    c.att_on_pdu(no_services[]);
    assert(c.discovery_complete && c.ready_count == 2 && c.att_mtu == 23 && c.services.length == 0);

    // one that goes backwards fails, where the walk would never end
    c.att_start(247);
    c.att_on_pdu(mtu_rsp[]);
    c.att_on_pdu(svc_rsp2[]);
    c.att_on_pdu(chr_rsp1[]);
    assert(c._att_phase == c.ATTPhase.failed);
}

unittest
{
    import router.iface.priority_queue : QueuedFrame;

    static final class TestRadio : BLEInterface
    {
        enum type_name = "ble-client-test-radio";
    nothrow @nogc:

        ~this() {}

        int connecting = -1;
        uint disconnects;
        MACAddress target;
        MACAddress disconnected;

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TestRadio, id, flags);
            startup();
            _state = State.running;
        }

        void open_link()
        {
            ubyte tag = cast(ubyte)connecting;
            connecting = -1;
            _queue.complete(tag, MessageState.complete);
        }

    protected:
        override bool submit_frame(QueuedFrame* frame)
        {
            ref f = frame.packet.hdr!BLEFrame;
            if (f.kind == BLEFrameKind.advert)
            {
                if (connecting >= 0)
                    return false;
                connecting = frame.tag;
                target = f.dst;
                return true;
            }
            if (f.kind == BLEFrameKind.control)
            {
                disconnected = f.dst;
                ++disconnects;
            }
            _queue.complete(frame.tag, MessageState.complete);
            return true;
        }

        override void abort_frame(ubyte tag)
        {
            if (connecting == tag)
                connecting = -1;
        }
    }

    static MACAddress station(ubyte n)
        => MACAddress(0x02, 0, 0, 0, 0, n);

    TestRadio radio = Collection!TestRadio().create("ble-client-test-radio");
    TestRadio other = Collection!TestRadio().create("ble-client-other-radio");
    BLEClient c = Collection!BLEClient().create("ble-client-test");
    scope (exit)
    {
        c.destroy();
        radio.destroy();
        other.destroy();
        Collection!BLEClient().update_all();
        Collection!BaseInterface().update_all();
    }

    void update()
    {
        Collection!BLEClient().update_all();
    }
    void open(bool seen)
    {
        update();
        assert(radio.connecting >= 0);
        radio.disconnects = other.disconnects = 0;
        radio.open_link();
        if (seen)
            update();
        assert(c._connected == seen);
    }
    void closed_once(MACAddress peer)
    {
        update();
        assert(radio.disconnects == 1 && radio.disconnected == peer && other.disconnects == 0);
    }

    // a pending attempt is cancelled on the radio that holds it
    c.iface = radio;
    c.peer = station(1);
    update();
    assert(radio.connecting >= 0 && radio.target == station(1));
    c.iface = other;
    update();
    assert(radio.connecting < 0 && other.connecting >= 0 && other.target == station(1));
    c.iface = radio;
    update();
    assert(radio.connecting >= 0 && other.connecting < 0);

    // an open link is closed once, on its own radio and peer, whether or not startup() has seen it
    static immutable bool[2] cases = [true, false];
    foreach (seen; cases)
    {
        open(seen);
        c.peer = station(2);
        closed_once(station(1));

        open(seen);
        c.iface = other;
        closed_once(station(2));

        c.iface = radio;
        open(seen);
        c.disabled = true;
        closed_once(station(2));

        c.disabled = false;
        c.peer = station(1);
    }
}
