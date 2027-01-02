module driver.linux.ble;

version (linux):
version (ble):

// BLEInterface backed by the linux kernel bluetooth stack, with no BlueZ
// userspace dependency. The kernel MGMT API (HCI control channel) provides
// adapter enumeration/hotplug, power, LE discovery and advertising; the ATT
// data plane rides per-connection L2CAP sockets (CID 4).
//
// The module owns one global MGMT socket (the same interface bluetoothd
// uses). All sockets are serviced event-driven via driver.linux.fdwatch.
// A running bluetoothd would fight us for the adapter, so interface startup
// refuses while one is detected -- the state machine's backoff retry means
// stopping bluetoothd brings the interface up automatically.

import urt.array;
import urt.endian;
import urt.log;
import urt.map;
import urt.mem.temp;
import urt.string;
import urt.time;
import urt.util : min;

import manager;
import manager.collection;
import manager.console;
import manager.plugin;

import driver.linux.fdwatch;

import router.iface;
import router.iface.priority_queue;

import protocol.ble.att : answer_att_request;
import protocol.ble.iface;

import urt.internal.sys.posix;

nothrow @nogc:


final class LinuxBLEInterface : BLEInterface
{
    alias Properties = AliasSeq!(Prop!("hci-index", hci_index));
nothrow @nogc:

    ~this() {}

    enum type_name = "ble";
    enum path = "/interface/ble";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!LinuxBLEInterface, id, flags);
    }

    // Properties...

    final ushort hci_index() const pure
        => _index;
    final void hci_index(ushort value)
    {
        if (_index == value)
            return;
        _index = value;
        mark_set!(typeof(this), "hci-index")();
        restart();
    }

    override const(char)[] status_message() const
    {
        if (_conflict)
            return "BLE adapter is managed by another host (bluetoothd)";
        return super.status_message();
    }

    override void heartbeat(MonoTime now)
    {
        if (_connect_tag >= 0)
            expire_pending_connect(now);
        start_waiting_connects(now);
        super.heartbeat(now);
    }

protected:

    override bool validate() const
        => _index != mgmt_index_none;

    override CompletionStatus startup()
    {
        LinuxBLEModule* m = get_module!LinuxBLEModule;
        if (!m.mgmt_available)
        {
            log.error("BLE management socket unavailable");
            return CompletionStatus.error;
        }

        _conflict = bluetoothd_running();
        if (_conflict)
        {
            log.warning("bluetoothd is running; refusing to claim hci", _index);
            return CompletionStatus.error;
        }

        CompletionStatus s = super.startup();
        if (s != CompletionStatus.complete)
            return s;

        if (!_info_valid)
        {
            if (!_info_requested)
            {
                _info_requested = true;
                m.cmd_read_info(_index);
            }
            return CompletionStatus.continue_;
        }

        if (!_powered)
        {
            if (!_power_requested)
            {
                _power_requested = true;
                m.cmd_set_powered(_index, true);
            }
            return CompletionStatus.continue_;
        }

        if (!_discovering)
        {
            _discovering = true;
            m.cmd_start_discovery(_index);
        }

        log.info("BLE started on interface '", name, "' (hci", _index, ")");
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        if (_connect_fd >= 0)
            close(_connect_fd);
        clear_pending_connect();
        _waiting_connects.clear();

        LinuxBLEModule* m = get_module!LinuxBLEModule;
        if (m.mgmt_available)
        {
            if (_discovering)
                m.cmd_stop_discovery(_index);
            if (_adv_instances.length > 0)
                m.cmd_remove_advertising(_index, 0); // 0 = all instances
        }

        _info_requested = false;
        _power_requested = false;
        _discovering = false;
        _scan_paused = false;
        _addr_types.clear();
        _adv_instances.clear();
        _next_adv_instance = 1;

        CompletionStatus s = super.shutdown();
        fd_watch_changed();
        return s;
    }

    override bool submit_frame(QueuedFrame* frame)
    {
        ref f = frame.packet.hdr!BLEFrame;

        final switch (f.kind)
        {
            case BLEFrameKind.advert:
                switch (f.code)
                {
                    case BLEAdvPDU.adv_ind:
                    case BLEAdvPDU.adv_nonconn_ind:
                    case BLEAdvPDU.adv_scan_ind:
                    case BLEAdvPDU.adv_direct_ind:
                        return submit_advert(frame, f);
                    case BLEAdvPDU.connect_ind:
                        return submit_connect(frame, f);
                    default:
                        return false;
                }

            case BLEFrameKind.control:
                if (f.code == BLEControl.disconnect)
                {
                    auto session = find_session_by_client(f.src);
                    if (session !is null)
                    {
                        log.info("disconnecting from ", session.peer);
                        destroy_session(session);
                    }
                    _queue.complete(frame.tag, MessageState.complete);
                    return true;
                }
                return false;

            case BLEFrameKind.att:
            {
                auto session = find_session_by_client(f.src);
                if (session is null)
                {
                    log.warning("ATT send: no session for ", f.src);
                    return false;
                }

                const(ubyte)[] pdu = cast(const(ubyte)[])frame.packet.data;
                ptrdiff_t n = .send(session_fd(session), pdu.ptr, pdu.length, 0);
                if (n != pdu.length)
                {
                    log.warning("ATT send failed: errno=", last_errno());
                    return false;
                }
                _queue.complete(frame.tag, MessageState.complete);
                return true;
            }
        }
    }

    override void transport_close(BLESession* session)
    {
        if (session.transport != uint.max)
        {
            _unsent_answers.remove(session.transport);
            close(session_fd(session));
            session.transport = uint.max;
            fd_watch_changed();
        }
    }

    override void abort_frame(ubyte tag)
    {
        if (_connect_tag == tag)
            close_pending_connect();
        foreach (i, waiting; _waiting_connects[])
        {
            if (waiting == tag)
            {
                remove_waiting_connect(i);
                break;
            }
        }
    }

