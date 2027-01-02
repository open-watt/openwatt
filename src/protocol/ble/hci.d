module protocol.ble.hci;

version (ble):

import urt.array;
import urt.endian;
import urt.log;
import urt.map;
import urt.mem.alloc;
import urt.time;
import urt.util : min;

import urt.driver.ble_hci;

import manager;
import manager.collection;

import router.iface;
import router.iface.priority_queue;

import protocol.ble.att : answer_att_request;
import protocol.ble.iface;

nothrow @nogc:

version (unittest)
{
    enum bool has_host = true;
    enum uint links_max = 4;
}
else
{
    enum bool has_host = num_ble_hci > 0;
    enum uint links_max = ble_hci_links;
}

static if (has_host):


// A Bluetooth LE host for a radio that speaks HCI. It scans, advertises, and carries ATT packets over the
// connections it opens. It has no attributes of its own, so it closes a connection that another device opens.
//
// Nothing is queued for the controller except data. Each command follows from the state, one at a time.
abstract class HciBLEInterface : BLEInterface
{
nothrow @nogc:

    ~this() {}

    override void heartbeat(MonoTime now)
    {
        check_timeouts(now);
        if (_phase == Phase.failed)
            restart();
        else
        {
            static if (links_max > 0)
                start_waiting_connects(now);
            pump();
        }
        super.heartbeat(now);
    }

    override void service()
    {
        if (!_open)
            return;
        _servicing = true;
        const bool again = hci_service(&receive);
        _servicing = false;

        if (_phase != Phase.closed)
        {
            const HciState state = hci_state();
            if (state == HciState.failed)
                fail("the radio has failed");
            else if (_phase == Phase.starting && state == HciState.running)
            {
                _phase = Phase.setup;
                _credits = 1;
                static if (links_max > 0)
                {
                    _links = alloc_array!Link(links_max);
                    if (!_links)
                        fail("out of memory");
                }
            }
            account_drops();
            static if (links_max > 0)
                start_waiting_connects(getTime());
            pump();
            super.service();
        }
        schedule_deadline();

        if (_phase == Phase.failed && running)
            restart();
        else if (again)
        {
            import protocol.ble : BLEModule;
            get_module!BLEModule.request_service();
        }
    }

protected:

    // The radio, as urt.driver.ble_hci describes it.
    abstract bool hci_open();
    abstract bool hci_close();
    abstract HciState hci_state();
    abstract bool hci_send(const(ubyte)[] packet);
    abstract bool hci_service(scope HciReceive receive);

    MonoTime hci_deadline()
        => MonoTime.init;

    HciScanTime hci_scan_time(bool links_open)
        => HciScanTime.init;

    uint hci_take_drops()
        => 0;

    this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags)
    {
        super(type_info, id, flags);
    }

    override CompletionStatus startup()
    {
        if (!_open)
        {
            CompletionStatus s = super.startup();
            if (s != CompletionStatus.complete)
                return s;
            if (!hci_open())
            {
                log.error("could not open the radio");
                return CompletionStatus.error;
            }
            _open = true;
            _phase = Phase.starting;
            schedule_deadline();
        }
        check_timeouts(getTime());
        if (_phase == Phase.failed)
            return CompletionStatus.error;
        if (_phase != Phase.ready)
            return CompletionStatus.continue_;

        _want_scan = true;
        pump();
        log.info("BLE started on interface '", name, "'");
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        // whoever gets a packet may shut this down, while the radio is still passing it on
        if (_servicing)
            return CompletionStatus.continue_;
        if (_open)
        {
            _phase = Phase.closed;
            if (!hci_close())
                return CompletionStatus.continue_;
            _open = false;
            schedule_deadline();
        }

        super.shutdown();

        _command = Op.none;
        _credits = 0;
        _setup = 0;
        _drops = 0;
        _scanning = _want_scan = false;
        _scan_time = HciScanTime(0, 0);
        _addr_types.clear();
        static if (links_max > 0)
        {
            free(_links);
            _links = null;
            _waiting_connects.clear();
            _outgoing.clear();
            _sent = 0;
            _acl_credits = 0;
            _connect_tag = -1;
            _attempt = Attempt.none;
            _advertising = false;
            _adv_step = AdvStep.done;
            _guest = no_handle;
        }
        return CompletionStatus.complete;
    }

    final override bool submit_frame(QueuedFrame* frame)
    {
        static if (links_max > 0)
        {
            const BLEFrame f = frame.packet.hdr!BLEFrame;
            const ubyte tag = frame.tag;

            final switch (f.kind)
            {
                case BLEFrameKind.advert:
                    if (f.code == BLEAdvPDU.connect_ind)
                        return submit_connect(frame);
                    if (!set_advert(f.adv_type, cast(const(ubyte)[])frame.packet.data))
                        return false;
                    break;

                case BLEFrameKind.control:
                    if (f.code != BLEControl.disconnect)
                        return false;
                    if (BLESession* session = find_session_by_client(f.src))
                    {
                        log.info("disconnecting from ", session.peer);
                        destroy_session(session);
                    }
                    break;

                case BLEFrameKind.att:
                    if (!find_session_by_client(f.src))
                    {
                        log.warning("ATT send: no session for ", f.src);
                        return false;
                    }
                    _outgoing ~= tag;
                    send_data();
                    return true;
            }
            _queue.complete(tag, MessageState.complete);
            pump();
            return true;
        }
        else
            return false;
    }

    static if (links_max > 0)
    {
        final override bool can_connect() const
            => _connect_tag < 0;

        final override bool start_connect(QueuedFrame* frame)
        {
            if (!find_link(LinkState.free))
            {
                log.warning("no free link");
                return false;
            }
            _connect_tag = frame.tag;
            _connect_time = getTime();
            _attempts = 0;
            pump();
            return true;
        }

        final override void abort_frame(ubyte tag)
        {
            if (drop_waiting_connect(tag))
                return;
            if (tag == _connect_tag)
                cancel_connect();
            foreach (i, t; _outgoing[])
            {
                if (t != tag)
                    continue;
                _outgoing.remove(i);
                if (i == 0 && _sent)
                {
                    // the peer already has the start of it, and would take whatever follows for the rest
                    _sent = 0;
                    BLESession* session = find_session_by_client(_queue.find_in_flight(tag).packet.hdr!BLEFrame.src);
                    lose_session(_links[session.transport]);
                }
                break;
            }
            pump();
        }

        final override void transport_close(BLESession* session)
        {
            Link* link = &_links[session.transport];
            if (link.session is session)
            {
                link.session = null;
                if (link.state == LinkState.open)
                    link.state = LinkState.closing;
            }

            for (size_t i = 0; i < _outgoing.length; )
            {
                const ubyte tag = _outgoing[i];
                if (_queue.find_in_flight(tag).packet.hdr!BLEFrame.src != session.client)
                {
                    ++i;
                    continue;
                }
                retire_outgoing(i, MessageState.failed);
                i = 0; // the callback may have sent more
            }
        }
    }

