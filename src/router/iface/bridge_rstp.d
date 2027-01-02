module router.iface.bridge_rstp;

// Rapid Spanning Tree Protocol, IEEE 802.1D-2004 clause 17, with its per-port fallback to STP.
// Names follow the standard's variables so the two can be read side by side.

version (bridge_rstp):

import urt.endian;
import urt.time;

import router.iface.mac : MACAddress;

nothrow @nogc:


enum PortRole : ubyte
{
    disabled,
    root,
    designated,
    alternate,
    backup,
}

enum PortState : ubyte
{
    discarding,
    learning,
    forwarding,
}

enum size_t max_bpdu_length = llc_header.length + 36;

enum ushort default_bridge_priority = 0x8000;
enum ubyte default_port_priority = 0x80;

// The recommended cost of 802.1D-2004 table 17-3, which is inversely proportional to speed
uint default_path_cost(ulong bits_per_second) pure
{
    if (bits_per_second <= 100_000)
        return 200_000_000;
    immutable ulong cost = 20_000_000_000_000 / bits_per_second;
    return cost ? cast(uint)cost : 1;
}

struct PortConfig
{
    uint path_cost = 20_000;
    ubyte priority = default_port_priority;     // the top 4 bits count
    bool edge;                                  // starts as an edge port, until it hears a BPDU
    bool auto_edge = true;                      // becomes an edge port when it hears no BPDU
    bool point_to_point = true;
}

// Belongs to the bridge port. Its address must not change while it is in a tree.
struct TreePort
{
nothrow @nogc:

    PortRole role() const pure
        => _role;

    PortState state() const pure
        => _forwarding ? PortState.forwarding : _learning ? PortState.learning : PortState.discarding;

    bool is_edge() const pure
        => _oper_edge;

    bool speaks_stp() const pure
        => !_send_rstp;

private:
    enum Info : ubyte
    {
        disabled,
        aged,
        mine,
        received,
    }

    enum Topology : ubyte
    {
        inactive,
        learning,
        active,
    }

    TreePort* _next;
    PortConfig _config;
    ushort _id;
    ubyte _tx_count;
    PortRole _role, _selected_role;
    Info _info;
    Topology _topology;

    Priority _port_priority, _designated_priority;
    Times _port_times, _designated_times;
    Bpdu _message;

    MonoTime _edge_delay;
    MonoTime _forward_delay;
    MonoTime _hello_when;
    MonoTime _migrate_delay;
    MonoTime _recent_backup;
    MonoTime _recent_root;
    MonoTime _info_expiry;
    MonoTime _tc_while;
    MonoTime _tx_decay;

    bool _enabled;
    bool _send_rstp;
    bool _oper_edge;
    bool _learn, _learning;
    bool _forward, _forwarding;
    bool _updt_info;
    bool _proposing, _proposed;
    bool _agree, _agreed;
    bool _sync, _synced;
    bool _re_root;
    bool _disputed;
    bool _new_info;
    bool _rcvd_msg, _rcvd_tc, _rcvd_tcn, _rcvd_tc_ack;
    bool _tc_prop, _tc_ack;

    bool is_active() const pure
        => _role == PortRole.root || _role == PortRole.designated;

    // The standard only waits the hello time when the neighbour speaks RSTP. Stale information
    // about a lost root can circulate for longer than that, and close a loop more often.
    Duration forward_delay() const pure
        => seconds(_designated_times.forward_delay);
}

struct SpanningTree
{
nothrow @nogc:

    alias SendHandler = void delegate(TreePort* port, const(ubyte)[] bpdu) nothrow @nogc;
    alias StateHandler = void delegate(TreePort* port, PortState state) nothrow @nogc;
    alias FlushHandler = void delegate(TreePort* port) nothrow @nogc;

    SendHandler on_send;        // `bpdu` starts at the LLC header; its length is the frame's length field
    StateHandler on_state;
    FlushHandler on_flush;      // forget the addresses learned on this port

    @disable this(this);

    ulong root_id() const pure
        => _root_priority.root;

    ulong bridge_id() const pure
        => _bridge_id;

    uint root_path_cost() const pure
        => _root_priority.cost;

    bool is_root() const pure
        => _root_priority.root == _bridge_id;

    void set_identity(MACAddress mac, ushort priority, MonoTime now)
    {
        immutable ulong id = bridge_identifier(mac, priority);
        if (id == _bridge_id)
            return;
        _bridge_id = id;
        _reselect = true;
        run(now);
    }

    void add(TreePort* port, ushort number, ref const PortConfig config, MonoTime now)
    {
        debug assert(number && number < 0x1000, "Port numbers are 12 bits, from 1");

        *port = TreePort.init;
        port._id = number;
        port._synced = true;
        port._send_rstp = true;
        port._designated_times = bridge_times;
        port._next = _ports;
        _ports = port;
        configure(port, config, now);
    }

    void remove(TreePort* port, MonoTime now)
    {
        for (TreePort** pp = &_ports; *pp; pp = &(*pp)._next)
        {
            if (*pp !is port)
                continue;
            *pp = port._next;
            port._next = null;
            _reselect = true;
            run(now);
            return;
        }
    }

    void configure(TreePort* port, ref const PortConfig config, MonoTime now)
    {
        immutable bool edge_changed = config.edge != port._config.edge;
        port._config = config;
        port._id = (port._id & 0xFFF) | (config.priority & 0xF0) << 8;
        if (!port._enabled || (edge_changed && config.edge))
            port._oper_edge = config.edge;
        _reselect = true;
        run(now);
    }

    void link_changed(TreePort* port, bool up, MonoTime now)
    {
        if (port._enabled == up)
            return;
        port._enabled = up;
        port._rcvd_msg = false;
        port._rcvd_tc = port._rcvd_tcn = port._rcvd_tc_ack = false;
        port._oper_edge = port._config.edge;
        if (up)
        {
            port._send_rstp = true;
            port._migrate_delay = port._edge_delay = now + seconds(migrate_time);
            port._tx_count = 0;
            port._new_info = true;
            port._hello_when = now + seconds(bridge_times.hello);
        }
        run(now);
    }

    // `data` starts at the LLC header and may include the padding of a short frame
    void receive(TreePort* port, const(ubyte)[] data, MonoTime now)
    {
        Bpdu message = void;
        if (!port._enabled || !decode_bpdu(data, message))
            return;
        if (message.kind != BpduKind.topology_change && message.priority.bridge == _bridge_id && message.priority.port == port._id)
            return;

        immutable bool rapid = message.kind == BpduKind.rapid;
        if (rapid != port._send_rstp && now >= port._migrate_delay)
        {
            port._send_rstp = rapid;
            port._migrate_delay = now + seconds(migrate_time);
        }
        port._edge_delay = now + seconds(migrate_time);
        port._oper_edge = false;
        port._message = message;
        port._rcvd_msg = true;
        run(now);
    }