package:

    ushort _index = mgmt_index_none;
    MACAddress _bdaddr;
    bool _conflict;
    bool _info_valid;
    bool _info_requested;
    bool _powered;
    bool _power_requested;
    bool _discovering;
    bool _scan_paused;

    // pending outbound connection (one at a time, like the builtin backend)
    int _connect_fd = -1; // none between tries
    int _connect_tag = -1;
    sockaddr_l2 _connect_addr;
    MACAddress _connect_client;
    MACAddress _connect_peer;

    Map!(MACAddress, ubyte) _addr_types; // LE address type by device, learnt from adverts

    enum max_adv_instances = 4; // conservative; kernel exposes the real limit via Read Adv Features
    Map!(MACAddress, ubyte) _adv_instances;
    ubyte _next_adv_instance = 1;

    // socket servicing entry, driven by the fdwatch waiter via the module
    void service_sockets()
    {
        pump_pending_connect();
        pump_sessions();
        cleanup_dead_sessions();
    }

    void append_watch(ref Array!pollfd fds)
    {
        if (_connect_fd >= 0)
            fds ~= pollfd(_connect_fd, POLLOUT);
        foreach (session; _sessions[])
        {
            if (session.active && session.transport != uint.max)
                fds ~= pollfd(session_fd(session), session.transport in _unsent_answers ? POLLOUT : POLLIN);
        }
    }

    void on_controller_info(ref const MgmtControllerInfo info)
    {
        _info_valid = true;
        _powered = (info.current_settings & mgmt_setting_powered) != 0;

        // bdaddr is wire (little-endian) byte order; MAC display order is reversed.
        // NOTE: the interface keeps its generated fabric mac (same policy as
        // ethernet/wifi); the radio address is kept for when we need it.
        _bdaddr = MACAddress(info.bdaddr[5], info.bdaddr[4], info.bdaddr[3],
                             info.bdaddr[2], info.bdaddr[1], info.bdaddr[0]);
    }

    void on_new_settings(uint settings)
    {
        bool powered = (settings & mgmt_setting_powered) != 0;
        if (_powered && !powered && running)
        {
            log.warning("adapter powered off");
            restart();
        }
        _powered = powered;
    }

    void on_discovering(bool discovering)
    {
        // kernel discovery sessions time out; re-arm to scan continuously
        // (unless paused while a connection attempt is in flight)
        if (!discovering && running && _discovering && !_scan_paused)
            get_module!LinuxBLEModule.cmd_start_discovery(_index);
    }

    void on_device_found(ref const MgmtDeviceFound ev, const(ubyte)[] eir)
    {
        if (!running)
            return;
        if (ev.addr_type == 0) // BR/EDR
            return;

        StackPacket p;
        ref f = p.init!BLEFrame(eir);
        f.src = MACAddress(ev.addr[5], ev.addr[4], ev.addr[3],
                           ev.addr[2], ev.addr[1], ev.addr[0]);
        f.dst = MACAddress.broadcast;

        // remember the LE address type for connectable devices; connecting needs it
        if (!(ev.flags & mgmt_dev_found_not_connectable))
        {
            if (_addr_types.length >= 256)
                _addr_types.clear(); // crude bound; re-learnt from live adverts
            _addr_types[f.src] = ev.addr_type;
        }
        f.kind = BLEFrameKind.advert;
        if (ev.flags & mgmt_dev_found_scan_rsp)
            f.code = BLEAdvPDU.scan_rsp;
        else if (ev.flags & mgmt_dev_found_not_connectable)
            f.code = BLEAdvPDU.adv_nonconn_ind;
        else
            f.code = BLEAdvPDU.adv_ind;
        f.rssi = ev.rssi;

        on_incoming(&p.packet);
    }