private:

    enum Phase : ubyte
    {
        closed,
        starting,
        setup,
        ready,
        failed,
    }

    enum Duration command_timeout = 4.seconds;

    Phase _phase;
    bool _open;
    bool _servicing;
    bool _deadline_scheduled;

    Op _command;            // awaits its answer
    ubyte _credits;         // commands the controller will take
    ubyte _setup;           // steps done
    uint _drops;
    MonoTime _command_time;

    bool _want_scan;
    bool _scanning;
    HciScanTime _scan_time = HciScanTime(0, 0); // what the controller was last given

    Map!(MACAddress, ubyte) _addr_types; // LE address type by device, learnt from adverts

    void fail(const(char)[] reason)
    {
        if (_phase != Phase.failed)
            log.error(reason);
        _phase = Phase.failed;
    }

    void schedule_deadline()
    {
        if (_deadline_scheduled)
            g_app.cancel(&deadline_event);
        const MonoTime deadline = _open ? hci_deadline() : MonoTime.init;
        _deadline_scheduled = cast(bool)deadline;
        if (_deadline_scheduled)
            g_app.schedule(deadline, &deadline_event);
    }

    void deadline_event(MonoTime)
    {
        _deadline_scheduled = false;
        service();
    }

    void account_drops()
    {
        const uint dropped = _drops + hci_take_drops();
        _drops = 0;
        if (dropped == 0)
            return;
        _status.rx_dropped += dropped;
        mark_set!(typeof(this), "rx-dropped")();
        log.warning("dropped ", dropped, " received frame", dropped == 1 ? "" : "s");
    }

    void check_timeouts(MonoTime now)
    {
        if (_phase != Phase.setup && _phase != Phase.ready)
            return;
        if ((_command || !_credits) && now - _command_time > command_timeout)
            fail("the controller stopped answering");
        static if (links_max > 0)
        {
            foreach (ref link; _links)
            {
                if (link.state == LinkState.leaving && now - link.closed_time > close_timeout)
                    fail("the controller did not close a link");
            }
            if (_connect_tag >= 0 && now - _connect_time > connect_timeout)
            {
                log.warning("connection to ", connect_frame().dst, " timed out");
                const ubyte tag = cast(ubyte)_connect_tag;
                _connect_after = now + ble_scan_window;
                cancel_connect();
                _queue.complete(tag, MessageState.timeout);
            }
        }
    }

    // Sends what the state calls for, as far as the controller takes it.
    void pump()
    {
        if ((_phase == Phase.setup || _phase == Phase.ready) && !_command && _credits)
            send_command();
        static if (links_max > 0)
            send_data();
    }

    // A command that is refused for now is found again by the next pass, so state only changes with one that was sent.
    bool command(Op op, const(ubyte)[] parameters)
    {
        ubyte[4 + 32] p = void;
        p[0] = HciPacket.command;
        p[1 .. 3] = nativeToLittleEndian(ushort(op));
        p[3] = cast(ubyte)parameters.length;
        p[4 .. 4 + parameters.length] = parameters[];
        if (!hci_send(p[0 .. 4 + parameters.length]))
            return false;
        _command = op;
        --_credits;
        _command_time = getTime();
        return true;
    }

    void send_command()
    {
        if (_phase == Phase.setup)
        {
            // some controllers start with every event enabled, and then report connections in another form
            static immutable ubyte[8] events = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x1F, 0, 0x20];
            static immutable ubyte[8] le_events = [0x1B, 0, 0, 0, 0, 0, 0, 0];
            command(setup_steps[_setup], _setup == 0 ? events[] : _setup == 1 ? le_events[] : null);
            return;
        }

        static if (links_max > 0)
        {
            if (send_link_command())
                return;
            const bool connecting = _connect_tag >= 0 || _attempt;
        }
        else
            enum bool connecting = false;

        // scanning takes the air that a new link needs for its first packets
        const HciScanTime time = hci_scan_time(links_open());
        if (_scanning ? connecting || time != _scan_time : _want_scan && !connecting)
        {
            if (!_scanning && time != _scan_time)
            {
                ubyte[7] p = 0;
                p[0] = 1; // active
                p[1 .. 3] = nativeToLittleEndian(cast(ushort)(time.interval * 8 / 5));
                p[3 .. 5] = nativeToLittleEndian(cast(ushort)(time.window * 8 / 5));
                if (command(Op.le_scan_parameters, p[]))
                    _scan_time = time;
                return;
            }
            const ubyte[2] p = [!_scanning, 0];
            if (command(Op.le_scan_enable, p[]))
                _scanning = !_scanning;
            return;
        }

        static if (links_max > 0)
            send_other_command();
    }

    bool links_open() const
    {
        static if (links_max > 0)
        {
            foreach (ref link; _links)
            {
                if (link.state)
                    return true;
            }
        }
        return false;
    }

    // --- received packets ---

    void receive(const(ubyte)[] packet)
    {
        if (_phase != Phase.setup && _phase != Phase.ready)
            return;
        if (packet.length >= 3 && packet[0] == HciPacket.event)
            on_event(packet[1], packet[3 .. $]);
        else static if (links_max > 0)
        {
            if (packet.length >= 5 && packet[0] == HciPacket.acl)
                on_data(read16(packet, 1), packet[5 .. $]);
        }
    }

    void on_event(ubyte code, const(ubyte)[] p)
    {
        switch (code)
        {
            case 0x0E: // command complete
                if (p.length >= 4)
                {
                    _credits = p[0];
                    on_answer(read16(p, 1), p[3], p[4 .. $]);
                }
                else if (p.length >= 3)
                    _credits = p[0];
                break;

            case 0x0F: // command status
                if (p.length >= 4)
                {
                    _credits = p[1];
                    on_answer(read16(p, 2), p[0], null);
                }
                break;

            case 0x3E: // LE
                if (p.length >= 2 && p[0] == 0x02)
                    on_adverts(p[2 .. $]);
                else static if (links_max > 0)
                {
                    if (p.length >= 1)
                        on_link_event(p[0], p[1 .. $]);
                }
                break;

            default:
                static if (links_max > 0)
                {
                    if (code == 0x05 && p.length >= 4 && p[0] == 0)
                        on_disconnected(read16(p, 1), p[3]);
                    else if (code == 0x13 && p.length >= 1)
                        on_data_sent(p[1 .. $]);
                }
                break;
        }
    }

    void on_answer(ushort op, ubyte status, const(ubyte)[] result)
    {
        if (op == Op.none || op != _command)
            return;
        _command = Op.none;
        if (status && op != Op.le_cancel_connection) // which loses a race with the connection
            log.warningf("HCI command {0,04x} failed, status {1,02x}", op, status);

        if (_phase == Phase.setup)
        {
            if (status || !setup_step(result))
                fail("the controller could not be set up");
            return;
        }

        switch (op)
        {
            case Op.le_scan_enable:
                if (status)
                    _want_scan = _scanning = false;
                break;

            static if (links_max > 0)
            {
                case Op.le_adv_enable:
                    if (status)
                        _advertising = false;
                    break;

                case Op.le_create_connection:
                    if (status)
                        connect_ended();
                    break;

                case Op.le_read_features:
                    if (status)
                    {
                        foreach (ref link; _links)
                        {
                            if (link.state == LinkState.joining)
                                joined(link);
                        }
                    }
                    break;
            }

            default:
                break;
        }
    }

    bool setup_step(const(ubyte)[] result)
    {
        static if (links_max > 0)
        {
            // the sizes are shared with BR/EDR if LE has none of its own
            const bool own = at_step(Op.le_read_buffer_size);
            if (own || at_step(Op.read_buffer_size))
            {
                if (result.length < (own ? 3 : 7))
                    return false;
                const ushort size = read16(result, 0);
                _acl_credits = own ? result[2] : read16(result, 3);
                if (size && _acl_credits)
                {
                    _acl_size = min(size, acl_max);
                    _phase = Phase.ready;
                    return size >= 27;
                }
                if (!own)
                    return false;
            }
        }
        if (++_setup == setup_steps.length)
            _phase = Phase.ready;
        return true;
    }

    bool at_step(Op op) const pure
        => setup_steps[_setup] == op;

    void on_adverts(const(ubyte)[] reports)
    {
        // by the type HCI gives them
        static immutable BLEAdvPDU[5] types = [BLEAdvPDU.adv_ind, BLEAdvPDU.adv_direct_ind, BLEAdvPDU.adv_scan_ind,
                                               BLEAdvPDU.adv_nonconn_ind, BLEAdvPDU.scan_rsp];

        // type, address type, address, length, data, rssi
        while (reports.length >= 10 && reports.length >= 10 + reports[8])
        {
            const(ubyte)[] r = reports[0 .. 10 + reports[8]];
            reports = reports[r.length .. $];
            if (r[0] >= types.length)
                continue;

            StackPacket p;
            ref f = p.init!BLEFrame(r[9 .. $ - 1]);
            f.src = MACAddress(r[7], r[6], r[5], r[4], r[3], r[2]);
            f.dst = MACAddress.broadcast;
            f.kind = BLEFrameKind.advert;
            f.code = types[r[0]];
            f.rssi = r[$ - 1] == 127 ? -128 : cast(byte)r[$ - 1];

            // remember the LE address type for connectable devices; connecting needs it
            static if (links_max > 0)
            {
                if (f.code == BLEAdvPDU.adv_ind)
                {
                    if (_addr_types.length >= 256)
                        _addr_types.clear(); // crude bound; re-learnt from live adverts
                    _addr_types[f.src] = cast(ubyte)(r[1] & 1);
                }
            }

            on_incoming(&p.packet);
        }
    }

    // --- links ---

    static if (links_max > 0)
    {
        enum LinkState : ubyte
        {
            free,
            joining,    // the peer has not answered yet
            open,
            closing,    // to be disconnected
            leaving,    // the controller has been asked to disconnect it
        }

        // what the controller is doing about the connect request
        enum Attempt : ubyte
        {
            none,
            running,
            joining,
            cancelled,
            cancelling, // the controller has been asked to stop
        }

        enum AdvStep : ubyte
        {
            parameters,
            data,
            enable,
            done,
        }

        enum Channel : ubyte
        {
            att = 4,
            signalling = 5,
            security = 6,
        }

        struct Answer
        {
            ubyte length;
            ubyte[6] pdu;
        }

        struct Link
        {
            LinkState state;
            bool asked;         // for its features
            bool refuse_key;
            bool update;
            ushort handle;
            ushort in_flight;   // packets the controller holds
            MonoTime closed_time;
            BLESession* session;
            ubyte[8] parameters; // for the update
            Answer[3] answers;  // by channel; a peer waits for one before it asks again
            ubyte rx_used;
            ubyte[acl_max] rx;
        }

        enum ushort att_mtu_max = 247;
        enum ushort acl_max = att_mtu_max + 4;
        enum ushort no_handle = ushort.max;
        enum ubyte attempts_max = 5;
        enum Duration connect_timeout = 10.seconds;
        enum Duration close_timeout = 40.seconds; // longer than any supervision timeout

        Link[] _links; // kept out of the object, whose initial value is stored in flash

        ushort _acl_size;
        ushort _acl_credits;
        ushort _sent;           // bytes of the first outgoing packet, with its header
        Array!ubyte _outgoing;  // tags of the ATT packets that wait for the controller

        int _connect_tag = -1;
        MonoTime _connect_time;
        Attempt _attempt;
        ubyte _attempts;

        bool _advertising;
        AdvStep _adv_step = AdvStep.done;
        ubyte _adv_type;
        ubyte[32] _adv_data;    // starts with its length
        ushort _guest = no_handle; // a connection that another device opened
        bool _guest_leaving;

        ref const(BLEFrame) connect_frame()
            => _queue.find_in_flight(cast(ubyte)_connect_tag).packet.hdr!BLEFrame;

        Link* find_link(ushort handle)
        {
            foreach (ref link; _links)
            {
                if (link.state && link.handle == handle)
                    return &link;
            }
            return null;
        }

        Link* find_link(LinkState state)
        {
            foreach (ref link; _links)
            {
                if (link.state == state)
                    return &link;
            }
            return null;
        }

        // The controller may still be busy with it. The next request waits for that to end.
        void cancel_connect()
        {
            _connect_tag = -1;
            if (_attempt == Attempt.running)
                _attempt = Attempt.cancelled;
            else if (_attempt == Attempt.joining)
            {
                _attempt = Attempt.none;
                find_link(LinkState.joining).state = LinkState.closing;
            }
        }

        void connect_ended()
        {
            const bool wanted = _attempt == Attempt.running || _attempt == Attempt.joining;
            _attempt = Attempt.none;
            if (!wanted)
                return;
            log.error("connection to ", connect_frame().dst, " failed");
            const ubyte tag = cast(ubyte)_connect_tag;
            _connect_tag = -1;
            _queue.complete(tag, MessageState.failed);
        }

        void joined(ref Link link)
        {
            const BLEFrame f = connect_frame();
            const ubyte tag = cast(ubyte)_connect_tag;
            link.state = LinkState.open;
            link.session = add_session(f.src, f.dst, cast(uint)(&link - _links.ptr));
            _attempt = Attempt.none;
            _connect_tag = -1;
            log.info("connected to ", f.dst);
            _queue.complete(tag, MessageState.complete);
        }

        void lose_session(ref Link link)
        {
            BLESession* session = link.session;
            if (!session)
                return;
            const MACAddress client = session.client;
            log.info("disconnected from ", session.peer);
            destroy_session(session);

            StackPacket p;
            ref f = p.init!BLEFrame(null);
            f.src = _bd_addr;
            f.dst = client;
            f.kind = BLEFrameKind.control;
            f.code = BLEControl.disconnected;
            on_incoming(&p.packet);
        }

        bool set_advert(BLEAdvPDU type, const(ubyte)[] data)
        {
            switch (type)
            {
                case BLEAdvPDU.adv_ind:
                    _adv_type = 0;
                    break;
                case BLEAdvPDU.adv_scan_ind:
                    _adv_type = 2;
                    break;
                case BLEAdvPDU.adv_nonconn_ind:
                    _adv_type = 3;
                    break;
                default:
                    return false; // a directed advert names its peer, which the frame does not
            }
            if (data.length > 31)
                return false;
            _adv_data[] = 0;
            _adv_data[0] = cast(ubyte)data.length;
            _adv_data[1 .. 1 + data.length] = data[];
            _adv_step = AdvStep.parameters;
            return true;
        }

        // Returns whether there was one to send.
        bool send_link_command()
        {
            if (_attempt == Attempt.cancelled)
            {
                if (command(Op.le_cancel_connection, null))
                    _attempt = Attempt.cancelling;
                return true;
            }

            ubyte[14] p = 0;
            if (_guest != no_handle && !_guest_leaving)
            {
                p[0 .. 2] = nativeToLittleEndian(_guest);
                p[2] = reason_user_ended;
                _guest_leaving = command(Op.disconnect, p[0 .. 3]);
                return true;
            }

            foreach (ref link; _links)
            {
                p[0 .. 2] = nativeToLittleEndian(link.handle);
                if (link.state == LinkState.closing)
                {
                    p[2] = reason_user_ended;
                    if (command(Op.disconnect, p[0 .. 3]))
                    {
                        link.state = LinkState.leaving;
                        link.closed_time = getTime();
                    }
                }
                else if (link.state == LinkState.joining && !link.asked)
                    link.asked = command(Op.le_read_features, p[0 .. 2]);
                else if (link.refuse_key)
                    link.refuse_key = !command(Op.le_refuse_key, p[0 .. 2]);
                else if (link.update)
                {
                    p[2 .. 10] = link.parameters[];
                    link.update = !command(Op.le_update_connection, p[]);
                }
                else
                    continue;
                return true;
            }
            return false;
        }

        void send_other_command()
        {
            if (_connect_tag >= 0 && !_attempt)
            {
                // scan interval and window, filter, peer, own address type, connection interval from 7.5 to 30 ms, latency,
                // supervision timeout of 5 s, and events that may fill their interval
                static immutable ubyte[25] defaults = [0x10, 0, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                                       6, 0, 24, 0, 0, 0, 0xF4, 1, 10, 0, 46, 0];
                ubyte[25] p = defaults;
                const MACAddress peer = connect_frame().dst;
                if (const(ubyte)* type = peer in _addr_types)
                    p[5] = *type;
                foreach (i; 0 .. 6)
                    p[6 + i] = peer.b[5 - i];
                if (command(Op.le_create_connection, p[]))
                    _attempt = Attempt.running;
            }
            else if (_adv_step == AdvStep.done || _guest != no_handle)
                return;
            else if (_advertising)
            {
                // the controller takes a new advert only while it sends none
                static immutable ubyte[1] off = [0];
                if (command(Op.le_adv_enable, off[]))
                    _advertising = false;
            }
            else
            {
                bool sent;
                final switch (_adv_step)
                {
                    case AdvStep.parameters:
                        // every 100 ms, on all three channels
                        const ubyte[15] p = [160, 0, 160, 0, _adv_type, 0, 0, 0, 0, 0, 0, 0, 0, 7, 0];
                        sent = command(Op.le_adv_parameters, p[]);
                        break;
                    case AdvStep.data:
                        sent = command(Op.le_adv_data, _adv_data[]);
                        break;
                    case AdvStep.enable:
                        static immutable ubyte[1] on = [1];
                        sent = _advertising = command(Op.le_adv_enable, on[]);
                        break;
                    case AdvStep.done:
                        break;
                }
                if (sent)
                    _adv_step = cast(AdvStep)(_adv_step + 1);
            }
        }

        void on_link_event(ubyte code, const(ubyte)[] p)
        {
            if (code == 0x01 && p.length >= 18)
                on_connected(p);
            else if (code == 0x04 && p.length >= 3)
            {
                // a peer that isn't there leaves this to the disconnection, which follows
                Link* link = find_link(read16(p, 1) & 0xFFF);
                if (link && link.state == LinkState.joining && p[0] != reason_not_established)
                    joined(*link);
            }
            else if (code == 0x05 && p.length >= 2)
            {
                // the peer resumed encryption with a key this host never made
                if (Link* link = find_link(read16(p, 0) & 0xFFF))
                    link.refuse_key = true;
            }
        }

        void on_connected(const(ubyte)[] p)
        {
            const bool central = p[3] == 0;
            if (p[0])
            {
                if (central)
                    connect_ended();
                return;
            }
            const ushort handle = read16(p, 1) & 0xFFF;
            if (!central)
            {
                log.info("closing a connection that a device opened");
                _guest = handle;
                _guest_leaving = false;
                _advertising = false; // the controller stopped by itself
                if (_adv_step == AdvStep.done)
                    _adv_step = AdvStep.enable;
                return;
            }

            // one was free before the attempt, and nothing else takes them
            Link* link = find_link(LinkState.free);
            if (!link)
                return fail("the controller opened a link that was not asked for");
            const bool wanted = _attempt == Attempt.running;
            *link = Link.init;
            link.handle = handle;
            link.state = wanted ? LinkState.joining : LinkState.closing;
            _attempt = wanted ? Attempt.joining : Attempt.none;
        }

        void on_disconnected(ushort handle, ubyte reason)
        {
            handle &= 0xFFF;
            if (handle == _guest)
            {
                _guest = no_handle;
                return;
            }
            Link* link = find_link(handle);
            if (!link)
                return;
            _acl_credits += link.in_flight;
            const bool joining = link.state == LinkState.joining;
            link.state = LinkState.free;
            if (link.session)
                log.warningf("link lost, reason {0,02x}", reason);
            lose_session(*link);
            if (!joining)
                return;

            // The controller reports a link as soon as it has asked for one, and drops it when the peer misses the first six
            // events. That is common enough to try again.
            if (reason == reason_not_established && ++_attempts < attempts_max)
                _attempt = Attempt.none;
            else
                connect_ended();
        }

        // --- data ---

        void on_data_sent(const(ubyte)[] counts)
        {
            for (; counts.length >= 4; counts = counts[4 .. $])
            {
                if (Link* link = find_link(read16(counts, 0) & 0xFFF))
                {
                    const ushort n = min(read16(counts, 2), link.in_flight);
                    link.in_flight -= n;
                    _acl_credits += n;
                }
            }
        }

        void on_data(ushort header, const(ubyte)[] data)
        {
            Link* link = find_link(header & 0xFFF);
            if (!link || link.state > LinkState.open)
                return;
            const bool first = (header & 0x3000) != 0x1000;
            if (first)
                link.rx_used = 0;
            if (link.rx_used + data.length > link.rx.length || (!first && !link.rx_used))
            {
                link.rx_used = 0;
                ++_drops;
                return;
            }
            link.rx[link.rx_used .. link.rx_used + data.length] = data[];
            link.rx_used += data.length;
            if (link.rx_used < 4)
                return;
            const uint length = read16(link.rx[], 0);
            if (link.rx_used < 4 + length)
                return;
            link.rx_used = 0;
            if (length == 0)
                return;

            const(ubyte)[] pdu = link.rx[4 .. 4 + length];
            switch (read16(link.rx[], 2))
            {
                case Channel.att:
                    on_att(*link, pdu);
                    break;
                case Channel.signalling:
                    on_signal(*link, pdu);
                    break;
                case Channel.security:
                    // a pairing or security request; pairing is not supported
                    if (pdu[0] == 1 || pdu[0] == 11)
                    {
                        static immutable ubyte[2] refusal = [5, 5];
                        answer(*link, Channel.security, refusal[]);
                    }
                    break;
                default:
                    break;
            }
        }

        void on_att(ref Link link, const(ubyte)[] pdu)
        {
            // the peer may be an ATT client too, and drops the link if its requests go unanswered
            ubyte[5] rsp = void;
            const(ubyte)[] reply = answer_att_request(pdu, min(mtu, att_mtu_max), rsp);
            if (reply.length)
                return answer(link, Channel.att, reply);
            if (!link.session)
                return;

            StackPacket p;
            ref f = p.init!BLEFrame(pdu);
            f.src = link.session.peer;
            f.dst = link.session.client;
            f.kind = BLEFrameKind.att;
            f.code = pdu[0];
            on_incoming(&p.packet);
        }

        void on_signal(ref Link link, const(ubyte)[] p)
        {
            if (p.length < 4)
                return;
            if (p[0] == 0x12 && p.length >= 12) // connection parameter update request
            {
                const ushort low = read16(p, 4), high = read16(p, 6), latency = read16(p, 8), timeout = read16(p, 10);
                const bool valid = low >= 6 && low <= high && high <= 3200 && latency < 500 && timeout >= 10 &&
                                   timeout <= 3200 && timeout * 4 > (1 + latency) * high;
                const ubyte[6] rsp = [0x13, p[1], 2, 0, !valid, 0];
                answer(link, Channel.signalling, rsp[]);
                if (valid)
                {
                    link.parameters[] = p[4 .. 12];
                    link.update = true;
                }
            }
            else if (p[0] == 0x14 || p[0] == 0x17) // connection requests
            {
                const ubyte[6] reject = [0x01, p[1], 2, 0, 0, 0]; // command not understood
                answer(link, Channel.signalling, reject[]);
            }
        }

        void answer(ref Link link, Channel channel, const(ubyte)[] pdu)
        {
            Answer* a = &link.answers[channel - Channel.att];
            a.length = cast(ubyte)pdu.length;
            a.pdu[0 .. pdu.length] = pdu[];
        }

        void retire_outgoing(size_t i, MessageState state)
        {
            const ubyte tag = _outgoing[i];
            _outgoing.remove(i);
            if (i == 0)
                _sent = 0;
            _queue.complete(tag, state);
        }

        void send_data()
        {
            if (_phase != Phase.ready)
                return;
            while (_acl_credits)
            {
                // packets for one link must not mix, and an answer fits in one piece
                if (!_sent)
                {
                    foreach (ref link; _links)
                    {
                        if (link.state != LinkState.joining && link.state != LinkState.open)
                            continue;
                        foreach (i, ref a; link.answers)
                        {
                            if (!a.length)
                                continue;
                            if (!_acl_credits || !send_piece(link, cast(ubyte)(Channel.att + i), a.pdu[0 .. a.length]))
                                return;
                            a.length = 0;
                            _sent = 0;
                        }
                    }
                }
                if (_outgoing.empty || !_acl_credits)
                    return;

                const(Packet)* packet = _queue.find_in_flight(_outgoing[0]).packet;
                const(ubyte)[] pdu = cast(const(ubyte)[])packet.data;
                BLESession* session = find_session_by_client(packet.hdr!BLEFrame.src);
                if (!send_piece(_links[session.transport], Channel.att, pdu))
                    return;
                if (_sent == 4 + pdu.length)
                    retire_outgoing(0, MessageState.complete);
            }
        }

        bool send_piece(ref Link link, ubyte channel, const(ubyte)[] pdu)
        {
            const size_t n = min(4 + pdu.length - _sent, _acl_size);
            const ubyte[4] header = [pdu.length & 0xFF, cast(ubyte)(pdu.length >> 8), channel, 0];
            ubyte[5 + acl_max] p = void;
            p[0] = HciPacket.acl;
            p[1 .. 3] = nativeToLittleEndian(cast(ushort)(link.handle | (_sent ? 0x1000 : 0)));
            p[3 .. 5] = nativeToLittleEndian(cast(ushort)n);
            foreach (i; 0 .. n)
            {
                const size_t at = _sent + i;
                p[5 + i] = at < 4 ? header[at] : pdu[at - 4];
            }
            if (!hci_send(p[0 .. 5 + n]))
                return false;
            _sent += n;
            ++link.in_flight;
            --_acl_credits;
            return true;
        }
    }
}