    void update(MonoTime now)
        => run(now);

    // When update() is next needed, or MonoTime.init for never
    MonoTime deadline(MonoTime now) const pure
    {
        MonoTime next;
        void consider(MonoTime when)
        {
            if (when > now && (!next || when < next))
                next = when;
        }
        for (const(TreePort)* p = _ports; p; p = p._next)
        {
            if (!p._enabled)
                continue;
            consider(p._hello_when);
            if (p._proposing && !p._oper_edge)
                consider(p._edge_delay);
            consider(p._forward_delay);
            consider(p._recent_backup);
            consider(p._recent_root);
            if (p._info == TreePort.Info.received)
                consider(p._info_expiry);
            if (p._new_info)
                consider(p._tx_decay);
        }
        return next;
    }

private:
    TreePort* _ports;
    ulong _bridge_id;
    Priority _root_priority;
    Times _root_times = bridge_times;
    TreePort* _root_port;
    bool _reselect;
    bool _running;

    void run(MonoTime now)
    {
        // a handler may deliver a BPDU back to us
        if (_running)
            return;
        _running = true;
        scope(exit) _running = false;

        bool again;
        do
        {
            settle(now);
            again = false;
            for (TreePort* p = _ports; p; p = p._next)
            {
                transmit(p, now);
                again |= p._rcvd_msg;
            }
        }
        while (again);
    }

    void settle(MonoTime now)
    {
        bool changed;
        do
        {
            changed = false;
            for (TreePort* p = _ports; p; p = p._next)
                changed |= port_information(p, now);
            if (_reselect)
            {
                select_roles();
                changed = true;
            }
            for (TreePort* p = _ports; p; p = p._next)
            {
                changed |= bridge_detection(p, now);
                changed |= port_information(p, now);
                changed |= role_transition(p, now);
                changed |= state_transition(p);
                changed |= topology_change(p, now);
            }
        }
        while (changed);
    }

    // 17.25
    bool bridge_detection(TreePort* p, MonoTime now)
    {
        if (p._oper_edge || !p._enabled || !p._config.auto_edge || !p._send_rstp || !p._proposing || now < p._edge_delay)
            return false;
        p._oper_edge = true;
        return true;
    }

    // 17.27
    bool port_information(TreePort* p, MonoTime now)
    {
        if (!p._enabled)
        {
            p._rcvd_msg = false;
            if (p._info == TreePort.Info.disabled)
                return false;
            p._proposing = p._proposed = p._agree = p._agreed = false;
            p._info = TreePort.Info.disabled;
            _reselect = true;
            return true;
        }
        if (p._info == TreePort.Info.disabled)
        {
            p._info = TreePort.Info.aged;
            _reselect = true;
            return true;
        }
        if (p._updt_info)
        {
            if (_reselect)
                return false;
            immutable bool still_mine = p._info == TreePort.Info.mine && p._designated_priority.compare(p._port_priority) <= 0;
            p._proposing = p._proposed = false;
            p._agreed = p._agreed && still_mine;
            p._synced = p._synced && p._agreed;
            p._port_priority = p._designated_priority;
            p._port_times = p._designated_times;
            p._updt_info = false;
            p._info = TreePort.Info.mine;
            p._new_info = true;
            return true;
        }
        if (p._rcvd_msg)
        {
            if (p._info == TreePort.Info.aged)
                return false;
            p._rcvd_msg = false;
            receive_message(p, now);
            return true;
        }
        if (p._info == TreePort.Info.received && now >= p._info_expiry)
        {
            p._info = TreePort.Info.aged;
            _reselect = true;
            return true;
        }
        return false;
    }

    // 17.21.8, and the states of 17.27 that it leads to
    void receive_message(TreePort* p, MonoTime now)
    {
        ref const Bpdu m = p._message;

        if (m.kind == BpduKind.topology_change)
        {
            p._rcvd_tcn = true;
            return;
        }

        immutable int order = m.priority.compare(p._port_priority);
        if (m.role == BpduRole.designated)
        {
            immutable bool same_sender = (m.priority.bridge & mac_mask) == (p._port_priority.bridge & mac_mask)
                && (m.priority.port & 0xFFF) == (p._port_priority.port & 0xFFF);
            immutable bool superior = order < 0 || (order == 0 ? m.times != p._port_times : same_sender);
            if (superior)
            {
                p._agreed = p._proposing = false;
                p._agree = p._agree && p._info == TreePort.Info.received && order <= 0;
                p._port_priority = m.priority;
                p._port_times = m.times;
                p._info = TreePort.Info.received;
                _reselect = true;
            }
            else if (order || p._info != TreePort.Info.received)
            {
                if (order && m.kind == BpduKind.rapid && (m.flags & BpduFlags.learning))
                {
                    p._disputed = true;
                    p._agreed = false;
                }
                return;
            }
            p._proposed |= (m.flags & BpduFlags.proposal) != 0;
            p._info_expiry = m.times.message_age + 1 <= m.times.max_age ? now + seconds(3 * m.times.hello) : now;
        }
        else if (m.role != BpduRole.unknown && order >= 0)
        {
            p._agreed = p._config.point_to_point && (m.flags & BpduFlags.agreement);
            if (p._agreed)
                p._proposing = false;
        }
        else
            return;

        p._rcvd_tc |= (m.flags & BpduFlags.topology_change) != 0;
        p._rcvd_tc_ack |= (m.flags & BpduFlags.topology_change_ack) != 0;
    }

    // 17.28, 17.21.25
    void select_roles()
    {
        _root_priority = Priority(_bridge_id, 0, _bridge_id);
        _root_times = bridge_times;
        _root_port = null;
        _reselect = false;

        ushort root_via;
        for (TreePort* p = _ports; p; p = p._next)
        {
            if (p._info != TreePort.Info.received || ((p._port_priority.bridge ^ _bridge_id) & mac_mask) == 0)
                continue;
            Priority path = p._port_priority;
            path.cost += p._config.path_cost;
            immutable int order = path.compare(_root_priority);
            if (order > 0 || (order == 0 && p._id > root_via))
                continue;
            _root_priority = path;
            _root_times = p._port_times;
            ++_root_times.message_age;
            _root_port = p;
            root_via = p._id;
        }

        for (TreePort* p = _ports; p; p = p._next)
        {
            p._designated_priority = Priority(_root_priority.root, _root_priority.cost, _bridge_id, p._id);
            p._designated_times = _root_times;
            p._designated_times.hello = bridge_times.hello;

            final switch (p._info)
            {
                case TreePort.Info.disabled:
                    p._selected_role = PortRole.disabled;
                    p._updt_info = false;
                    break;
                case TreePort.Info.aged:
                    p._selected_role = PortRole.designated;
                    p._updt_info = true;
                    break;
                case TreePort.Info.mine:
                    p._selected_role = PortRole.designated;
                    p._updt_info = p._port_priority != p._designated_priority || p._port_times != p._designated_times;
                    break;
                case TreePort.Info.received:
                    p._updt_info = false;
                    if (p is _root_port)
                        p._selected_role = PortRole.root;
                    else if (p._designated_priority.compare(p._port_priority) < 0)
                    {
                        p._selected_role = PortRole.designated;
                        p._updt_info = true;
                    }
                    else if ((p._port_priority.bridge ^ _bridge_id) & mac_mask)
                        p._selected_role = PortRole.alternate;
                    else
                        p._selected_role = PortRole.backup;
                    break;
            }
        }
    }