private:

    enum Duration pending_connect_timeout = 10.seconds;
    enum Duration scan_window = 10.seconds; // the radio can't scan while connecting; hear advertisers between timeouts
    enum Duration connect_retry_delay = 50.msecs; // the kernel refuses a new link until it has cleared the failed one
    enum max_waiting_connects = 32;
    MonoTime _connect_time;
    MonoTime _connect_after;
    Array!ubyte _waiting_connects; // tags, in the order they start

    struct Answer
    {
        ubyte[5] pdu;
        ubyte length;
    }
    Map!(uint, Answer) _unsent_answers; // by transport; nothing more is read from it until the answer goes

    version (unittest)
    {
        int function(ref const sockaddr_l2 addr) nothrow @nogc _test_connect; // stands in for the kernel; returns errno

        ref PriorityPacketQueue test_queue()
            => _queue;
    }

    int session_fd(const BLESession* session) const pure
        => cast(int)session.transport;

    static ubyte[6] mac_to_bdaddr(MACAddress m) pure
    {
        // bdaddr_t is wire (little-endian) byte order; MAC display order reversed
        ubyte[6] b = [m.b[5], m.b[4], m.b[3], m.b[2], m.b[1], m.b[0]];
        return b;
    }

    bool submit_advert(QueuedFrame* frame, ref BLEFrame f)
    {
        const(ubyte)[] adv_data = cast(const(ubyte)[])frame.packet.data;
        if (adv_data.length > 31)
            return false;

        ubyte instance;
        if (ubyte* pi = f.src in _adv_instances)
            instance = *pi; // re-adding the same instance updates it
        else
        {
            if (_next_adv_instance > max_adv_instances)
            {
                log.warning("out of advertising instances");
                return false;
            }
            instance = _next_adv_instance++;
            _adv_instances[f.src] = instance;
        }

        bool connectable = f.code == BLEAdvPDU.adv_ind || f.code == BLEAdvPDU.adv_direct_ind;
        get_module!LinuxBLEModule.cmd_add_advertising(_index, instance, connectable, adv_data);

        register_adv_source(f.src, f.src);
        _queue.complete(frame.tag, MessageState.complete);
        return true;
    }

    // Active discovery fights LE Create Connection in the kernel; pause the
    // scan while a connection attempt is in flight.
    void pause_scanning()
    {
        if (_scan_paused)
            return;
        _scan_paused = true;
        if (_discovering)
            get_module!LinuxBLEModule.cmd_stop_discovery(_index);
    }

    void resume_scanning()
    {
        if (!_scan_paused)
            return;
        _scan_paused = false;
        if (running && _discovering)
            get_module!LinuxBLEModule.cmd_start_discovery(_index);
    }

    bool can_connect(MonoTime now) const pure
        => _connect_tag < 0 && now >= _connect_after;

    bool submit_connect(QueuedFrame* frame, ref BLEFrame f)
    {
        if (_waiting_connects.empty && can_connect(getTime()))
            return start_connect(frame, f);
        if (_waiting_connects.length >= max_waiting_connects || max_in_flight + _waiting_connects.length >= PriorityPacketQueue.max_slots)
        {
            log.warning("too many connections waiting");
            return false;
        }
        _waiting_connects ~= frame.tag;
        update_capacity();
        return true;
    }

    void start_waiting_connects(MonoTime now)
    {
        while (!_waiting_connects.empty && can_connect(now))
        {
            QueuedFrame* frame = _queue.find_in_flight(_waiting_connects[0]);
            remove_waiting_connect(0);
            if (!start_connect(frame, frame.packet.hdr!BLEFrame))
                _queue.complete(frame.tag, MessageState.failed);
        }
    }

    void remove_waiting_connect(size_t i)
    {
        _waiting_connects.remove(i);
        update_capacity();
    }

    // a waiting connect isn't on the air, so it doesn't use a slot
    void update_capacity()
    {
        _queue.set_capacity(cast(ubyte)min(max_in_flight + _waiting_connects.length, ubyte.max));
    }

    int open_l2cap()
    {
        version (unittest)
        {
            enum af_unix = 1;
            if (_test_connect)
                return socket(af_unix, sock_seqpacket | sock_nonblock, 0);
        }

        int fd = socket(af_bluetooth, sock_seqpacket | sock_nonblock, btproto_l2cap);
        if (fd < 0)
        {
            log.error("L2CAP socket failed: errno=", last_errno());
            return -1;
        }

        // bind to this adapter so multi-adapter hosts route correctly
        sockaddr_l2 src;
        src.l2_family = af_bluetooth;
        src.l2_cid = att_cid;
        src.l2_bdaddr = mac_to_bdaddr(_bdaddr);
        src.l2_bdaddr_type = bdaddr_le_public;
        if (bind(fd, &src, sockaddr_l2.sizeof) < 0)
        {
            log.error("L2CAP bind failed: errno=", last_errno());
            close(fd);
            return -1;
        }

        // raise the L2CAP rx MTU before connect or the kernel clamps inbound
        // PDUs to the 23-byte default
        ushort rx_mtu = 517;
        setsockopt(fd, sol_bluetooth, bt_rcvmtu, &rx_mtu, rx_mtu.sizeof);
        return fd;
    }

    int connect_l2cap(int fd, ref const sockaddr_l2 addr)
    {
        version (unittest)
        {
            if (_test_connect)
                return _test_connect(addr);
        }
        if (connect(fd, &addr, sockaddr_l2.sizeof) == 0)
            return 0;
        int e = last_errno();
        if (e == EINVAL_)
        {
            // all connect() says once an attempt has failed; the reason is in SO_ERROR
            int reason;
            uint len = reason.sizeof;
            if (getsockopt(fd, sol_socket, so_error, &reason, &len) == 0 && reason != 0)
                return reason;
        }
        return e;
    }

    int open_connect(ref const sockaddr_l2 dst)
    {
        int fd = open_l2cap();
        if (fd < 0)
            return -1;

        int e = connect_l2cap(fd, dst);
        if (e != 0 && e != EINPROGRESS_)
        {
            log.error("L2CAP connect failed: errno=", e);
            close(fd);
            return -1;
        }
        return fd;
    }

    bool start_connect(QueuedFrame* frame, ref BLEFrame f)
    {
        ubyte* peer_type = f.dst in _addr_types;

        sockaddr_l2 dst;
        dst.l2_family = af_bluetooth;
        dst.l2_cid = att_cid;
        dst.l2_bdaddr = mac_to_bdaddr(f.dst);
        dst.l2_bdaddr_type = peer_type ? *peer_type : bdaddr_le_public;

        int fd = open_connect(dst);
        if (fd < 0)
            return false;

        pause_scanning();

        _connect_fd = fd;
        _connect_tag = frame.tag;
        _connect_time = getTime();
        _connect_addr = dst;
        _connect_client = f.src;
        _connect_peer = f.dst;

        fd_watch_changed();
        return true;
    }

    void pump_pending_connect()
    {
        if (_connect_fd < 0)
            return;

        // re-issuing connect() reports async completion without poll():
        // EISCONN/0 = established, EALREADY/EINPROGRESS = still going
        int e = connect_l2cap(_connect_fd, _connect_addr);
        if (e == 0 || e == EISCONN_)
        {
            auto session = add_session(_connect_client, _connect_peer, cast(uint)_connect_fd);
            log.info("connected to ", session.peer);
            _queue.complete(cast(ubyte)_connect_tag, MessageState.complete);
            clear_pending_connect();
            resume_scanning();
            fd_watch_changed();
            send_queued_messages();
            return;
        }

        if (e == EALREADY_ || e == EINPROGRESS_ || e == EAGAIN_ || e == EINTR_)
            return;

        // the kernel gives ENOSYS for every HCI error it has no errno for. In practice that is 0x3e, where
        // the peer missed the start of the link; it's common and brief, so try again until the connect times out
        if (e == ENOSYS_)
        {
            close(_connect_fd);
            _connect_fd = -1;
            fd_watch_changed();
            g_app.schedule(getTime() + connect_retry_delay, &retry_connect);
            return;
        }

        log.error("connection to ", _connect_peer, " failed: errno=", e);
        fail_pending_connect(MessageState.failed);
    }

    void retry_connect(MonoTime)
    {
        if (expire_pending_connect(getTime()))
            return;
        _connect_fd = open_connect(_connect_addr);
        if (_connect_fd >= 0)
            fd_watch_changed();
        else
            fail_pending_connect(MessageState.failed);
    }

    // the kernel never gives up on an absent peer
    bool expire_pending_connect(MonoTime now)
    {
        if (now - _connect_time <= pending_connect_timeout)
            return false;
        log.warning("connection to ", _connect_peer, " timed out");
        _connect_after = now + scan_window;
        fail_pending_connect(MessageState.timeout);
        return true;
    }

    void fail_pending_connect(MessageState state)
    {
        ubyte tag = cast(ubyte)_connect_tag;
        close_pending_connect();
        _queue.complete(tag, state);
    }

    void close_pending_connect()
    {
        if (_connect_fd >= 0)
            close(_connect_fd);
        clear_pending_connect();
        resume_scanning();
        fd_watch_changed();
    }

    void clear_pending_connect()
    {
        if (g_app)
            g_app.cancel(&retry_connect);
        _connect_fd = -1;
        _connect_tag = -1;
        _connect_client = MACAddress.init;
        _connect_peer = MACAddress.init;
    }

    // false when the socket has no room
    bool send_answer(BLESession* session, const(ubyte)[] pdu)
    {
        while (.send(session_fd(session), pdu.ptr, pdu.length, 0) != pdu.length)
        {
            int e = last_errno();
            if (e == EAGAIN_)
                return false;
            if (e != EINTR_)
            {
                log.warning("ATT answer failed: errno=", e);
                break;
            }
        }
        return true;
    }

    void pump_sessions()
    {
        foreach (session; _sessions[])
        {
            if (!session.active || session.transport == uint.max)
                continue;

            if (Answer* unsent = session.transport in _unsent_answers)
            {
                if (!send_answer(session, unsent.pdu[0 .. unsent.length]))
                    continue;
                _unsent_answers.remove(session.transport);
            }

            while (true)
            {
                ubyte[517] buf = void;
                ptrdiff_t n = recv(session_fd(session), buf.ptr, buf.length, 0);
                if (n > 0)
                {
                    // the peer may be an ATT client too, and drops the link if its requests go unanswered
                    Answer answer;
                    answer.length = cast(ubyte)answer_att_request(buf[0 .. cast(size_t)n], mtu, answer.pdu).length;
                    if (answer.length)
                    {
                        if (send_answer(session, answer.pdu[0 .. answer.length]))
                            continue;
                        _unsent_answers[session.transport] = answer;
                        break;
                    }

                    StackPacket p;
                    ref f = p.init!BLEFrame(buf[0 .. cast(size_t)n]);
                    f.src = session.peer;
                    f.dst = session.client;
                    f.kind = BLEFrameKind.att;
                    f.code = buf[0];
                    on_incoming(&p.packet);
                    continue;
                }

                if (n < 0)
                {
                    int e = last_errno();
                    if (e == EAGAIN_ || e == EWOULDBLOCK_ || e == EINTR_)
                        break;
                }

                // orderly close or socket error: connection is gone
                log.info("disconnected from ", session.peer);

                StackPacket p;
                ref f = p.init!BLEFrame(null);
                f.src = _bd_addr;
                f.dst = session.client;
                f.kind = BLEFrameKind.control;
                f.code = BLEControl.disconnected;
                on_incoming(&p.packet);

                session.active = false;
                break;
            }
        }
    }
}