private:

enum Op : ushort
{
    none = 0,
    disconnect = 0x0406,
    set_event_mask = 0x0C01,
    read_buffer_size = 0x1005,
    le_set_event_mask = 0x2001,
    le_read_buffer_size = 0x2002,
    le_adv_parameters = 0x2006,
    le_adv_data = 0x2008,
    le_adv_enable = 0x200A,
    le_scan_parameters = 0x200B,
    le_scan_enable = 0x200C,
    le_create_connection = 0x200D,
    le_cancel_connection = 0x200E,
    le_update_connection = 0x2013,
    le_read_features = 0x2016,
    le_refuse_key = 0x201B,
}

static if (links_max > 0)
    static immutable Op[4] setup_steps = [Op.set_event_mask, Op.le_set_event_mask, Op.le_read_buffer_size, Op.read_buffer_size];
else
    static immutable Op[2] setup_steps = [Op.set_event_mask, Op.le_set_event_mask];

enum ubyte reason_user_ended = 0x13;
enum ubyte reason_not_established = 0x3E;

ushort read16(const(ubyte)[] p, size_t at)
    => cast(ushort)(p[at] | p[at + 1] << 8);


version (unittest)
{
    // A controller that keeps what it is sent.
    final class TestHci : HciBLEInterface
    {
        enum type_name = "ble-hci-test-radio";
    nothrow @nogc:

        ~this() {}

        ubyte[64][32] sent;
        uint[32] sent_length;
        uint sent_count;
        bool full;
        HciState state = HciState.running;
        HciScanTime scan_time;
        const(ubyte)[] incoming;

        uint adverts, lost, answers;
        BLEFrame last_frame;
        ubyte[40] last_data;
        MessageState outcome;

        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TestHci, id, flags);
        }

        void start(ubyte acl_packets = 4)
        {
            _queue.init(4, 0, PCP.be, this);
            _open = true;
            _phase = Phase.starting;
            full = false;
            state = HciState.running;
            sent_count = adverts = lost = answers = 0;
            service();
            assert(op == Op.set_event_mask);
            complete(Op.set_event_mask);
            complete(Op.le_set_event_mask);
            complete(Op.le_read_buffer_size, 27, 0, acl_packets);
            assert(_phase == Phase.ready);
        }

        void stop()
        {
            assert(shutdown() == CompletionStatus.complete);
        }

        void feed(const(ubyte)[] packet...)
        {
            incoming = packet;
            service();
        }

        // command complete, or the status of one that reports its result later
        void complete(Op op, const(ubyte)[] result...)
        {
            ubyte[20] p = void;
            const ubyte[7] head = [4, 0x0E, cast(ubyte)(4 + result.length), 1, op & 0xFF, op >> 8, 0];
            p[0 .. 7] = head[];
            p[7 .. 7 + result.length] = result[];
            feed(p[0 .. 7 + result.length]);
        }

        void status(Op op, ubyte code = 0)
        {
            feed(4, 0x0F, 4, code, 1, op & 0xFF, op >> 8);
        }

        void connected(ubyte handle, ubyte role = 0, ubyte code = 0)
        {
            feed(4, 0x3E, 19, 1, code, handle, 0, role, 1, 5, 4, 3, 2, 1, 0xC0, 24, 0, 0, 0, 0xF4, 1, 0);
        }

        void disconnected(ubyte handle, ubyte reason)
        {
            feed(4, 0x05, 4, 0, handle, 0, reason);
        }

        void features(ubyte handle, ubyte code = 0)
        {
            feed(4, 0x3E, 12, 4, code, handle, 0, 1, 0, 0, 0, 0, 0, 0, 0);
        }

        void data(ubyte handle, ubyte channel, const(ubyte)[] pdu...)
        {
            ubyte[64] p = void;
            const n = cast(ubyte)pdu.length;
            const ubyte[9] head = [2, handle, 0x20, cast(ubyte)(n + 4), 0, n, 0, channel, 0];
            p[0 .. 9] = head[];
            p[9 .. 9 + n] = pdu[];
            feed(p[0 .. 9 + n]);
        }

        const(ubyte)[] last()
            => sent[sent_count - 1][0 .. sent_length[sent_count - 1]];

        uint waiting()
            => cast(uint)_waiting_connects.length;

        bool has_sessions()
            => !_sessions.empty;

        Op op()
            => last[0] == HciPacket.command ? cast(Op)read16(last, 1) : Op.none;

        int request(MACAddress client, MACAddress peer, BLEFrameKind kind, ubyte code, const(ubyte)[] payload = null)
        {
            StackPacket p;
            ref f = p.init!BLEFrame(payload);
            f.src = client;
            f.dst = peer;
            f.kind = kind;
            f.code = code;
            outcome = MessageState.queued;
            return transmit(&p.packet, &on_outcome);
        }

        int connect(ubyte client, ubyte peer = 5)
            => request(station(client), target(peer), BLEFrameKind.advert, BLEAdvPDU.connect_ind);

        // opens a link from station(client) to target(5)
        void join(ubyte client, ubyte handle)
        {
            assert(connect(client) >= 0 && op == Op.le_create_connection);
            status(Op.le_create_connection);
            connected(handle);
            assert(op == Op.le_read_features && last[4] == handle && outcome < MessageState.complete);
            status(Op.le_read_features);
            features(handle);
            assert(outcome == MessageState.complete && find_session_by_client(station(client)));
        }

        static MACAddress station(ubyte n)
            => MACAddress(0x02, 0, 0, 0, 0, n);

        static MACAddress target(ubyte n)
            => MACAddress(0xC0, 1, 2, 3, 4, n);

        void on_outcome(int, MessageState state)
        {
            outcome = state;
        }

        void listen()
        {
            PacketFilter filter;
            filter.type = PacketType.ble;
            subscribe(&on_frame, filter);
        }

        void on_frame(const(Packet)* p, BaseInterface, PacketDirection, void*)
        {
            last_frame = p.hdr!BLEFrame;
            const(ubyte)[] bytes = cast(const(ubyte)[])p.data;
            last_data[0 .. bytes.length] = bytes[];
            if (last_frame.kind == BLEFrameKind.advert)
                ++adverts;
            else if (last_frame.kind == BLEFrameKind.control)
                ++lost;
            else
                ++answers;
        }

    protected:

        override bool hci_open()
            => true;

        override bool hci_close()
            => true;

        override HciState hci_state()
            => state;

        override bool hci_send(const(ubyte)[] packet)
        {
            if (full)
                return false;
            sent[sent_count][0 .. packet.length] = packet[];
            sent_length[sent_count++] = cast(uint)packet.length;
            return true;
        }

        override bool hci_service(scope HciReceive receive)
        {
            const(ubyte)[] packet = incoming;
            incoming = null;
            if (packet.length)
                receive(packet);
            return false;
        }

        override HciScanTime hci_scan_time(bool)
            => scan_time;
    }

    TestHci test_radio()
    {
        import urt.mem;
        return alloc!TestHci(CID(1));
    }
}