    // 17.29
    bool role_transition(TreePort* p, MonoTime now)
    {
        if (_reselect || p._updt_info)
            return false;
        if (p._role != p._selected_role)
        {
            change_role(p, now);
            return true;
        }

        final switch (p._role)
        {
            case PortRole.disabled:
                return rest(p);
            case PortRole.alternate:
            case PortRole.backup:
                return rest(p) || agree(p);
            case PortRole.root:
                return agree(p) || root_transition(p, now);
            case PortRole.designated:
                return designated_transition(p, now);
        }
    }

    // While a port holds a role, the standard keeps that role's timers topped up. They start to run when it leaves.
    void change_role(TreePort* p, MonoTime now)
    {
        final switch (p._role)
        {
            case PortRole.disabled:
                p._forward_delay = now + seconds(p._designated_times.max_age);
                break;
            case PortRole.backup:
                p._recent_backup = now + seconds(2 * bridge_times.hello);
                goto case;
            case PortRole.alternate:
                p._forward_delay = now + p.forward_delay;
                break;
            case PortRole.root:
                p._recent_root = now + seconds(p._designated_times.forward_delay);
                break;
            case PortRole.designated:
                break;
        }
        p._role = p._selected_role;
        if (!p.is_active)
            p._learn = p._forward = false;
    }

    bool rest(TreePort* p)
    {
        if (p._learning || p._forwarding || (p._synced && !p._sync && !p._re_root && !p._recent_root))
            return false;
        p._synced = true;
        p._sync = p._re_root = false;
        p._recent_root = MonoTime.init;
        return true;
    }

    bool agree(TreePort* p)
    {
        if (p._proposed && !p._agree)
        {
            for (TreePort* q = _ports; q; q = q._next)
                q._sync = true;
            p._proposed = false;
            return true;
        }
        if (p._agree ? p._proposed : all_synced(p))
        {
            p._proposed = p._sync = false;
            p._agree = true;
            p._new_info = true;
            return true;
        }
        return false;
    }

    bool root_transition(TreePort* p, MonoTime now)
    {
        if (!p._forward)
        {
            if (!p._re_root)
            {
                for (TreePort* q = _ports; q; q = q._next)
                    q._re_root = true;
                return true;
            }
            if (now >= p._forward_delay || (now >= p._recent_backup && re_rooted(p, now)))
                return advance(p, now);
        }
        else if (p._re_root)
        {
            p._re_root = false;
            return true;
        }
        return false;
    }

    bool designated_transition(TreePort* p, MonoTime now)
    {
        if (!p._forward && !p._agreed && !p._proposing && !p._oper_edge)
        {
            p._proposing = true;
            p._edge_delay = now + seconds(p._config.point_to_point ? migrate_time : p._designated_times.max_age);
            p._new_info = true;
            return true;
        }
        if (p._synced ? p._sync : ((!p._learning && !p._forwarding) || p._agreed || p._oper_edge))
        {
            p._recent_root = MonoTime.init;
            p._synced = true;
            p._sync = false;
            return true;
        }
        immutable bool recent_root = now < p._recent_root;
        if (p._re_root && !recent_root)
        {
            p._re_root = false;
            return true;
        }
        if (((p._sync && !p._synced) || (p._re_root && recent_root) || p._disputed) && !p._oper_edge && (p._learn || p._forward))
        {
            p._learn = p._forward = p._disputed = false;
            p._forward_delay = now + p.forward_delay;
            return true;
        }
        if (!p._forward && (now >= p._forward_delay || p._agreed || p._oper_edge) && !p._re_root && !p._sync)
            return advance(p, now);
        return false;
    }

    bool advance(TreePort* p, MonoTime now)
    {
        if (!p._learn)
        {
            p._learn = true;
            p._forward_delay = now + p.forward_delay;
        }
        else
        {
            p._forward = true;
            p._forward_delay = MonoTime.init;
            if (p._role == PortRole.designated)
                p._agreed = p._send_rstp;
        }
        return true;
    }

    bool all_synced(const(TreePort)* except) const pure
    {
        for (const(TreePort)* p = _ports; p; p = p._next)
        {
            if (p is except)
                continue;
            if (p._role != p._selected_role || p._updt_info || (!p._synced && p._role != PortRole.root))
                return false;
        }
        return true;
    }

    bool re_rooted(const(TreePort)* except, MonoTime now) const pure
    {
        for (const(TreePort)* p = _ports; p; p = p._next)
            if (p !is except && (p._role == PortRole.root || now < p._recent_root))
                return false;
        return true;
    }

    // 17.30
    bool state_transition(TreePort* p)
    {
        immutable PortState was = p.state;
        if (!p._learn)
            p._learning = p._forwarding = false;
        else if (!p._forward && p._forwarding)
            p._learning = p._forwarding = false;
        else
        {
            p._learning = true;
            p._forwarding = p._forward;
        }
        if (p.state == was)
            return false;
        on_state(p, p.state);
        return true;
    }

    // 17.31
    bool topology_change(TreePort* p, MonoTime now)
    {
        final switch (p._topology)
        {
            case TreePort.Topology.inactive:
                if (!p._learn)
                    return false;
                p._topology = TreePort.Topology.learning;
                return true;

            case TreePort.Topology.learning:
                p._rcvd_tc = p._rcvd_tcn = p._rcvd_tc_ack = p._tc_prop = false;
                if (p.is_active && p._forward && !p._oper_edge)
                {
                    start_tc(p, now);
                    propagate_tc(p);
                    p._new_info = true;
                    p._topology = TreePort.Topology.active;
                    return true;
                }
                if (!p.is_active && !p._learn && !p._learning)
                {
                    on_flush(p);
                    p._tc_while = MonoTime.init;
                    p._tc_ack = false;
                    p._topology = TreePort.Topology.inactive;
                    return true;
                }
                return false;

            case TreePort.Topology.active:
                if (!p.is_active || p._oper_edge)
                {
                    p._topology = TreePort.Topology.learning;
                    return true;
                }
                if (p._rcvd_tcn || p._rcvd_tc)
                {
                    if (p._rcvd_tcn)
                    {
                        start_tc(p, now);
                        p._tc_ack |= p._role == PortRole.designated;
                    }
                    p._rcvd_tcn = p._rcvd_tc = false;
                    propagate_tc(p);
                    return true;
                }
                if (p._tc_prop)
                {
                    start_tc(p, now);
                    on_flush(p);
                    p._tc_prop = false;
                    return true;
                }
                if (p._rcvd_tc_ack)
                {
                    p._tc_while = MonoTime.init;
                    p._rcvd_tc_ack = false;
                    return true;
                }
                return false;
        }
    }