// ---------------------------------------------------------------------------
// Driver module: owns the MGMT socket. Enumerates controllers at startup
// (Read Index List), tracks hotplug (Index Added/Removed events) and keeps
// the LinuxBLEInterface collection in sync, mirroring driver.linux.ethernet.
// ---------------------------------------------------------------------------

struct LinuxBLEModule
{
    mixin DeclareStaticModule!"interface.ble";
    static __gshared LinuxBLEModule module_state;
nothrow @nogc:

    void pre_init()
    {
        _fd = -1;
        _fd = socket(af_bluetooth, sock_raw, btproto_hci);
        if (_fd < 0)
        {
            log_warning(ModuleName, "no kernel bluetooth support: errno=", last_errno());
            return;
        }

        sockaddr_hci addr;
        addr.hci_family = af_bluetooth;
        addr.hci_dev = hci_dev_none;
        addr.hci_channel = hci_channel_control;
        if (bind(_fd, &addr, sockaddr_hci.sizeof) < 0)
        {
            log_error(ModuleName, "MGMT bind() failed: errno=", last_errno());
            close(_fd);
            _fd = -1;
            return;
        }

        int flags = fcntl(_fd, F_GETFL, 0);
        if (flags < 0 || fcntl(_fd, F_SETFL, flags | O_NONBLOCK) < 0)
        {
            log_error(ModuleName, "fcntl(O_NONBLOCK) failed: errno=", last_errno());
            close(_fd);
            _fd = -1;
            return;
        }

        mgmt_send(MgmtCommand.read_index_list, mgmt_index_none);

        // the fdwatch waiter is the only pump -- there is no tick
        if (!add_fd_watcher(&service_sockets, &collect_fds))
        {
            log_error(ModuleName, "no fd waiter; BLE disabled");
            close(_fd);
            _fd = -1;
        }
    }

    void init()
    {
        g_app.console.register_collection!LinuxBLEInterface();
    }

    void deinit()
    {
        remove_fd_watcher(&service_sockets);
        if (_fd >= 0)
        {
            close(_fd);
            _fd = -1;
        }
    }

package:

    bool mgmt_available() const pure
        => _fd >= 0;

    void cmd_read_info(ushort index)
    {
        mgmt_send(MgmtCommand.read_info, index);
    }

    void cmd_set_powered(ushort index, bool on)
    {
        ubyte[1] param = [ on ? 1 : 0 ];
        mgmt_send(MgmtCommand.set_powered, index, param[]);
    }

    void cmd_start_discovery(ushort index)
    {
        ubyte[1] param = [ addr_type_le ];
        mgmt_send(MgmtCommand.start_discovery, index, param[]);
    }