unittest
{
    import urt.mem : free;

    TestHci r = test_radio();
    scope (exit) free(r);

    // a controller that refuses or mangles a step of the setup has failed
    foreach (failure; 0 .. 4)
    {
        r._open = true;
        r._phase = r.Phase.starting;
        r.sent_count = 0;
        r.service();
        if (failure == 0)
            r.status(Op.set_event_mask, 1);
        r.complete(Op.set_event_mask);
        if (failure == 1)
            r.status(Op.le_set_event_mask, 1);
        r.complete(Op.le_set_event_mask);
        if (failure == 2)
            r.complete(Op.le_read_buffer_size, 27);
        else if (failure == 3)
        {
            r.complete(Op.le_read_buffer_size, 0, 0, 0);
            assert(r.op == Op.read_buffer_size);
            r.complete(Op.read_buffer_size, 27, 0, 0, 0, 0, 0, 0);
        }
        assert(r._phase == r.Phase.failed);
        r.stop();
    }

    // one without LE buffers of its own shares them
    r._open = true;
    r._phase = r.Phase.starting;
    r.service();
    r.complete(Op.set_event_mask);
    r.complete(Op.le_set_event_mask);
    r.complete(Op.le_read_buffer_size, 0, 0, 0);
    r.complete(Op.read_buffer_size, 0xFD, 3, 0, 9, 0, 0, 0);
    assert(r._phase == r.Phase.ready && r._acl_size == r.acl_max && r._acl_credits == 9);
    r.stop();

    // one that stops answering has failed, as has a radio that says so
    r.start();
    r._want_scan = true;
    r.pump();
    r.check_timeouts(getTime());
    assert(r._phase == r.Phase.ready);
    r.check_timeouts(getTime() + 5.seconds);
    assert(r._phase == r.Phase.failed);
    r.stop();
    r.start();
    r.state = HciState.failed;
    r.service();
    assert(r._phase == r.Phase.failed);
    r.stop();
}