    void start_tc(TreePort* p, MonoTime now)
    {
        if (now < p._tc_while)
            return;
        p._tc_while = now + seconds(p._send_rstp ? bridge_times.hello + 1 : _root_times.max_age + _root_times.forward_delay);
        p._new_info = true;
    }

    void propagate_tc(TreePort* from)
    {
        for (TreePort* p = _ports; p; p = p._next)
            if (p !is from)
                p._tc_prop = true;
    }

    // 17.26
    void transmit(TreePort* p, MonoTime now)
    {
        if (!p._enabled)
            return;

        immutable bool designated = p._role == PortRole.designated;
        immutable bool tc = now < p._tc_while;
        if (now >= p._hello_when)
        {
            p._hello_when = now + seconds(bridge_times.hello);
            p._new_info |= designated || (p._role == PortRole.root && tc);
        }
        while (p._tx_count && now >= p._tx_decay)
        {
            --p._tx_count;
            p._tx_decay += seconds(1);
        }
        if (!p._new_info || p._tx_count >= tx_hold_count)
            return;
        p._new_info = false;

        Bpdu m;
        m.priority = p._designated_priority;
        m.times = p._designated_times;
        if (tc)
            m.flags |= BpduFlags.topology_change;
        if (p._send_rstp)
        {
            m.kind = BpduKind.rapid;
            m.role = p._role == PortRole.root ? BpduRole.root : designated ? BpduRole.designated : BpduRole.alternate;
            if (p._proposing)
                m.flags |= BpduFlags.proposal;
            if (p._agree)
                m.flags |= BpduFlags.agreement;
            if (p._learning)
                m.flags |= BpduFlags.learning;
            if (p._forwarding)
                m.flags |= BpduFlags.forwarding;
        }
        else if (designated)
        {
            m.kind = BpduKind.config;
            if (p._tc_ack)
                m.flags |= BpduFlags.topology_change_ack;
        }
        else if (p._role == PortRole.root && tc)
            m.kind = BpduKind.topology_change;
        else
            return;
        p._tc_ack = false;

        if (!p._tx_count++)
            p._tx_decay = now + seconds(1);
        ubyte[max_bpdu_length] buffer = void;
        on_send(p, encode_bpdu(m, buffer));
    }
}


private:

enum uint migrate_time = 3;
enum ubyte tx_hold_count = 6;
enum ulong mac_mask = 0xFFFF_FFFF_FFFF;
enum Times bridge_times = Times(0, 20, 2, 15);

static immutable ubyte[3] llc_header = [0x42, 0x42, 0x03];

ulong bridge_identifier(MACAddress mac, ushort priority) pure
{
    ulong id = priority & 0xF000;
    foreach (b; mac.b)
        id = id << 8 | b;
    return id;
}

struct Priority
{
nothrow @nogc:
    ulong root;
    uint cost;
    ulong bridge;
    ushort port;

    // the lower one is the better one
    int compare(ref const Priority rhs) const pure
    {
        if (root != rhs.root)
            return root < rhs.root ? -1 : 1;
        if (cost != rhs.cost)
            return cost < rhs.cost ? -1 : 1;
        if (bridge != rhs.bridge)
            return bridge < rhs.bridge ? -1 : 1;
        return port - rhs.port;
    }
}

// Whole seconds
struct Times
{
    ubyte message_age;
    ubyte max_age;
    ubyte hello;
    ubyte forward_delay;
}

enum BpduKind : ubyte
{
    config,
    rapid,
    topology_change,
}

enum BpduRole : ubyte
{
    unknown,
    alternate,      // or backup
    root,
    designated,
}

enum BpduFlags : ubyte
{
    topology_change     = 1 << 0,
    proposal            = 1 << 1,
    learning            = 1 << 4,
    forwarding          = 1 << 5,
    agreement           = 1 << 6,
    topology_change_ack = 1 << 7,
}

struct Bpdu
{
    BpduKind kind;
    BpduRole role;
    ubyte flags;
    Times times;
    Priority priority;
}

enum ubyte role_mask = 3 << 2;
enum ubyte type_config = 0x00, type_rapid = 0x02, type_tcn = 0x80;

bool decode_bpdu(const(ubyte)[] data, out Bpdu m) pure
{
    enum size_t h = llc_header.length;

    if (data.length < h + 4 || data[0 .. h] != llc_header[] || data[h] || data[h + 1])
        return false;
    immutable ubyte ver = data[h + 2], type = data[h + 3];
    if (type == type_tcn)
    {
        m.kind = BpduKind.topology_change;
        return true;
    }
    if (type == type_rapid ? ver < 2 || data.length < h + 36 : type != type_config || data.length < h + 35)
        return false;

    const(ubyte)[] b = data[h .. $];
    m.flags = b[4];
    m.priority.root = b[5 .. 13].bigEndianToNative!ulong;
    m.priority.cost = b[13 .. 17].bigEndianToNative!uint;
    m.priority.bridge = b[17 .. 25].bigEndianToNative!ulong;
    m.priority.port = b[25 .. 27].bigEndianToNative!ushort;

    // 1/256ths of a second on the wire
    immutable ubyte age = b[27], max_age = b[29], hello = b[31], forward_delay = b[33];
    if (age >= max_age || max_age > 40 || forward_delay > 30)
        return false;
    m.times = Times(age, max_age, hello < 1 ? 1 : hello > 10 ? 10 : hello, forward_delay < 4 ? 4 : forward_delay);

    if (type == type_rapid)
    {
        m.kind = BpduKind.rapid;
        m.role = cast(BpduRole)(b[4] >> 2 & 3);
        m.flags &= ~role_mask;
    }
    else
    {
        m.kind = BpduKind.config;
        m.role = BpduRole.designated;
        m.flags &= BpduFlags.topology_change | BpduFlags.topology_change_ack;
    }
    return true;
}

const(ubyte)[] encode_bpdu(ref const Bpdu m, return ref ubyte[max_bpdu_length] buffer) pure
{
    enum size_t h = llc_header.length;

    buffer[] = 0;
    buffer[0 .. h] = llc_header[];
    ubyte[] b = buffer[h .. $];
    if (m.kind == BpduKind.topology_change)
    {
        b[3] = type_tcn;
        return buffer[0 .. h + 4];
    }
    immutable bool rapid = m.kind == BpduKind.rapid;
    b[2] = rapid ? 2 : 0;
    b[3] = rapid ? type_rapid : type_config;
    b[4] = cast(ubyte)(m.flags | (rapid ? m.role << 2 : 0));
    b[5 .. 13] = m.priority.root.nativeToBigEndian;
    b[13 .. 17] = m.priority.cost.nativeToBigEndian;
    b[17 .. 25] = m.priority.bridge.nativeToBigEndian;
    b[25 .. 27] = m.priority.port.nativeToBigEndian;
    b[27] = m.times.message_age;
    b[29] = m.times.max_age;
    b[31] = m.times.hello;
    b[33] = m.times.forward_delay;
    return buffer[0 .. h + (rapid ? 36 : 35)];
}