    void cmd_stop_discovery(ushort index)
    {
        ubyte[1] param = [ addr_type_le ];
        mgmt_send(MgmtCommand.stop_discovery, index, param[]);
    }

    void cmd_add_advertising(ushort index, ubyte instance, bool connectable, const(ubyte)[] adv_data)
    {
        debug assert(adv_data.length <= 31);

        ubyte[11 + 31] param = void;
        param[0] = instance;
        uint flags = connectable ? mgmt_adv_flag_connectable : 0;
        param[1 .. 5] = flags.nativeToLittleEndian;
        param[5 .. 9] = 0; // duration + timeout: advertise until removed
        param[9] = cast(ubyte)adv_data.length;
        param[10] = 0;     // no scan response data
        param[11 .. 11 + adv_data.length] = adv_data[];

        mgmt_send(MgmtCommand.add_advertising, index, param[0 .. 11 + adv_data.length]);
    }

    void cmd_remove_advertising(ushort index, ubyte instance)
    {
        ubyte[1] param = [ instance ];
        mgmt_send(MgmtCommand.remove_advertising, index, param[]);
    }

private:

    int _fd;

    // fdwatch hooks: drain everything (main loop), and contribute our fds
    void service_sockets()
    {
        pump_mgmt();
        foreach (iface; Collection!LinuxBLEInterface().values)
            iface.service_sockets();
    }

    void collect_fds(ref Array!pollfd fds)
    {
        if (_fd >= 0)
            fds ~= pollfd(_fd, POLLIN);
        foreach (iface; Collection!LinuxBLEInterface().values)
            iface.append_watch(fds);
    }

    void pump_mgmt()
    {
        if (_fd < 0)
            return;

        ubyte[2048] buf = void;
        while (true)
        {
            ptrdiff_t n = recv(_fd, buf.ptr, buf.length, 0);
            if (n < 0)
            {
                int e = last_errno();
                if (e == EAGAIN_ || e == EWOULDBLOCK_ || e == EINTR_)
                    return;
                log_error(ModuleName, "MGMT recv failed: errno=", e);
                return;
            }
            if (n == 0)
                return;

            dispatch(buf[0 .. cast(size_t)n]);
        }
    }

    bool mgmt_send(ushort opcode, ushort index, const(ubyte)[] params = null)
    {
        debug assert(params.length <= 64);
        ubyte[mgmt_hdr.sizeof + 64] buf = void;
        mgmt_hdr* h = cast(mgmt_hdr*)buf.ptr;
        h.code = opcode;
        h.index = index;
        h.plen = cast(ushort)params.length;
        buf[mgmt_hdr.sizeof .. mgmt_hdr.sizeof + params.length] = params[];

        return send(_fd, buf.ptr, mgmt_hdr.sizeof + params.length, 0) >= 0;
    }

    LinuxBLEInterface find_by_index(ushort index)
    {
        foreach (e; Collection!LinuxBLEInterface().values)
        {
            if (e._index == index)
                return e;
        }
        return null;
    }

    void add_adapter(ushort index)
    {
        if (find_by_index(index) !is null)
            return;

        const(char)[] iface_name = next_iface_name();
        log_info(ModuleName, "Found BLE adapter: hci", index, " (", iface_name, ")");
        auto iface = Collection!LinuxBLEInterface().create(iface_name, ObjectFlags.dynamic);
        iface.hci_index = index;
    }

    void remove_adapter(ushort index)
    {
        LinuxBLEInterface iface = find_by_index(index);
        if (iface is null || !(iface.flags & ObjectFlags.dynamic))
            return;
        log_info(ModuleName, "BLE adapter gone: hci", index);
        iface.destroy();
    }

    const(char)[] next_iface_name()
    {
        for (int n = 1; n < 256; ++n)
        {
            auto candidate = tconcat("ble", n);
            bool taken = false;
            foreach (e; Collection!LinuxBLEInterface().values)
            {
                if (e.name == candidate)
                {
                    taken = true;
                    break;
                }
            }
            if (!taken)
                return candidate;
        }
        return tconcat("ble", 999);
    }

    void dispatch(const(ubyte)[] data)
    {
        if (data.length < mgmt_hdr.sizeof)
            return;
        const mgmt_hdr* hdr = cast(const mgmt_hdr*)data.ptr;
        const(ubyte)[] params = data[mgmt_hdr.sizeof .. $];
        if (params.length < hdr.plen)
            return;
        params = params[0 .. hdr.plen];

        switch (hdr.code)
        {
            case MgmtEvent.command_complete:
            {
                if (params.length < 3)
                    return;
                ushort opcode = params.ptr[0 .. 2].littleEndianToNative!ushort;
                handle_command_complete(hdr.index, opcode, params[2], params[3 .. $]);
                break;
            }

            case MgmtEvent.command_status:
            {
                if (params.length < 3)
                    return;
                ushort opcode = params.ptr[0 .. 2].littleEndianToNative!ushort;
                if (params[2] != 0)
                    log_warning(ModuleName, "MGMT command ", opcode, " failed: status=", params[2]);
                break;
            }

            case MgmtEvent.index_added:
                add_adapter(hdr.index);
                break;

            case MgmtEvent.index_removed:
                remove_adapter(hdr.index);
                break;

            case MgmtEvent.new_settings:
                if (params.length < 4)
                    return;
                if (auto iface = find_by_index(hdr.index))
                    iface.on_new_settings(params.ptr[0 .. 4].littleEndianToNative!uint);
                break;

            case MgmtEvent.discovering:
                if (params.length < 2)
                    return;
                if (auto iface = find_by_index(hdr.index))
                    iface.on_discovering(params[1] != 0);
                break;

            case MgmtEvent.device_found:
            {
                if (params.length < MgmtDeviceFound.sizeof)
                    return;
                const MgmtDeviceFound* ev = cast(const MgmtDeviceFound*)params.ptr;
                const(ubyte)[] eir = params[MgmtDeviceFound.sizeof .. $];
                if (eir.length > ev.eir_len)
                    eir = eir[0 .. ev.eir_len];
                if (auto iface = find_by_index(hdr.index))
                    iface.on_device_found(*ev, eir);
                break;
            }

            default:
                break;
        }
    }