unittest
{
    import urt.mem : free;

    TestHci r = test_radio();
    scope (exit) free(r);
    r.start();
    r.listen();

    // the scan takes its times from the radio, and restarts to change them
    r._want_scan = true;
    r.pump();
    assert(r.op == Op.le_scan_parameters && r.last[4] == 1 && read16(r.last, 5) == 160 && read16(r.last, 7) == 80);
    r.complete(Op.le_scan_parameters);
    assert(r.op == Op.le_scan_enable && r.last[4] == 1);
    r.complete(Op.le_scan_enable);
    const uint before = r.sent_count;
    r.service();
    assert(r.sent_count == before);
    r.scan_time = HciScanTime(130, 30);
    r.service();
    assert(r.op == Op.le_scan_enable && r.last[4] == 0);
    r.complete(Op.le_scan_enable);
    assert(r.op == Op.le_scan_parameters && read16(r.last, 5) == 208 && read16(r.last, 7) == 48);
    r.complete(Op.le_scan_parameters);
    r.complete(Op.le_scan_enable);

    // two reports in one packet
    r.feed(4, 0x3E, 24, 2, 2,
           0, 1, 1, 2, 3, 4, 5, 0xC6, 2, 0xAA, 0xBB, 0xD0,
           4, 0, 9, 2, 3, 4, 5, 6, 0, 127);
    assert(r.adverts == 2 && r.last_frame.code == BLEAdvPDU.scan_rsp && r.last_frame.rssi == -128);
    assert(r._addr_types.length == 1 && r._addr_types[MACAddress(0xC6, 5, 4, 3, 2, 1)] == 1);
    r.feed(4, 0x3E, 12, 2, 1, 0, 1, 1, 2, 3, 4, 5, 0xC6, 9, 0);
    assert(r.adverts == 2);

    // a connection attempt pauses the scan, and its end resumes it
    r._addr_types[TestHci.target(5)] = ubyte(1);
    const int tag = r.connect(1);
    assert(tag >= 0 && r.op == Op.le_scan_enable && r.last[4] == 0);
    const int second = r.connect(2);
    assert(r.waiting == 1 && r.outcome < MessageState.complete);
    r.abort(second);
    assert(r.waiting == 0 && r.outcome == MessageState.aborted);
    r.complete(Op.le_scan_enable);
    assert(r.op == Op.le_create_connection && r.last[9] == 1 && r.last[10] == 5 && r.last[15] == 0xC0);
    r.status(Op.le_create_connection);
    r.abort(tag);
    assert(r.op == Op.le_cancel_connection);
    r.complete(Op.le_cancel_connection);
    r.connected(0, 0, 2);
    assert(r.op == Op.le_scan_enable && r.last[4] == 1);
    r.complete(Op.le_scan_enable);

    // a link the peer never joined is asked for again, up to the limit, with the scan still paused
    r.connect(1);
    r.complete(Op.le_scan_enable);
    foreach (i; 0 .. r.attempts_max)
    {
        assert(r.outcome < MessageState.complete);
        r.status(Op.le_create_connection);
        r.connected(0x40);
        assert(r.op == Op.le_read_features);
        r.status(Op.le_read_features);
        r.features(0x40, 0x3E);
        r.disconnected(0x40, 0x3E);
        assert(r.op == (i + 1 < r.attempts_max ? Op.le_create_connection : Op.le_scan_enable));
    }
    assert(r.outcome == MessageState.failed);
    r.stop();
}