version (unittest):

// An independent 802.1D-1998 bridge, which has never heard of RSTP
struct ClassicBridge
{
nothrow @nogc:

    struct Port
    {
        bool enabled;
        bool listening, learning, forwarding;
        Priority info;
        MonoTime expiry, forward_at;
        bool ack;
    }

    void delegate(ubyte port, ref const Bpdu m) nothrow @nogc on_send;
    Port[4] ports;
    ulong id;
    Priority root;
    int root_port = -1;
    MonoTime hello_at;
    uint tcns;
    bool tc_pending;

    void link_changed(ubyte i, bool up, MonoTime now)
    {
        ports[i] = Port.init;
        ports[i].enabled = up;
        ports[i].info = Priority(id, 0, id, port_id(i));
        select(now);
        generate();
    }

    void receive(ubyte i, const(ubyte)[] data, MonoTime now)
    {
        Bpdu m;
        if (!ports[i].enabled || !decode_bpdu(data, m) || m.kind == BpduKind.rapid)
            return;
        if (m.kind == BpduKind.topology_change)
        {
            ++tcns;
            ports[i].ack = true;
            send(i);
            return;
        }
        immutable int order = m.priority.compare(ports[i].info);
        if (order < 0 || (m.priority.bridge == ports[i].info.bridge && m.priority.port == ports[i].info.port))
        {
            tc_pending &= i != root_port || !(m.flags & BpduFlags.topology_change_ack);
            ports[i].info = m.priority;
            ports[i].expiry = now + seconds(20 - m.times.message_age);
            select(now);
            if (i == root_port)
                generate();
        }
        else if (ports[i].info.bridge == id)
            send(i);
    }

    void update(MonoTime now)
    {
        foreach (i, ref p; ports)
        {
            if (!p.enabled)
                continue;
            if (p.info.bridge != id && now >= p.expiry)
            {
                p.info = Priority(id, 0, id, port_id(i));
                select(now);
            }
            if (p.listening && !p.forwarding && now >= p.forward_at)
            {
                p.forwarding = p.learning;
                tc_pending |= p.forwarding;
                p.learning = true;
                p.forward_at = now + seconds(15);
            }
        }
        if (now >= hello_at)
        {
            hello_at = now + seconds(2);
            if (root_port < 0)
                generate();
            else if (tc_pending)
                on_send(cast(ubyte)root_port, Bpdu(BpduKind.topology_change));
        }
    }

    MonoTime deadline() const
    {
        MonoTime next = hello_at;
        foreach (ref p; ports)
        {
            if (!p.enabled)
                continue;
            if (p.info.bridge != id && p.expiry < next)
                next = p.expiry;
            if (p.listening && !p.forwarding && p.forward_at < next)
                next = p.forward_at;
        }
        return next;
    }

private:
    static ushort port_id(size_t i)
        => cast(ushort)(0x8001 + i);

    void select(MonoTime now)
    {
        root = Priority(id, 0, id);
        root_port = -1;
        foreach (i, ref p; ports)
        {
            if (!p.enabled || p.info.bridge == id)
                continue;
            Priority path = p.info;
            path.cost += 20_000;
            if (path.compare(root) < 0)
            {
                root = path;
                root_port = cast(int)i;
            }
        }
        foreach (i, ref p; ports)
        {
            if (!p.enabled)
                continue;
            immutable mine = Priority(root.root, root.cost, id, port_id(i));
            immutable bool designated = i != root_port && (p.info.bridge == id || mine.compare(p.info) < 0);
            if (designated)
                p.info = mine;
            if (!designated && i != root_port)
                p.listening = p.learning = p.forwarding = false;
            else if (!p.listening)
            {
                p.listening = true;
                p.forward_at = now + seconds(15);
            }
        }
    }

    void generate()
    {
        foreach (i, ref p; ports)
            if (p.enabled && p.info.bridge == id)
                send(cast(ubyte)i);
    }

    void send(ubyte i)
    {
        Bpdu m;
        m.priority = ports[i].info;
        m.times = bridge_times;
        m.times.message_age = root_port < 0 ? 0 : 1;
        if (ports[i].ack)
            m.flags = BpduFlags.topology_change_ack;
        ports[i].ack = false;
        on_send(i, m);
    }
}

// Bridges joined by cables, or by hubs when more than two ports share a segment.
// After every event it asserts that no frame could circulate, unless `may_loop`.
struct Network
{
nothrow @nogc:

    enum size_t max_nodes = 8, max_segments = 16;

    struct Node
    {
    nothrow @nogc:
        Network* net;
        SpanningTree tree;
        ClassicBridge classic;
        TreePort[4] ports;
        ubyte[4] segment = ubyte.max;
        ubyte[4] flushes;
        bool[4] deaf;
        bool is_classic, dead;

        ubyte index(const(TreePort)* p) const
            => cast(ubyte)(p - ports.ptr);

        void send(TreePort* p, const(ubyte)[] bpdu)
        {
            net.post(&this, index(p), bpdu);
        }

        void send_classic(ubyte port, ref const Bpdu m)
        {
            ubyte[max_bpdu_length] buffer = void;
            net.post(&this, port, encode_bpdu(m, buffer));
        }

        void state_changed(TreePort* p, PortState state)
        {
            assert(p.state == state);
            net.check();
        }

        void flush(TreePort* p)
        {
            ++flushes[index(p)];
        }

        bool forwards(size_t port) const
            => !dead && (is_classic ? classic.ports[port].forwarding : ports[port].state == PortState.forwarding);
    }

    struct Frame
    {
        MonoTime at;
        ubyte segment, node, port, length;
        ubyte[max_bpdu_length] data;
    }

    Node[max_nodes] nodes;
    bool[max_segments] up;
    bool may_loop;
    Frame[512] frames;
    uint head, tail;
    MonoTime now = MonoTime(1);

    void add_bridge(ubyte n, ushort priority, bool classic = false)
    {
        Node* node = &nodes[n];
        node.net = &this;
        node.is_classic = classic;
        immutable mac = MACAddress(2, 0, 0, 0, 0, n);
        if (classic)
        {
            node.classic.id = bridge_identifier(mac, priority);
            node.classic.on_send = &node.send_classic;
            return;
        }
        node.tree.on_send = &node.send;
        node.tree.on_state = &node.state_changed;
        node.tree.on_flush = &node.flush;
        node.tree.set_identity(mac, priority, now);
    }