    void handle_command_complete(ushort index, ushort opcode, ubyte status, const(ubyte)[] rp)
    {
        switch (opcode)
        {
            case MgmtCommand.read_index_list:
            {
                if (status != 0 || rp.length < 2)
                    return;
                ushort num = rp.ptr[0 .. 2].littleEndianToNative!ushort;
                const(ubyte)[] list = rp[2 .. $];
                foreach (i; 0 .. num)
                {
                    if (list.length < 2)
                        break;
                    add_adapter(list.ptr[0 .. 2].littleEndianToNative!ushort);
                    list = list[2 .. $];
                }
                break;
            }

            case MgmtCommand.read_info:
                if (status != 0 || rp.length < MgmtControllerInfo.sizeof)
                    return;
                if (auto iface = find_by_index(index))
                    iface.on_controller_info(*cast(const MgmtControllerInfo*)rp.ptr);
                break;

            case MgmtCommand.set_powered:
                if (status != 0)
                {
                    log_warning(ModuleName, "Set Powered failed on hci", index, ": status=", status);
                    return;
                }
                if (rp.length >= 4)
                    if (auto iface = find_by_index(index))
                        iface.on_new_settings(rp.ptr[0 .. 4].littleEndianToNative!uint);
                break;

            case MgmtCommand.start_discovery:
                if (status != 0)
                    log_warning(ModuleName, "Start Discovery failed on hci", index, ": status=", status);
                break;

            case MgmtCommand.add_advertising:
                if (status != 0)
                    log_warning(ModuleName, "Add Advertising failed on hci", index, ": status=", status);
                break;

            default:
                break;
        }
    }
}


// Detect a running bluetoothd by scanning /proc/[pid]/comm. Dependency-free
// and cheap; only consulted from interface startup (backoff-retried).
package bool bluetoothd_running()
{
    void* dir = opendir("/proc");
    if (dir is null)
        return false;
    scope (exit) closedir(dir);

    while (true)
    {
        dirent* e = readdir(dir);
        if (e is null)
            return false;
        if (!e.d_name[0].is_numeric)
            continue;

        char[280] path = void;
        size_t len = 0;
        path[0 .. 6] = "/proc/";
        len = 6;
        for (size_t i = 0; len < path.length - 6 && e.d_name[i] != 0; ++i)
            path[len++] = e.d_name[i];
        path[len .. len + 5] = "/comm";
        len += 5;
        path[len] = 0;

        int fd = open(path.ptr, 0);
        if (fd < 0)
            continue;
        char[16] comm = void;
        ptrdiff_t n = read(fd, comm.ptr, comm.length);
        close(fd);

        if (n >= 10 && comm[0 .. 10] == "bluetoothd")
            return true;
    }
}


// === MGMT protocol ===

private:

enum af_bluetooth        = 31;
enum sock_raw            = 3;
enum sock_seqpacket      = 5;
enum sock_nonblock       = 0x800;
enum btproto_hci         = 1;
enum btproto_l2cap       = 0;
enum hci_dev_none        = 0xFFFF;
enum hci_channel_control = 3;
enum mgmt_index_none     = 0xFFFF;

enum att_cid          = 4; // ATT fixed channel
enum bdaddr_le_public = 1;
enum bdaddr_le_random = 2;

enum sol_bluetooth = 274;
enum bt_rcvmtu     = 13;
enum sol_socket    = 1;
enum so_error      = 4;

enum addr_type_le = 0x06; // LE public | LE random

enum mgmt_setting_powered = 0x00000001;

enum mgmt_dev_found_not_connectable = 0x04;
enum mgmt_dev_found_scan_rsp        = 0x20;

enum MgmtCommand : ushort
{
    read_index_list    = 0x0003,
    read_info          = 0x0004,
    set_powered        = 0x0005,
    start_discovery    = 0x0023,
    stop_discovery     = 0x0024,
    add_advertising    = 0x003E,
    remove_advertising = 0x003F,
}

enum mgmt_adv_flag_connectable = 0x00000001;

enum MgmtEvent : ushort
{
    command_complete = 0x0001,
    command_status   = 0x0002,
    index_added      = 0x0004,
    index_removed    = 0x0005,
    new_settings     = 0x0006,
    device_found     = 0x0012,
    discovering      = 0x0013,
}

struct mgmt_hdr
{
    ushort code; // command opcode / event code
    ushort index;
    ushort plen;
}

package align(1) struct MgmtControllerInfo
{
align(1):
    ubyte[6] bdaddr;
    ubyte hci_version;
    ushort manufacturer;
    uint supported_settings;
    uint current_settings;
    ubyte[3] dev_class;
    ubyte[249] name;
    ubyte[11] short_name;
}

package align(1) struct MgmtDeviceFound
{
align(1):
    ubyte[6] addr;
    ubyte addr_type; // 0 = BR/EDR, 1 = LE public, 2 = LE random
    byte rssi;
    uint flags;
    ushort eir_len;
}

struct sockaddr_hci
{
    ushort hci_family;
    ushort hci_dev;
    ushort hci_channel;
}

struct sockaddr_l2
{
    ushort l2_family;
    ushort l2_psm;
    ubyte[6] l2_bdaddr;
    ushort l2_cid;
    ubyte l2_bdaddr_type;
}

struct dirent
{
    ulong d_ino;
    long d_off;
    ushort d_reclen;
    ubyte d_type;
    char[256] d_name;
}

enum int EAGAIN_      = 11;
enum int EWOULDBLOCK_ = 11;
enum int EINTR_       = 4;
enum int EINVAL_      = 22;
enum int ENOSYS_      = 38;
enum int EISCONN_     = 106;
enum int EALREADY_    = 114;
enum int EINPROGRESS_ = 115;