unittest
{
    import urt.mem : free;

    TestHci r = test_radio();
    scope (exit) free(r);
    r.start();
    r.listen();
    const MACAddress client = TestHci.station(1), peer = TestHci.target(5);
    r.join(1, 0x40);

    // ATT passes both ways as it is, and a long packet travels in pieces
    static immutable ubyte[3] read = [ATTOpcode.read_req, 7, 0];
    r.request(client, peer, BLEFrameKind.att, read[0], read[]);
    static immutable ubyte[12] on_air = [2, 0x40, 0, 7, 0, 3, 0, 4, 0, ATTOpcode.read_req, 7, 0];
    assert(r.last == on_air[] && r.outcome == MessageState.complete);
    r.data(0x40, 4, ATTOpcode.read_rsp, 42);
    assert(r.answers == 1 && r.last_frame.src == peer && r.last_frame.dst == client && r.last_data[1] == 42);

    ubyte[40] write = 9;
    write[0] = ATTOpcode.write_req;
    const uint before = r.sent_count;
    r.request(client, peer, BLEFrameKind.att, write[0], write[]);
    assert(r.sent_count == before + 2 && r.last[2] == 0x10 && r.last[3] == 17 && r.outcome == MessageState.complete);

    // the controller holds three packets, and takes one more
    r.request(client, peer, BLEFrameKind.att, write[0], write[]);
    assert(r.sent_count == before + 3 && r.outcome == MessageState.in_flight);

    // the peer's request is answered between packets
    r.data(0x40, 4, ATTOpcode.read_by_type_req, 1, 0, 0xFF, 0xFF, 3, 0x28);
    assert(r.sent_count == before + 3 && r.answers == 1);
    r.feed(4, 0x13, 5, 1, 0x40, 0, 2, 0);
    assert(r.sent_count == before + 5 && r.outcome == MessageState.complete);
    assert(r.sent[before + 3][2] == 0x10 && r.last[9] == ATTOpcode.error_rsp && r.last[13] == 0x0A);
    r.feed(4, 0x13, 5, 1, 0x40, 0, 4, 0);

    // pairing is refused, and new connection parameters are passed on
    r.data(0x40, 6, 11, 1);
    assert(r.last[7] == 6 && r.last[9] == 5);
    r.sent_count = 0;
    r.data(0x40, 5, 0x12, 3, 8, 0, 6, 0, 12, 0, 0, 0, 100, 0);
    assert(r.sent_count == 2 && read16(r.sent[0][], 1) == Op.le_update_connection && r.sent[0][6] == 6);
    assert(r.last[9] == 0x13 && r.last[10] == 3 && r.last[13] == 0);
    r.status(Op.le_update_connection);
    r.feed(4, 0x3E, 13, 5, 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    assert(r.op == Op.le_refuse_key && r.last[4] == 0x40);
    r.complete(Op.le_refuse_key);

    // a link that is lost fails what waits for it, and the next one with its handle does not get it
    r.full = true;
    r.request(client, peer, BLEFrameKind.att, write[0], write[]);
    assert(r.outcome == MessageState.in_flight);
    r.disconnected(0x40, 8);
    assert(r.outcome == MessageState.failed && r.lost == 1 && r.last_frame.dst == client);
    assert(!r.find_session_by_client(client) && r._acl_credits == 4 && r._outgoing.empty);
    r.full = false;
    r.join(2, 0x40);
    const uint joined = r.sent_count;
    r.service();
    assert(r.sent_count == joined);

    // aborting a packet whose start is out closes the link
    r._acl_credits = 1;
    const int tag = r.request(TestHci.station(2), peer, BLEFrameKind.att, write[0], write[]);
    r.abort(tag);
    assert(r.op == Op.disconnect && r.last[4] == 0x40 && r.last[6] == 0x13 && r.lost == 2);
    r.status(Op.disconnect);
    r.check_timeouts(getTime());
    assert(r._phase == r.Phase.ready);
    r.check_timeouts(getTime() + 41.seconds);
    assert(r._phase == r.Phase.failed);
    r.stop();
}

unittest
{
    import urt.mem : free;

    TestHci r = test_radio();
    scope (exit) free(r);
    r.start();
    r.listen();

    // a cancelled attempt that connects anyway is closed unreported, and the next one waits for the cancel
    const int tag = r.connect(1);
    r.status(Op.le_create_connection);
    r.abort(tag);
    assert(r.op == Op.le_cancel_connection && r.connect(2, 6) >= 0);
    r.complete(Op.le_cancel_connection);
    assert(r.op == Op.le_cancel_connection);
    r.connected(0x41);
    assert(r.op == Op.disconnect && r.last[4] == 0x41);
    r.status(Op.disconnect);
    assert(r.op == Op.le_create_connection && r.last[10] == 6);
    r.status(Op.le_create_connection);
    r.disconnected(0x41, 0x16);
    assert(r.outcome < MessageState.complete);

    // the same while the peer has yet to answer
    r.connected(0x40);
    r.status(Op.le_read_features);
    r.abort(r._connect_tag);
    assert(r.op == Op.disconnect && r.last[4] == 0x40);
    r.status(Op.disconnect);
    r.features(0x40);
    r.disconnected(0x40, 0x3E);
    assert(!r.has_sessions && r._attempt == r.Attempt.none && r._connect_tag < 0);

    // a second client waits for the attempt to end, and then takes its turn
    r.connect(1);
    r.status(Op.le_create_connection);
    r.connect(2, 6);
    assert(r.waiting == 1);
    r.connected(0x40);
    r.status(Op.le_read_features);
    r.features(0x40);
    assert(r.waiting == 0 && r.op == Op.le_create_connection && r.last[10] == 6);

    // an attempt that takes too long is given up, and the next one waits for a scan
    r.status(Op.le_create_connection);
    const MonoTime late = getTime() + 11.seconds;
    r.check_timeouts(late);
    assert(r.outcome == MessageState.timeout);
    r.pump();
    assert(r.op == Op.le_cancel_connection);
    r.complete(Op.le_cancel_connection);
    r.connected(0, 0, 2);
    const uint idle = r.sent_count;
    const int next = r.connect(2, 6);
    r.service();
    assert(r.sent_count == idle && r.waiting == 1);
    r.heartbeat(late + ble_scan_window);
    assert(r.op == Op.le_create_connection && r.waiting == 0);
    r.status(Op.le_create_connection);
    r.abort(next);
    r.complete(Op.le_cancel_connection);
    r.connected(0, 0, 2);

    // closing the link of a client
    r.request(TestHci.station(1), TestHci.target(5), BLEFrameKind.control, BLEControl.disconnect);
    assert(r.op == Op.disconnect && r.outcome == MessageState.complete && !r.has_sessions);
    r.status(Op.disconnect);
    r.disconnected(0x40, 0x16);
    assert(r.lost == 0);

    // each kind of advert is sent as asked, a new one replaces it, and a full radio loses nothing
    static immutable ubyte[3] flags = [2, 1, 6];
    static immutable BLEAdvPDU[3] kinds = [BLEAdvPDU.adv_ind, BLEAdvPDU.adv_scan_ind, BLEAdvPDU.adv_nonconn_ind];
    static immutable ubyte[3] types = [0, 2, 3];
    foreach (i, kind; kinds)
    {
        r.sent_count = 1;
        r.full = true;
        r.request(TestHci.station(1), MACAddress.broadcast, BLEFrameKind.advert, kind, flags[]);
        assert(r.outcome == MessageState.complete && r.sent_count == 1);
        r.full = false;
        r.service();
        if (i != 0)
        {
            assert(r.op == Op.le_adv_enable && r.last[4] == 0);
            r.complete(Op.le_adv_enable);
        }
        assert(r.op == Op.le_adv_parameters && r.last[8] == types[i] && r.last[17] == 7);
        r.complete(Op.le_adv_parameters);
        assert(r.op == Op.le_adv_data && r.last[4] == 3 && r.last[7] == 6);
        r.complete(Op.le_adv_data);
        assert(r.op == Op.le_adv_enable && r.last[4] == 1);
        r.complete(Op.le_adv_enable);
    }
    r.request(TestHci.station(1), MACAddress.broadcast, BLEFrameKind.advert, BLEAdvPDU.adv_direct_ind, flags[]);
    assert(r.outcome == MessageState.failed);

    // a device that connects is turned away, and the adverts go on
    r.connected(0x42, 1);
    assert(r.op == Op.disconnect && r.last[4] == 0x42);
    r.status(Op.disconnect);
    r.disconnected(0x42, 0x16);
    assert(r.op == Op.le_adv_enable && r.last[4] == 1);
    r.stop();
}