    void plug(ubyte segment, ubyte n, ubyte port, PortConfig config = PortConfig.init)
    {
        Node* node = &nodes[n];
        node.segment[port] = segment;
        if (!node.is_classic)
            node.tree.add(&node.ports[port], cast(ushort)(port + 1), config, now);
        up[segment] = true;
        link(n, port, true);
    }

    void cable(ubyte segment, ubyte a, ubyte a_port, ubyte b, ubyte b_port)
    {
        plug(segment, a, a_port);
        plug(segment, b, b_port);
    }

    void set_segment(ubyte segment, bool value)
    {
        up[segment] = value;
        foreach (i; head .. tail)
            if (frames[i % frames.length].segment == segment)
                frames[i % frames.length].length = 0;
        foreach (n, ref node; nodes)
            foreach (port, s; node.segment)
                if (s == segment)
                    link(cast(ubyte)n, cast(ubyte)port, value);
    }

    void link(ubyte n, ubyte port, bool value)
    {
        if (nodes[n].dead)
            return;
        if (nodes[n].is_classic)
            nodes[n].classic.link_changed(port, value, now);
        else
            nodes[n].tree.link_changed(&nodes[n].ports[port], value, now);
    }

    void post(Node* from, ubyte port, const(ubyte)[] bpdu)
    {
        assert(tail - head < frames.length);
        Frame* f = &frames[tail++ % frames.length];
        f.at = now + 1.msecs;
        f.segment = from.segment[port];
        f.node = cast(ubyte)(from - nodes.ptr);
        f.port = port;
        f.length = cast(ubyte)bpdu.length;
        f.data[0 .. bpdu.length] = bpdu[];
    }

    void run(Duration time)
    {
        immutable MonoTime end = now + time;
        while (true)
        {
            MonoTime next = end;
            if (head != tail && frames[head % frames.length].at < next)
                next = frames[head % frames.length].at;
            foreach (ref node; nodes)
            {
                if (!node.net || node.dead)
                    continue;
                immutable due = node.is_classic ? node.classic.deadline() : node.tree.deadline(now);
                if (due && due < next)
                    next = due;
            }
            if (next > now)
                now = next;
            if (now >= end)
                return;

            while (head != tail && frames[head % frames.length].at <= now)
            {
                immutable Frame f = frames[head++ % frames.length];
                if (f.length)
                    deliver(f);
                check();
            }
            foreach (ref node; nodes)
            {
                if (!node.net || node.dead)
                    continue;
                if (node.is_classic)
                    node.classic.update(now);
                else
                    node.tree.update(now);
                check();
            }
        }
    }

    void deliver(ref const Frame f)
    {
        foreach (n, ref node; nodes)
        {
            foreach (port, s; node.segment)
            {
                if (s != f.segment || node.dead || node.deaf[port] || (n == f.node && port == f.port))
                    continue;
                if (node.is_classic)
                    node.classic.receive(cast(ubyte)port, f.data[0 .. f.length], now);
                else
                    node.tree.receive(&node.ports[port], f.data[0 .. f.length], now);
            }
        }
    }

    // Joins what forwards into groups. Joining a group to itself makes a loop.
    uint groups()
    {
        ubyte[max_nodes + max_segments] parent = void;
        foreach (i, ref p; parent)
            p = cast(ubyte)i;
        ubyte find(size_t i)
        {
            while (parent[i] != i)
                i = parent[i];
            return cast(ubyte)i;
        }

        foreach (n, ref node; nodes)
        {
            foreach (port, s; node.segment)
            {
                if (s == ubyte.max || !up[s] || !node.forwards(port))
                    continue;
                immutable a = find(n), b = find(max_nodes + s);
                assert(a != b, "forwarding loop");
                parent[b] = a;
            }
        }
        uint separate;
        foreach (n, ref node; nodes)
            separate += node.net && !node.dead && find(n) == n;
        return separate;
    }

    void check()
    {
        if (!may_loop)
            groups();
    }

    bool connected()
        => groups() == 1;

    PortState state(ubyte n, ubyte port)
        => nodes[n].ports[port].state;

    PortRole role(ubyte n, ubyte port)
        => nodes[n].ports[port].role;
}

Network* new_network()
{
    import urt.mem : alloc;
    auto net = cast(Network*)alloc(Network.sizeof, Network.alignof).ptr;
    static immutable Network initial;
    (cast(ubyte*)net)[0 .. Network.sizeof] = (cast(const(ubyte)*)&initial)[0 .. Network.sizeof];
    return net;
}

void free_network(Network* net)
{
    import urt.mem : free;
    free((cast(void*)net)[0 .. Network.sizeof]);
}

// BPDU coding
unittest
{
    Bpdu m, back;
    m.kind = BpduKind.rapid;
    m.role = BpduRole.designated;
    m.flags = BpduFlags.proposal | BpduFlags.learning | BpduFlags.topology_change;
    m.times = Times(3, 20, 2, 15);
    m.priority = Priority(0x8000_0200_0000_0001, 20_000, 0x9000_0200_0000_0002, 0x8003);

    ubyte[max_bpdu_length] buffer;
    ubyte[46] padded;
    const(ubyte)[] wire = encode_bpdu(m, buffer);
    static immutable ubyte[39] expected = [
        0x42, 0x42, 0x03, 0, 0, 2, 2, 0x1F,
        0x80, 0, 2, 0, 0, 0, 0, 1, 0, 0, 0x4E, 0x20,
        0x90, 0, 2, 0, 0, 0, 0, 2, 0x80, 3,
        3, 0, 20, 0, 2, 0, 15, 0, 0];
    assert(wire == expected[]);
    padded[0 .. wire.length] = wire[];
    assert(decode_bpdu(padded, back) && back == m);
    foreach (length; 0 .. wire.length)
        assert(!decode_bpdu(wire[0 .. length], back));

    m.kind = BpduKind.config;
    m.flags = BpduFlags.topology_change_ack;
    wire = encode_bpdu(m, buffer);
    assert(wire.length == 38 && decode_bpdu(wire, back) && back == m);
    foreach (length; 0 .. wire.length)
        assert(!decode_bpdu(wire[0 .. length], back));

    static void damage(ref ubyte[46] frame, size_t offset, ubyte value)
    {
        Bpdu ignored;
        immutable ubyte was = frame[offset];
        frame[offset] = value;
        assert(!decode_bpdu(frame, ignored));
        frame[offset] = was;
    }
    damage(padded, 0, 0x43);    // another LLC user
    damage(padded, 4, 1);       // protocol
    damage(padded, 5, 0);       // rapid needs version 2
    damage(padded, 6, 3);       // type
    damage(padded, 30, 20);     // too old
    damage(padded, 32, 41);     // max age
    damage(padded, 36, 31);     // forward delay

    m = Bpdu(BpduKind.topology_change);
    wire = encode_bpdu(m, buffer);
    assert(wire.length == 7 && decode_bpdu(wire, back) && back.kind == BpduKind.topology_change);

    assert(default_path_cost(1_000_000_000) == 20_000);
    assert(default_path_cost(10_000_000) == 2_000_000);
    assert(default_path_cost(0) == 200_000_000);
    assert(default_path_cost(ulong.max) == 1);
}