extern(C) nothrow @nogc
{
    int socket(int domain, int type, int protocol);
    int bind(int fd, const(void)* addr, uint addrlen);
    int connect(int fd, const(void)* addr, uint addrlen);
    int socketpair(int domain, int type, int protocol, int* fds);
    int getsockopt(int fd, int level, int optname, void* optval, uint* optlen);
    int setsockopt(int fd, int level, int optname, const(void)* optval, uint optlen);
    ptrdiff_t recv(int fd, void* buf, size_t len, int flags);
    ptrdiff_t send(int fd, const(void)* buf, size_t len, int flags);
    void* opendir(const(char)* name);
    dirent* readdir(void* dirp);
    int closedir(void* dirp);
    int* __errno_location();
}

int last_errno() => *__errno_location();

unittest
{
    import urt.mem;
    import protocol.ble.att : ATTError;

    static struct Results
    {
    nothrow @nogc:
        MessageState[256] state;

        void done(int tag, MessageState s)
        {
            state[tag] = s;
        }
    }

    static MACAddress station(ubyte n)
        => MACAddress(0x02, 0, 0, 0, 0, n);

    __gshared int reply;
    static int kernel(ref const sockaddr_l2) nothrow @nogc
        => reply;

    LinuxBLEInterface ble = alloc!LinuxBLEInterface(CID(2));
    scope (exit) free(ble);
    ble._test_connect = &kernel;
    ble.test_queue.init(ble.max_in_flight);
    Results results;

    bool enqueue(ubyte peer, BLEFrameKind kind)
    {
        StackPacket p;
        ref f = p.init!BLEFrame(null);
        f.src = station(254);
        f.dst = station(peer);
        f.kind = kind;
        if (kind == BLEFrameKind.advert)
            f.code = BLEAdvPDU.connect_ind;
        int tag = ble.test_queue.enqueue(&p.packet, &results.done);
        if (tag < 0)
            return false;
        results.state[tag] = MessageState.in_flight;
        return true;
    }

    QueuedFrame* dequeue(ubyte peer, BLEFrameKind kind)
    {
        assert(enqueue(peer, kind));
        return ble.test_queue.dequeue();
    }

    ubyte connect(ubyte peer)
    {
        QueuedFrame* frame = dequeue(peer, BLEFrameKind.advert);
        assert(frame && ble.submit_frame(frame));
        return frame.tag;
    }

    bool connecting(ubyte peer)
        => ble._connect_fd >= 0 && ble._connect_peer == station(peer) && ble._scan_paused;

    bool scanning()
        => ble._connect_fd < 0 && ble._connect_tag < 0 && !ble._scan_paused;

    // a healthy peer (3) waits behind two absent ones
    reply = EINPROGRESS_;
    ubyte absent1 = connect(1), absent2 = connect(2), healthy = connect(3), cancelled = connect(4);
    ubyte[4] queued = [absent2, healthy, cancelled, 0];
    assert(connecting(1) && ble._waiting_connects[] == queued[0 .. 3]);
    ble.abort(cancelled);
    assert(results.state[cancelled] == MessageState.aborted && ble._waiting_connects[] == queued[0 .. 2]);

    ble.heartbeat(ble._connect_time + ble.pending_connect_timeout);
    assert(connecting(1));
    MonoTime failed = ble._connect_time + ble.pending_connect_timeout + 1.msecs;
    ble.heartbeat(failed);
    assert(scanning() && results.state[absent1] == MessageState.timeout);

    // a request during the scan window goes last, and doesn't extend it
    ubyte late = connect(5);
    queued[2] = late;
    ble.heartbeat(failed + ble.scan_window - 1.msecs);
    assert(scanning() && ble._waiting_connects[] == queued[0 .. 3]);
    ble.heartbeat(failed + ble.scan_window);
    assert(connecting(2));

    failed = ble._connect_time + ble.pending_connect_timeout + 1.msecs;
    ble.heartbeat(failed);
    assert(scanning() && results.state[absent2] == MessageState.timeout);
    ble.heartbeat(failed + ble.scan_window);
    assert(connecting(3) && results.state[healthy] == MessageState.in_flight);

    reply = 0;
    ble.pump_pending_connect();
    BLESession* session = ble.find_session_by_peer(station(3));
    assert(scanning() && session && results.state[healthy] == MessageState.complete);

    // the peer's own requests are answered on its link
    enum af_unix = 1;
    int[2] fds;
    assert(socketpair(af_unix, sock_seqpacket | sock_nonblock, 0, fds.ptr) == 0);
    close(ble.session_fd(session));
    session.transport = fds[0];
    ble.mtu = 247;
    static immutable ubyte[3] mtu_req = [ATTOpcode.exchange_mtu_req, 185, 0];
    static immutable ubyte[3] mtu_rsp = [ATTOpcode.exchange_mtu_rsp, 247, 0];
    static immutable ubyte[4] notification = [ATTOpcode.notification, 0x03, 0x00, 0x01];
    static immutable ubyte[7] search = [ATTOpcode.read_by_group_type_req, 0x01, 0x00, 0xFF, 0xFF, 0x00, 0x28];
    static immutable ubyte[5] search_rsp = [ATTOpcode.error_rsp, ATTOpcode.read_by_group_type_req, 0x01, 0x00, ATTError.attribute_not_found];
    assert(send(fds[1], mtu_req.ptr, mtu_req.length, 0) == mtu_req.length);
    assert(send(fds[1], notification.ptr, notification.length, 0) == notification.length);
    assert(send(fds[1], search.ptr, search.length, 0) == search.length);
    ble.service_sockets();
    ubyte[32] buf = void;
    assert(recv(fds[1], buf.ptr, buf.length, 0) == mtu_rsp.length && buf[0 .. mtu_rsp.length] == mtu_rsp[]);
    assert(recv(fds[1], buf.ptr, buf.length, 0) == search_rsp.length && buf[0 .. search_rsp.length] == search_rsp[]);
    assert(recv(fds[1], buf.ptr, buf.length, 0) < 0);

    // an answer the socket has no room for waits, and goes once
    bool waiting(short events)
    {
        Array!pollfd watched;
        ble.append_watch(watched);
        return watched.length == 1 && watched[0].events == events;
    }
    void block()
    {
        while (send(fds[0], notification.ptr, notification.length, 0) == notification.length) {}
        assert(send(fds[1], mtu_req.ptr, mtu_req.length, 0) == mtu_req.length);
        ble.service_sockets();
        ble.service_sockets();
        assert(waiting(POLLOUT));
    }
    block();
    while (recv(fds[1], buf.ptr, buf.length, 0) > 0)
        assert(buf[0] == ATTOpcode.notification);
    ble.service_sockets();
    assert(waiting(POLLIN));
    assert(recv(fds[1], buf.ptr, buf.length, 0) == mtu_rsp.length && buf[0 .. mtu_rsp.length] == mtu_rsp[]);
    assert(recv(fds[1], buf.ptr, buf.length, 0) < 0);

    // a peer that leaves while its answer waits is torn down, and the answer with it
    block();
    close(fds[1]);
    ble.service_sockets();
    assert(!ble.find_session_by_peer(station(3)) && ble._unsent_answers.length == 0);

    // only a timeout holds up the next connect, and one that can't start fails
    enum ECONNREFUSED_ = 111;
    reply = ECONNREFUSED_;
    ble.heartbeat(failed + ble.scan_window);
    assert(scanning() && results.state[late] == MessageState.failed);
    assert(ble._waiting_connects.empty && ble.test_queue.in_flight_count == 0);

    // a peer that turns the link down fails the connect at once
    reply = EINPROGRESS_;
    ubyte unwilling = connect(6);
    ble.heartbeat(failed + ble.scan_window);
    assert(connecting(6));
    reply = ECONNREFUSED_;
    ble.pump_pending_connect();
    assert(scanning() && results.state[unwilling] == MessageState.failed);

    // waiting connects leave sessions their slots, and tags for a full queue
    reply = EINPROGRESS_;
    static immutable ubyte[2][5] limits = [[4, 32], [190, 32], [192, 31], [222, 1], [223, 0]];
    foreach (ref limit; limits)
    {
        ble.max_in_flight(limit[0]);
        ble.test_queue.init(limit[0]);
        ble._connect_after = MonoTime();
        connect(0);
        foreach (ubyte i; 0 .. limit[1])
            connect(cast(ubyte)(i + 1));
        assert(connecting(0) && ble._waiting_connects.length == limit[1]);

        QueuedFrame* refused = dequeue(100, BLEFrameKind.advert);
        assert(refused && !ble.submit_frame(refused));
        ble.test_queue.complete(refused.tag, MessageState.failed);

        foreach (i; 1 .. limit[0])
            assert(dequeue(200, BLEFrameKind.att));
        assert(!ble.test_queue.has_capacity());
        foreach (i; 0 .. 32)
            assert(enqueue(200, BLEFrameKind.att));

        ble._waiting_connects.clear();
        ble.close_pending_connect();
        ble.test_queue.abort_all();
    }
}