// A triangle heals in milliseconds
unittest
{
    Network* net = new_network();
    scope(exit) free_network(net);
    foreach (ubyte n; 0 .. 3)
        net.add_bridge(n, cast(ushort)(0x1000 * (n + 1)));
    net.cable(0, 0, 0, 1, 0);
    net.cable(1, 0, 1, 2, 0);
    net.cable(2, 1, 1, 2, 1);
    net.run(100.msecs);
    assert(net.connected);
    assert(net.nodes[0].tree.is_root && !net.nodes[1].tree.is_root);
    assert(net.nodes[2].tree.root_id == net.nodes[0].tree.bridge_id && net.nodes[2].tree.root_path_cost == 20_000);
    assert(net.role(1, 0) == PortRole.root && net.role(2, 0) == PortRole.root);
    assert(net.role(1, 1) == PortRole.designated);
    assert(net.role(2, 1) == PortRole.alternate && net.state(2, 1) == PortState.discarding);

    net.run(60.seconds);
    immutable ubyte flushes = net.nodes[1].flushes[0];
    net.set_segment(1, false);
    net.run(100.msecs);
    assert(net.connected && net.role(2, 1) == PortRole.root);
    assert(net.nodes[1].flushes[0] > flushes, "the topology change did not reach bridge 1");

    net.set_segment(1, true);
    net.run(100.msecs);
    assert(net.connected && net.role(2, 0) == PortRole.root && net.state(2, 1) == PortState.discarding);

    // the root goes quiet without dropping its links
    net.run(60.seconds);
    net.nodes[0].dead = true;
    net.run(7.seconds);
    assert(net.connected && net.nodes[1].tree.is_root);
}

// A ring loses each link in turn, then its root
unittest
{
    Network* net = new_network();
    scope(exit) free_network(net);
    enum ubyte count = 6;
    foreach (ubyte n; 0 .. count)
        net.add_bridge(n, 0x8000);
    foreach (ubyte n; 0 .. count)
        net.cable(n, n, 0, (n + 1) % count, 1);
    net.run(1.seconds);
    assert(net.connected);
    foreach (ubyte n; 0 .. count)
    {
        net.run(20.seconds);
        net.set_segment(n, false);
        net.run(1.seconds);
        assert(net.connected);
        net.run(20.seconds);
        net.set_segment(n, true);
        net.run(1.seconds);
        assert(net.connected);
    }
    net.run(20.seconds);
    net.nodes[0].dead = true;
    net.set_segment(0, false);
    net.set_segment(count - 1, false);
    net.run(10.seconds);
    assert(net.connected && net.nodes[1].tree.is_root);
}

// Ports for end devices, and two ports of one bridge cabled together
unittest
{
    Network* net = new_network();
    scope(exit) free_network(net);
    net.add_bridge(0, 0x8000);
    PortConfig edge = { edge: true };
    PortConfig not_edge = { auto_edge: false };
    net.plug(0, 0, 0, edge);
    net.plug(1, 0, 1);
    net.plug(2, 0, 2, not_edge);
    assert(net.state(0, 0) == PortState.forwarding);
    net.run(2900.msecs);
    assert(net.state(0, 1) == PortState.discarding);
    net.run(200.msecs);
    assert(net.state(0, 1) == PortState.forwarding && net.nodes[0].ports[1].is_edge);
    assert(net.state(0, 2) == PortState.discarding);
    net.run(36.seconds);
    assert(net.state(0, 2) == PortState.forwarding && !net.nodes[0].ports[2].is_edge);

    net.add_bridge(1, 0x9000);
    net.cable(3, 1, 0, 1, 1);
    net.run(60.seconds);
    assert(net.role(1, 0) == PortRole.designated && net.state(1, 0) == PortState.forwarding);
    assert(net.role(1, 1) == PortRole.backup && net.state(1, 1) == PortState.discarding);

    // an edge port that hears a BPDU takes part like any other
    net.plug(0, 1, 2);
    net.run(100.msecs);
    assert(net.connected && !net.nodes[0].ports[0].is_edge && net.role(1, 2) == PortRole.root);
}

// Settings change on a running bridge
unittest
{
    Network* net = new_network();
    scope(exit) free_network(net);
    foreach (ubyte n; 0 .. 2)
        net.add_bridge(n, 0x8000);
    net.cable(0, 0, 0, 1, 0);
    net.cable(1, 0, 1, 1, 1);
    net.run(10.seconds);
    assert(net.connected && net.role(1, 0) == PortRole.root && net.role(1, 1) == PortRole.alternate);

    PortConfig cheap = { path_cost: 1000 };
    net.nodes[1].tree.configure(&net.nodes[1].ports[1], cheap, net.now);
    net.run(1.seconds);
    assert(net.connected && net.role(1, 1) == PortRole.root && net.role(1, 0) == PortRole.alternate);

    PortConfig normal, preferred = { priority: 0x10 };
    net.nodes[1].tree.configure(&net.nodes[1].ports[1], normal, net.now);
    net.nodes[0].tree.configure(&net.nodes[0].ports[1], preferred, net.now);
    net.run(3.seconds);
    assert(net.connected && net.role(1, 1) == PortRole.root);

    net.nodes[1].tree.set_identity(MACAddress(2, 0, 0, 0, 0, 1), 0x1000, net.now);
    net.run(3.seconds);
    assert(net.connected && net.nodes[1].tree.is_root && !net.nodes[0].tree.is_root);

    net.nodes[0].tree.remove(&net.nodes[0].ports[1], net.now);
    net.nodes[0].segment[1] = ubyte.max;
    net.run(1.seconds);
    assert(net.connected);
    net.nodes[0].tree.remove(&net.nodes[0].ports[0], net.now);
    assert(net.nodes[0].tree.is_root && !net.nodes[0].tree.deadline(net.now));
}

// Three bridges on one hub, two of them also cabled to each other
unittest
{
    Network* net = new_network();
    scope(exit) free_network(net);
    PortConfig shared_medium = { point_to_point: false };
    foreach (ubyte n; 0 .. 3)
    {
        net.add_bridge(n, 0x8000);
        net.plug(0, n, 0, shared_medium);
    }
    net.cable(1, 1, 1, 2, 1);
    net.run(1.seconds);
    assert(net.state(0, 0) == PortState.discarding, "one bridge cannot agree for the others on the hub");
    net.run(60.seconds);
    assert(net.connected);
    assert(net.state(0, 0) == PortState.forwarding && net.role(1, 0) == PortRole.root && net.role(2, 0) == PortRole.root);
    assert(net.role(2, 1) == PortRole.alternate);

    net.link(2, 0, false);
    net.run(1.seconds);
    assert(net.connected && net.role(2, 1) == PortRole.root);
}

// A bridge that only knows STP, as the root and as a leaf
unittest
{
    foreach (classic_root; 0 .. 2)
    {
        Network* net = new_network();
        scope(exit) free_network(net);
        net.add_bridge(0, classic_root ? 0x1000 : 0xF000, true);
        net.add_bridge(1, 0x2000);
        net.add_bridge(2, 0x3000);
        net.cable(0, 0, 0, 1, 0);
        net.cable(1, 0, 1, 2, 0);
        net.cable(2, 1, 1, 2, 1);
        net.run(60.seconds);
        assert(net.connected);
        assert(net.nodes[1].ports[0].speaks_stp && net.nodes[2].ports[0].speaks_stp);
        assert(!net.nodes[1].ports[1].speaks_stp && !net.nodes[2].ports[1].speaks_stp);
        assert(net.nodes[2].tree.root_id == (classic_root ? net.nodes[0].classic.id : net.nodes[1].tree.bridge_id));
        assert(net.nodes[0].classic.root.root == net.nodes[2].tree.root_id);

        immutable uint tcns = net.nodes[0].classic.tcns;
        net.set_segment(2, false);
        net.run(60.seconds);
        assert(net.connected);
        net.set_segment(2, true);
        net.run(60.seconds);
        assert(net.connected);
        assert(!classic_root || net.nodes[0].classic.tcns > tcns);

        if (!classic_root)
        {
            immutable ubyte flushes = net.nodes[2].flushes[0];
            net.nodes[0].classic.tc_pending = true;
            net.run(5.seconds);
            assert(!net.nodes[0].classic.tc_pending && net.nodes[2].flushes[0] > flushes);

            // the STP side has to wait while the rest of the network takes the new root
            net.add_bridge(3, 0x1000);
            net.cable(3, 3, 0, 1, 2);
            net.run(100.msecs);
            assert(net.state(3, 0) == PortState.forwarding && net.state(1, 0) == PortState.discarding);
            net.run(60.seconds);
            assert(net.connected);
        }

        net.set_segment(0, false);
        net.run(60.seconds);
        assert(net.connected);
    }
}

// A bridge that stops hearing its neighbour must not close the loop
unittest
{
    Network* net = new_network();
    scope(exit) free_network(net);
    foreach (ubyte n; 0 .. 3)
        net.add_bridge(n, cast(ushort)(0x1000 * (n + 1)));
    net.cable(0, 0, 0, 1, 0);
    net.cable(1, 0, 1, 2, 0);
    net.cable(2, 1, 1, 2, 1);
    net.run(10.seconds);
    net.nodes[2].deaf[1] = true;
    net.run(60.seconds);
    assert(net.role(2, 1) == PortRole.designated && net.state(1, 1) == PortState.discarding);
}

static immutable ubyte[4][9] mesh_cables = [
    [0, 0, 1, 0], [1, 1, 2, 0], [2, 1, 3, 0], [3, 1, 4, 0], [4, 1, 5, 0], [5, 1, 0, 1],
    [0, 2, 3, 2], [1, 2, 4, 2], [2, 2, 5, 2]];

Network* new_mesh()
{
    Network* net = new_network();
    foreach (ubyte n; 0 .. 6)
        net.add_bridge(n, 0x8000);
    foreach (i, ref c; mesh_cables)
        net.cable(cast(ubyte)i, c[0], c[1], c[2], c[3]);
    return net;
}

bool mesh_joined_without(Network* net, size_t segment)
{
    uint reached = 1;
    foreach (_; 0 .. 6)
    {
        foreach (i, ref c; mesh_cables)
        {
            immutable uint ends = 1 << c[0] | 1 << c[2];
            if (i != segment && net.up[i] && (reached & ends))
                reached |= ends;
        }
    }
    return reached == 0x3F;
}

uint random(ref uint seed, uint limit)
{
    seed = seed * 1_664_525 + 1_013_904_223;
    return (seed >> 16) % limit;
}

// Links and path costs of a mesh change at random, but every bridge can still reach the root
unittest
{
    foreach (uint seed; 1 .. 11)
    {
        Network* net = new_mesh();
        scope(exit) free_network(net);
        foreach (round; 0 .. 60)
        {
            if (random(seed, 4) == 0)
            {
                immutable uint n = random(seed, 6);
                PortConfig config = { path_cost: 1 + random(seed, 40_000) };
                net.nodes[n].tree.configure(&net.nodes[n].ports[random(seed, 3)], config, net.now);
            }
            else
            {
                immutable s = cast(ubyte)random(seed, mesh_cables.length);
                if (!net.up[s] || mesh_joined_without(net, s))
                    net.set_segment(s, !net.up[s]);
            }
            net.run(25.seconds);
            assert(net.connected);
        }
    }
}

// Now bridges lose power and priorities change too, before the network has settled.
// While information about a lost root dies out RSTP can close a loop for a moment, but it has to recover.
unittest
{
    foreach (uint seed; 1 .. 11)
    {
        Network* net = new_mesh();
        scope(exit) free_network(net);
        net.may_loop = true;
        foreach (round; 0 .. 30)
        {
            foreach (_; 0 .. 6)
            {
                immutable n = cast(ubyte)random(seed, 6);
                immutable uint action = random(seed, 8);
                if (action == 0)
                    net.nodes[n].tree.set_identity(MACAddress(2, 0, 0, 0, 0, n), cast(ushort)(random(seed, 16) << 12), net.now);
                else if (action == 1)
                {
                    PortConfig config = { path_cost: 1 + random(seed, 40_000) };
                    net.nodes[n].tree.configure(&net.nodes[n].ports[random(seed, 3)], config, net.now);
                }
                else if (action == 2)
                {
                    foreach (s; net.nodes[n].segment)
                        if (s != ubyte.max && net.up[s])
                            net.set_segment(s, false);
                    net.nodes[n].dead = true;
                }
                else
                {
                    immutable s = cast(ubyte)random(seed, mesh_cables.length);
                    net.set_segment(s, !net.up[s]);
                }
                net.run(msecs(random(seed, round & 1 ? 20 : 3000)));
            }
            foreach (ubyte s; 0 .. mesh_cables.length)
            {
                if (net.up[s] && (net.nodes[mesh_cables[s][0]].dead || net.nodes[mesh_cables[s][2]].dead))
                    net.set_segment(s, false);
            }
            foreach (ref node; net.nodes)
                node.dead = false;
            foreach (ubyte s; 0 .. mesh_cables.length)
                if (!net.up[s])
                    net.set_segment(s, true);
            net.run(60.seconds);
            assert(net.connected);
        }
    }
}