// Called from the manager's unittest because it needs a running application. run_timer runs the next
// timer as if it were due, and returns false if there is none.
version (unittest)
public void test_connect_retry(scope bool delegate() nothrow @nogc run_timer)
{
    static struct Result
    {
    nothrow @nogc:
        MessageState state;

        void done(int, MessageState s)
        {
            state = s;
        }
    }

    // each try starts, then ends with link_result
    __gshared int calls, link_result;
    static int kernel(ref const sockaddr_l2) nothrow @nogc
        => ++calls & 1 ? EINPROGRESS_ : link_result;

    LinuxBLEInterface ble = Collection!LinuxBLEInterface().create("ble-retry-test");
    scope(exit) ble.destroy();
    ble._test_connect = &kernel;
    ble.test_queue.init(ble.max_in_flight);
    Result result;

    int fail_first_try()
    {
        calls = 0;
        link_result = ENOSYS_;
        result.state = MessageState.in_flight;
        ble._connect_after = MonoTime();

        StackPacket p;
        ref f = p.init!BLEFrame(null);
        f.src = MACAddress(0x02, 0, 0, 0, 0, 1);
        f.dst = MACAddress(0x02, 0, 0, 0, 0, 2);
        f.kind = BLEFrameKind.advert;
        f.code = BLEAdvPDU.connect_ind;
        int tag = ble.test_queue.enqueue(&p.packet, &result.done);
        QueuedFrame* frame = ble.test_queue.dequeue();
        assert(frame && frame.tag == tag && ble.submit_frame(frame) && ble._connect_fd >= 0);
        ble.pump_pending_connect();
        assert(ble._connect_fd < 0 && ble._connect_tag == tag && ble._scan_paused && result.state == MessageState.in_flight);
        return tag;
    }

    bool idle()
        => ble._connect_fd < 0 && ble._connect_tag < 0 && !ble._scan_paused && !run_timer();

    // tries go on until the time limit, and a timer that runs after it doesn't start another
    fail_first_try();
    int before;
    while (result.state == MessageState.in_flight)
    {
        before = calls;
        ble._connect_time = ble._connect_time - 1.seconds;
        assert(run_timer());
        ble.pump_pending_connect();
    }
    assert(result.state == MessageState.timeout && calls == before && calls > 10 && idle());

    // a cancelled connect isn't tried again
    ble.abort(fail_first_try());
    assert(result.state == MessageState.aborted && calls == 2 && idle());

    // a later try completes the same connect
    fail_first_try();
    MonoTime started = ble._connect_time;
    assert(run_timer() && ble._connect_fd >= 0 && ble._connect_time == started);
    link_result = 0;
    ble.pump_pending_connect();
    assert(result.state == MessageState.complete && ble.find_session_by_peer(MACAddress(0x02, 0, 0, 0, 0, 2)) && idle());
}
