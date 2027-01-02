module router.iface.bridge_rstp;

// Rapid Spanning Tree Protocol, IEEE 802.1D-2004 clause 17, with its per-port fallback to STP.
// Names follow the standard's variables so the two can be read side by side.

version (bridge_rstp):

import urt.endian;
import urt.mem : memcmp;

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
    bool auto_edge = true;                      // becomes an edge port if it has heard no BPDU since link up
    bool point_to_point = true;
}

// A priority vector as a BPDU carries it, so that the lower one of two in byte order is the better one
struct Priority
{
nothrow @nogc:
    ubyte[8] root;
    ubyte[4] cost;
    ubyte[8] bridge;
    ubyte[2] port;

    int compare(ref const Priority rhs) const pure
        => memcmp(&this, &rhs, Priority.sizeof);
}

// Belongs to the bridge port. Its address must not change while it is in a tree.
struct TreePort
{
nothrow @nogc:

    // 0 outside a tree, where a port always forwards
    ushort number() const pure
        => _id & 0xFFF;

    PortRole role() const pure
        => _role;

    PortState state() const pure
        => _state;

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

    enum Timer : ubyte
    {
        edge_delay,
        forward_delay,
        hello,
        migrate,
        recent_backup,
        recent_root,
        info,
        topology_change,
        transmit_count,
    }

    TreePort* _next;
    PortConfig _config;
    ushort _id;
    PortRole _role, _selected_role;
    PortState _state = PortState.forwarding;
    Info _info;
    Topology _topology;
    ubyte[Timer.max + 1] _timers;   // in seconds, and running down

    Priority _port_priority, _designated_priority;
    Times _port_times, _designated_times;

    bool _send_rstp;
    bool _oper_edge;
    bool _heard;
    bool _proposing, _proposed;
    bool _agree, _agreed;
    bool _sync, _synced;
    bool _re_root;
    bool _disputed;
    bool _new_info;
    bool _rcvd_tc, _rcvd_tcn, _rcvd_tc_ack;
    bool _tc_prop, _tc_ack;

    bool is_active() const pure
        => _role == PortRole.root || _role == PortRole.designated;
}

struct SpanningTree
{
nothrow @nogc:

    alias SendHandler = void delegate(TreePort* port, const(ubyte)[] bpdu) nothrow @nogc;
    alias StateHandler = void delegate(TreePort* port, PortState was) nothrow @nogc;
    alias FlushHandler = void delegate(TreePort* port) nothrow @nogc;

    SendHandler on_send;        // `bpdu` starts at the LLC header; its length is the frame's length field
    StateHandler on_change;     // a new role or state; must not call back into the tree
    FlushHandler on_flush;      // forget the addresses learned on this port; must not call back into the tree
    bool root_changed;          // for the owner to clear

    @disable this(this);

    ref const(Priority) root_priority() const pure return
        => _root_priority;

    const(TreePort)* root_port() const pure
        => _root_port;

    void set_identity(MACAddress mac, ushort priority)
    {
        Priority own;
        own.root[0 .. 2] = ushort(priority & 0xF000).nativeToBigEndian;
        own.root[2 .. 8] = mac.b[];
        own.bridge = own.root;
        if (own == _own)
            return;
        _own = own;
        _reselect = true;
        run();
    }

    void add(TreePort* port, ushort number)
    {
        debug assert(number && number < 0x1000, "Port numbers are 12 bits, from 1");

        *port = TreePort.init;
        port._id = cast(ushort)(default_port_priority << 8 | number);
        port._synced = true;
        port._send_rstp = true;
        port._designated_times = bridge_times;
        port._next = _ports;
        _ports = port;
        set_state(port, PortState.discarding);
    }

    void remove(TreePort* port)
    {
        for (TreePort** pp = &_ports; *pp; pp = &(*pp)._next)
        {
            if (*pp !is port)
                continue;
            *pp = port._next;
            immutable PortState was = port._state;
            *port = TreePort.init;
            on_change(port, was);
            _reselect = true;
            run();
            return;
        }
    }

    void configure(TreePort* port, ref const PortConfig config)
    {
        if (config == port._config)
            return;
        immutable bool edge_changed = config.edge != port._config.edge;
        port._config = config;
        port._id = (port._id & 0xFFF) | (config.priority & 0xF0) << 8;
        if (port._info == TreePort.Info.disabled || (edge_changed && config.edge))
            port._oper_edge = config.edge;
        _reselect = true;
        run();
    }

    void link_changed(TreePort* port, bool up)
    {
        if (up == (port._info != TreePort.Info.disabled))
            return;
        port._oper_edge = port._config.edge;
        port._rcvd_tc = port._rcvd_tcn = port._rcvd_tc_ack = false;
        port._proposing = port._proposed = port._agree = port._agreed = false;
        port._info = TreePort.Info.disabled;
        if (up)
        {
            port._info = TreePort.Info.aged;
            port._send_rstp = true;
            port._heard = false;
            port._timers[TreePort.Timer.migrate] = port._timers[TreePort.Timer.edge_delay] = migrate_time;
            port._timers[TreePort.Timer.transmit_count] = 0;
            port._timers[TreePort.Timer.hello] = bridge_times.hello;
            port._new_info = true;
        }
        _reselect = true;
        run();
    }

    // `data` starts at the LLC header and may include the padding of a short frame
    void receive(TreePort* port, const(ubyte)[] data)
    {
        const Bpdu* m = parse_bpdu(data);
        if (!m || port._info == TreePort.Info.disabled)
            return;
        if (m.type != BpduType.topology_change && m.priority.bridge == _own.bridge && m.priority.port == port._designated_priority.port)
            return;

        immutable bool rapid = m.type == BpduType.rapid;
        if (rapid != port._send_rstp && !port._timers[TreePort.Timer.migrate])
        {
            port._send_rstp = rapid;
            port._timers[TreePort.Timer.migrate] = migrate_time;
        }
        port._heard = true;
        port._oper_edge = false;
        receive_message(port, *m);
        run();
    }

    // Once a second while the tree has ports
    void tick()
    {
        for (TreePort* p = _ports; p; p = p._next)
        {
            foreach (ref t; p._timers)
                t -= t != 0;
            age(p);
        }
        run();
    }

private:
    TreePort* _ports;
    Priority _own;
    Priority _root_priority;
    Times _root_times = bridge_times;
    TreePort* _root_port;
    bool _reselect;
    bool _transmitting;
    bool _changed;

    pragma(inline, false)
    void run()
    {
        if (_reselect)
            select_roles();
        bool changed;
        do
        {
            changed = false;
            for (TreePort* p = _ports; p; p = p._next)
            {
                changed |= bridge_detection(p);
                changed |= role_transition(p);
                changed |= topology_change(p);
            }
        }
        while (changed);

        _changed = true;
        // A neighbour in the same process may answer from inside on_send
        if (_transmitting)
            return;
        _transmitting = true;
        while (_changed)
        {
            _changed = false;
            for (TreePort* p = _ports; p; p = p._next)
                transmit(p);
        }
        _transmitting = false;
    }

    void set_state(TreePort* p, PortState state)
    {
        immutable PortState was = p._state;
        p._state = state;
        on_change(p, was);
    }

    // 17.25, except that a port which has heard a bridge is no edge until its link drops. The standard lets it become
    // one after 3 s of silence, and a port that only stopped hearing its neighbour would close a loop.
    bool bridge_detection(TreePort* p)
    {
        if (p._oper_edge || p._heard || !p._config.auto_edge || !p._send_rstp || !p._proposing || p._timers[TreePort.Timer.edge_delay])
            return false;
        p._oper_edge = true;
        return true;
    }

    void age(TreePort* p)
    {
        if (p._info == TreePort.Info.received && !p._timers[TreePort.Timer.info])
        {
            p._info = TreePort.Info.aged;
            _reselect = true;
        }
    }

    // 17.21.8, and the states of 17.27 that it leads to
    void receive_message(TreePort* p, ref const Bpdu m)
    {
        if (m.type == BpduType.topology_change)
        {
            p._rcvd_tcn = true;
            return;
        }

        immutable uint flags = message_flags(m);
        immutable Times times = message_times(m);
        immutable int order = m.priority.compare(p._port_priority);
        if ((flags & BpduFlags.role) == BpduFlags.designated)
        {
            immutable bool same_sender = is_same_bridge(m.priority, p._port_priority)
                && !((m.priority.port[0] ^ p._port_priority.port[0]) & 0xF) && m.priority.port[1] == p._port_priority.port[1];
            // Even a worse vector is superior when it comes from the port that sent the last one (17.6)
            immutable bool superior = order < 0 || (order == 0 ? times != p._port_times : same_sender);
            if (superior)
            {
                p._agreed = p._proposing = false;
                p._agree = p._agree && p._info == TreePort.Info.received && order <= 0;
                p._port_priority = m.priority;
                p._port_times = times;
                p._info = TreePort.Info.received;
                _reselect = true;
            }
            else if (order || p._info != TreePort.Info.received)
            {
                if (order && (flags & BpduFlags.learning))
                {
                    p._disputed = true;
                    p._agreed = false;
                }
                return;
            }
            p._proposed |= (flags & BpduFlags.proposal) != 0;
            p._timers[TreePort.Timer.info] = cast(ubyte)(times.message_age < times.max_age ? 3 * times.hello : 0);
            age(p);
        }
        else if (order >= 0)
        {
            p._agreed = p._config.point_to_point && (flags & BpduFlags.agreement);
            if (p._agreed)
                p._proposing = false;
        }
        else
            return;

        p._rcvd_tc |= (flags & BpduFlags.topology_change) != 0;
        p._rcvd_tc_ack |= (flags & BpduFlags.topology_change_ack) != 0;
    }

    // 17.28, 17.21.25
    void select_roles()
    {
        immutable Priority old_root = _root_priority;
        const TreePort* old_port = _root_port;
        _root_priority = _own;
        _root_times = bridge_times;
        _root_port = null;
        _reselect = false;

        for (TreePort* p = _ports; p; p = p._next)
        {
            if (p._info != TreePort.Info.received || is_same_bridge(p._port_priority, _own))
                continue;
            Priority path = p._port_priority;
            path.cost = (path.cost.bigEndianToNative!uint + p._config.path_cost).nativeToBigEndian;
            immutable int order = path.compare(_root_priority);
            if (order > 0 || (order == 0 && p._id > _root_port._id))
                continue;
            _root_priority = path;
            _root_times = p._port_times;
            ++_root_times.message_age;
            _root_port = p;
        }
        root_changed |= old_port !is _root_port || old_root.compare(_root_priority) != 0;

        for (TreePort* p = _ports; p; p = p._next)
        {
            p._designated_priority = _root_priority;
            p._designated_priority.bridge = _own.bridge;
            p._designated_priority.port = p._id.nativeToBigEndian;
            p._designated_times = _root_times;
            p._designated_times.hello = bridge_times.hello;

            if (p._info == TreePort.Info.disabled)
            {
                p._selected_role = PortRole.disabled;
                continue;
            }
            immutable int order = p._designated_priority.compare(p._port_priority);
            if (p._info == TreePort.Info.received && (p is _root_port || order >= 0))
            {
                p._selected_role = p is _root_port ? PortRole.root : is_same_bridge(p._port_priority, _own) ? PortRole.backup : PortRole.alternate;
                continue;
            }
            p._selected_role = PortRole.designated;
            immutable bool was_mine = p._info == TreePort.Info.mine;
            if (was_mine && !order && p._port_times == p._designated_times)
                continue;
            p._info = TreePort.Info.mine;
            p._proposing = p._proposed = false;
            p._agreed = p._agreed && was_mine && order <= 0;
            p._synced = p._synced && p._agreed;
            p._port_priority = p._designated_priority;
            p._port_times = p._designated_times;
            p._new_info = true;
        }
    }

    // 17.29
    bool role_transition(TreePort* p)
    {
        if (p._role != p._selected_role)
        {
            change_role(p);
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
                return agree(p) || root_transition(p);
            case PortRole.designated:
                return designated_transition(p);
        }
    }

    // While a port holds a role, the standard keeps that role's timers topped up. They start to run when it leaves.
    void change_role(TreePort* p)
    {
        final switch (p._role)
        {
            case PortRole.disabled:
                p._timers[TreePort.Timer.forward_delay] = p._designated_times.max_age;
                break;
            case PortRole.backup:
                p._timers[TreePort.Timer.recent_backup] = 2 * bridge_times.hello;
                goto case;
            case PortRole.alternate:
                start_forward_delay(p);
                break;
            case PortRole.root:
                p._timers[TreePort.Timer.recent_root] = p._designated_times.forward_delay;
                break;
            case PortRole.designated:
                break;
        }
        p._role = p._selected_role;
        set_state(p, p.is_active ? p._state : PortState.discarding);
    }

    // The standard only waits the hello time when the neighbour speaks RSTP. Stale information
    // about a lost root can circulate for longer than that, and close a loop more often.
    void start_forward_delay(TreePort* p)
    {
        p._timers[TreePort.Timer.forward_delay] = p._designated_times.forward_delay;
    }

    bool rest(TreePort* p)
    {
        if (p._synced && !p._sync && !p._re_root && !p._timers[TreePort.Timer.recent_root])
            return false;
        p._synced = true;
        p._sync = p._re_root = false;
        p._timers[TreePort.Timer.recent_root] = 0;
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

    bool root_transition(TreePort* p)
    {
        if (p._state != PortState.forwarding)
        {
            if (!p._re_root)
            {
                for (TreePort* q = _ports; q; q = q._next)
                    q._re_root = true;
                return true;
            }
            // The standard also waits for former root ports to stop forwarding. Here they have:
            // they see _re_root in the pass that sets it or the next, and this port needs two more.
            if (!p._timers[TreePort.Timer.forward_delay] || !p._timers[TreePort.Timer.recent_backup])
                return advance(p);
        }
        else if (p._re_root)
        {
            p._re_root = false;
            return true;
        }
        return false;
    }

    bool designated_transition(TreePort* p)
    {
        immutable bool discarding = p._state == PortState.discarding, forwarding = p._state == PortState.forwarding;
        if (!forwarding && !p._agreed && !p._proposing && !p._oper_edge)
        {
            p._proposing = true;
            p._timers[TreePort.Timer.edge_delay] = p._config.point_to_point ? migrate_time : p._designated_times.max_age;
            p._new_info = true;
            return true;
        }
        if (p._synced ? p._sync : (discarding || p._agreed || p._oper_edge))
        {
            p._timers[TreePort.Timer.recent_root] = 0;
            p._synced = true;
            p._sync = false;
            return true;
        }
        immutable bool recent_root = p._timers[TreePort.Timer.recent_root] != 0;
        if (p._re_root && !recent_root)
        {
            p._re_root = false;
            return true;
        }
        if ((p._sync || p._re_root || p._disputed) && !p._oper_edge && !discarding)
        {
            p._disputed = false;
            start_forward_delay(p);
            set_state(p, PortState.discarding);
            return true;
        }
        if (!forwarding && (!p._timers[TreePort.Timer.forward_delay] || p._agreed || p._oper_edge) && !p._re_root && !p._sync)
            return advance(p);
        return false;
    }

    bool advance(TreePort* p)
    {
        if (p._state == PortState.discarding)
        {
            start_forward_delay(p);
            set_state(p, PortState.learning);
        }
        else
        {
            p._timers[TreePort.Timer.forward_delay] = 0;
            if (p._role == PortRole.designated)
                p._agreed = p._send_rstp;
            set_state(p, PortState.forwarding);
        }
        return true;
    }

    bool all_synced(const(TreePort)* except) const pure
    {
        for (const(TreePort)* p = _ports; p; p = p._next)
        {
            if (p !is except && (p._role != p._selected_role || (!p._synced && p._role != PortRole.root)))
                return false;
        }
        return true;
    }

    // 17.31
    bool topology_change(TreePort* p)
    {
        final switch (p._topology)
        {
            case TreePort.Topology.inactive:
                if (p._state == PortState.discarding)
                    return false;
                p._topology = TreePort.Topology.learning;
                return true;

            case TreePort.Topology.learning:
                p._rcvd_tc = p._rcvd_tcn = p._rcvd_tc_ack = p._tc_prop = false;
                if (p.is_active && p._state == PortState.forwarding && !p._oper_edge)
                {
                    start_tc(p);
                    propagate_tc(p);
                    p._new_info = true;
                    p._topology = TreePort.Topology.active;
                    return true;
                }
                if (!p.is_active)
                {
                    on_flush(p);
                    p._timers[TreePort.Timer.topology_change] = 0;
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
                        start_tc(p);
                        p._tc_ack |= p._role == PortRole.designated;
                    }
                    p._rcvd_tcn = p._rcvd_tc = false;
                    propagate_tc(p);
                    return true;
                }
                if (p._tc_prop)
                {
                    start_tc(p);
                    on_flush(p);
                    p._tc_prop = false;
                    return true;
                }
                if (p._rcvd_tc_ack)
                {
                    p._timers[TreePort.Timer.topology_change] = 0;
                    p._rcvd_tc_ack = false;
                    return true;
                }
                return false;
        }
    }

    void start_tc(TreePort* p)
    {
        if (p._timers[TreePort.Timer.topology_change])
            return;
        p._timers[TreePort.Timer.topology_change] = cast(ubyte)(p._send_rstp ? bridge_times.hello + 1 : _root_times.max_age + _root_times.forward_delay);
        p._new_info = true;
    }

    void propagate_tc(TreePort* from)
    {
        for (TreePort* p = _ports; p; p = p._next)
            if (p !is from)
                p._tc_prop = true;
    }

    // 17.26
    void transmit(TreePort* p)
    {
        if (p._info == TreePort.Info.disabled)
            return;

        immutable bool designated = p._role == PortRole.designated;
        immutable bool tc = p._timers[TreePort.Timer.topology_change] != 0;
        if (!p._timers[TreePort.Timer.hello])
        {
            p._timers[TreePort.Timer.hello] = bridge_times.hello;
            p._new_info |= designated || (p._role == PortRole.root && tc);
        }
        if (!p._new_info || p._timers[TreePort.Timer.transmit_count] >= tx_hold_count)
            return;
        p._new_info = false;

        Bpdu m;
        size_t length = Bpdu.sizeof;
        uint flags = tc ? BpduFlags.topology_change : 0;
        if (p._send_rstp)
        {
            m.protocol_version = 2;
            m.type = BpduType.rapid;
            flags |= p._role == PortRole.root ? BpduFlags.root : designated ? BpduFlags.designated : BpduFlags.alternate;
            if (p._proposing)
                flags |= BpduFlags.proposal;
            if (p._agree)
                flags |= BpduFlags.agreement;
            if (p._state != PortState.discarding)
                flags |= BpduFlags.learning;
            if (p._state == PortState.forwarding)
                flags |= BpduFlags.forwarding;
        }
        else if (designated)
        {
            length = Bpdu.version_1_length.offsetof;
            if (p._tc_ack)
                flags |= BpduFlags.topology_change_ack;
        }
        else if (p._role == PortRole.root && tc)
        {
            m.type = BpduType.topology_change;
            length = Bpdu.flags.offsetof;
        }
        else
            return;
        p._tc_ack = false;
        ++p._timers[TreePort.Timer.transmit_count];

        m.flags = cast(ubyte)flags;
        m.priority = p._designated_priority;
        m.message_age[0] = p._designated_times.message_age;
        m.max_age[0] = p._designated_times.max_age;
        m.hello[0] = p._designated_times.hello;
        m.forward_delay[0] = p._designated_times.forward_delay;
        on_send(p, (cast(const(ubyte)*)&m)[0 .. length]);
    }
}


private:

enum ubyte migrate_time = 3;
enum ubyte tx_hold_count = 6;
enum Times bridge_times = Times(0, 20, 2, 15);

bool is_same_bridge(ref const Priority a, ref const Priority b) pure
    => a.bridge[2 .. 8] == b.bridge[2 .. 8];

// Whole seconds
struct Times
{
    ubyte message_age;
    ubyte max_age;
    ubyte hello;
    ubyte forward_delay;
}

enum BpduType : ubyte
{
    config          = 0x00,
    rapid           = 0x02,
    topology_change = 0x80,
}

enum BpduFlags : ubyte
{
    topology_change     = 1 << 0,
    proposal            = 1 << 1,
    role                = 3 << 2,
    alternate           = 1 << 2,   // or backup
    root                = 2 << 2,
    designated          = 3 << 2,
    learning            = 1 << 4,
    forwarding          = 1 << 5,
    agreement           = 1 << 6,
    topology_change_ack = 1 << 7,
}

// As on the wire. The times are in 1/256ths of a second.
struct Bpdu
{
    ubyte[3] llc = [0x42, 0x42, 0x03];
    ubyte[2] protocol;
    ubyte protocol_version;
    BpduType type;
    ubyte flags;                // a topology change notification ends before this
    Priority priority;
    ubyte[2] message_age;
    ubyte[2] max_age;
    ubyte[2] hello;
    ubyte[2] forward_delay;
    ubyte version_1_length;     // a configuration BPDU ends before this
}
static assert(Bpdu.sizeof == 39 && Bpdu.alignof == 1);

const(Bpdu)* parse_bpdu(const(ubyte)[] data) pure
{
    static immutable ubyte[5] header = [0x42, 0x42, 0x03, 0, 0];

    if (data.length < Bpdu.flags.offsetof || data[0 .. 5] != header[])
        return null;
    auto m = cast(const(Bpdu)*)data.ptr;
    if (m.type == BpduType.topology_change)
        return m;
    if (m.type == BpduType.rapid ? m.protocol_version < 2 || data.length < Bpdu.sizeof : m.type != BpduType.config || data.length < Bpdu.version_1_length.offsetof)
        return null;
    if (m.message_age.bigEndianToNative!ushort >= m.max_age.bigEndianToNative!ushort || m.max_age[0] > 40 || m.forward_delay[0] > 30)
        return null;
    return m;
}

uint message_flags(ref const Bpdu m) pure
{
    // What an unknown role says counts as a Configuration BPDU (9.2.9), but its sender still speaks RSTP
    if (m.type == BpduType.rapid && (m.flags & BpduFlags.role))
        return m.flags;
    return (m.flags & (BpduFlags.topology_change | BpduFlags.topology_change_ack)) | BpduFlags.designated;
}

Times message_times(ref const Bpdu m) pure
{
    immutable ubyte hello = m.hello[0], forward_delay = m.forward_delay[0];
    return Times(cast(ubyte)(m.message_age[0] + (m.message_age[1] >> 7)), m.max_age[0], hello < 1 ? 1 : hello > 10 ? 10 : hello, forward_delay < 4 ? 4 : forward_delay);
}


version (unittest):

import urt.time;

enum BpduRole : ubyte
{
    unknown,
    alternate,
    root,
    designated,
}

struct Message
{
    BpduType type;
    BpduRole role;
    ubyte flags;
    Times times;
    Priority priority;
}

Priority vector(ulong root, uint cost, ulong bridge, ushort port = 0)
    => Priority(root.nativeToBigEndian, cost.nativeToBigEndian, bridge.nativeToBigEndian, port.nativeToBigEndian);

ulong bridge_identifier(MACAddress mac, ushort priority)
{
    ulong id = priority;
    foreach (b; mac.b)
        id = id << 8 | b;
    return id;
}

ulong bridge_id(ref const SpanningTree tree)
    => tree._own.root.bigEndianToNative!ulong;

ulong root_id(ref const SpanningTree tree)
    => tree.root_priority.root.bigEndianToNative!ulong;

uint root_path_cost(ref const SpanningTree tree)
    => tree.root_priority.cost.bigEndianToNative!uint;

bool is_root(ref const SpanningTree tree)
    => tree.root_id == tree.bridge_id;

bool decode_bpdu(const(ubyte)[] data, out Message m)
{
    const Bpdu* bpdu = parse_bpdu(data);
    if (!bpdu)
        return false;
    m.type = bpdu.type;
    if (m.type == BpduType.topology_change)
        return true;
    immutable uint flags = message_flags(*bpdu);
    m.role = cast(BpduRole)(flags >> 2 & 3);
    m.flags = cast(ubyte)(flags & ~BpduFlags.role);
    m.times = message_times(*bpdu);
    m.priority = bpdu.priority;
    return true;
}

const(ubyte)[] encode_bpdu(ref const Message m, return ref ubyte[Bpdu.sizeof] buffer)
{
    buffer[] = 0;
    buffer[0] = buffer[1] = 0x42;
    buffer[2] = 3;
    buffer[6] = m.type;
    if (m.type == BpduType.topology_change)
        return buffer[0 .. 7];
    immutable bool rapid = m.type == BpduType.rapid;
    buffer[5] = rapid ? 2 : 0;
    buffer[7] = cast(ubyte)(m.flags | (rapid ? m.role << 2 : 0));
    buffer[8 .. 16] = m.priority.root;
    buffer[16 .. 20] = m.priority.cost;
    buffer[20 .. 28] = m.priority.bridge;
    buffer[28 .. 30] = m.priority.port;
    buffer[30] = m.times.message_age;
    buffer[32] = m.times.max_age;
    buffer[34] = m.times.hello;
    buffer[36] = m.times.forward_delay;
    return buffer[0 .. rapid ? 39 : 38];
}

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

    void delegate(ubyte port, ref const Message m) nothrow @nogc on_send;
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
        ports[i].info = vector(id, 0, id, port_id(i));
        select(now);
        generate();
    }

    void receive(ubyte i, const(ubyte)[] data, MonoTime now)
    {
        Message m;
        if (!ports[i].enabled || !decode_bpdu(data, m) || m.type == BpduType.rapid)
            return;
        if (m.type == BpduType.topology_change)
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
        else if (ports[i].info.bridge.bigEndianToNative!ulong == id)
            send(i);
    }

    void update(MonoTime now)
    {
        foreach (i, ref p; ports)
        {
            if (!p.enabled)
                continue;
            if (p.info.bridge.bigEndianToNative!ulong != id && now >= p.expiry)
            {
                p.info = vector(id, 0, id, port_id(i));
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
                on_send(cast(ubyte)root_port, Message(BpduType.topology_change));
        }
    }

    MonoTime deadline() const
    {
        MonoTime next = hello_at;
        foreach (ref p; ports)
        {
            if (!p.enabled)
                continue;
            if (p.info.bridge.bigEndianToNative!ulong != id && p.expiry < next)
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
        root = vector(id, 0, id);
        root_port = -1;
        foreach (i, ref p; ports)
        {
            if (!p.enabled || p.info.bridge.bigEndianToNative!ulong == id)
                continue;
            Priority path = p.info;
            path.cost = (path.cost.bigEndianToNative!uint + 20_000).nativeToBigEndian;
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
            immutable mine = Priority(root.root, root.cost, id.nativeToBigEndian, port_id(i).nativeToBigEndian);
            immutable bool designated = i != root_port && (p.info.bridge.bigEndianToNative!ulong == id || mine.compare(p.info) < 0);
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
            if (p.enabled && p.info.bridge.bigEndianToNative!ulong == id)
                send(cast(ubyte)i);
    }

    void send(ubyte i)
    {
        Message m;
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
// After every event it asserts that no frame could circulate. With `may_loop` it times the loops instead.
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
        MonoTime next_tick;

        ubyte index(const(TreePort)* p) const
            => cast(ubyte)(p - ports.ptr);

        void send(TreePort* p, const(ubyte)[] bpdu)
        {
            net.post(&this, index(p), bpdu);
        }

        void send_classic(ubyte port, ref const Message m)
        {
            ubyte[Bpdu.sizeof] buffer = void;
            net.post(&this, port, encode_bpdu(m, buffer));
        }

        void state_changed(TreePort*, PortState)
        {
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
        ubyte[Bpdu.sizeof] data;
    }

    Node[max_nodes] nodes;
    bool[max_segments] up;
    bool may_loop;
    MonoTime loop_since;
    Duration longest_loop;
    MonoTime whole_since;
    bool whole;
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
        node.tree.on_change = &node.state_changed;
        node.tree.on_flush = &node.flush;
        node.tree.set_identity(mac, priority);
        // bridges do not tick together
        node.next_tick = now + 1.seconds + (n * 130).msecs;
    }

    void plug(ubyte segment, ubyte n, ubyte port, PortConfig config = PortConfig.init)
    {
        Node* node = &nodes[n];
        node.segment[port] = segment;
        if (!node.is_classic)
        {
            node.tree.add(&node.ports[port], cast(ushort)(port + 1));
            node.tree.configure(&node.ports[port], config);
        }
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
        check();
    }

    void link(ubyte n, ubyte port, bool value)
    {
        if (nodes[n].dead)
            return;
        if (nodes[n].is_classic)
            nodes[n].classic.link_changed(port, value, now);
        else
            nodes[n].tree.link_changed(&nodes[n].ports[port], value);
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
        do
        {
            MonoTime next = end;
            if (head != tail && frames[head % frames.length].at < next)
                next = frames[head % frames.length].at;
            foreach (ref node; nodes)
            {
                if (!node.net || node.dead)
                    continue;
                immutable due = node.is_classic ? node.classic.deadline() : node.next_tick;
                if (due && due < next)
                    next = due;
            }
            if (next > now)
                now = next;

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
                else if (now >= node.next_tick)
                {
                    node.next_tick += 1.seconds;
                    node.tree.tick();
                }
                check();
            }
        }
        while (now < end);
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
                    node.tree.receive(&node.ports[port], f.data[0 .. f.length]);
            }
        }
    }

    // Joins what forwards into groups. Joining a group to itself makes a loop.
    uint groups(out bool loop)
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
                loop |= a == b;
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
        bool loop;
        immutable bool was_whole = whole;
        whole = groups(loop) == 1 && !loop;
        if (whole && !was_whole)
            whole_since = now;
        assert(may_loop || !loop, "forwarding loop");
        if (loop_since && now - loop_since > longest_loop)
            longest_loop = now - loop_since;
        if (!loop)
            loop_since = MonoTime.init;
        else if (!loop_since)
            loop_since = now;
    }

    bool connected()
    {
        bool loop;
        return groups(loop) == 1 && !loop;
    }

    // How long after `start` the network last became whole and free of loops
    Duration recovery(MonoTime start) const
        => !whole ? now - start : whole_since > start ? whole_since - start : Duration.init;

    void power_off(ubyte n, bool drop_links)
    {
        nodes[n].dead = true;
        if (drop_links)
            set_links(n, false);
        check();
    }

    void power_on(ubyte n)
    {
        nodes[n].dead = false;
        nodes[n].next_tick = now + 1.seconds;
        set_links(n, false);
        set_links(n, true);
    }

    void set_links(ubyte n, bool value)
    {
        foreach (s; nodes[n].segment)
            if (s != ubyte.max)
                set_segment(s, value);
    }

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

// One bridge, whose neighbours are the test
struct Lone
{
nothrow @nogc:

    struct Event
    {
        size_t port;
        PortState state;
    }

    SpanningTree tree;
    TreePort[2] ports;
    Event[8] events;
    size_t count;
    Message[2] sent;

    // `first` is the port that the tree visits last
    void start(size_t first = 0)
    {
        tree.on_send = &send;
        tree.on_change = &state_changed;
        tree.on_flush = &flush;
        tree.set_identity(MACAddress(2, 0, 0, 0, 0, 9), 0x8000);
        foreach (i; 0 .. 2)
        {
            immutable size_t port = i ^ first;
            tree.add(&ports[port], cast(ushort)(port + 1));
            tree.link_changed(&ports[port], true);
        }
    }

    void hear(size_t port, Priority priority, ubyte flags = 0, BpduRole role = BpduRole.designated)
    {
        Message m = Message(BpduType.rapid, role, flags, bridge_times, priority);
        ubyte[Bpdu.sizeof] buffer = void;
        tree.receive(&ports[port], encode_bpdu(m, buffer));
    }

    void send(TreePort* p, const(ubyte)[] bpdu)
    {
        decode_bpdu(bpdu, sent[p - ports.ptr]);
    }

    void state_changed(TreePort* p, PortState was)
    {
        if (p.state != was)
            events[count++ % events.length] = Event(p - ports.ptr, p.state);
    }

    void tick(uint seconds)
    {
        foreach (_; 0 .. seconds)
            tree.tick();
    }

    void flush(TreePort*)
    {
    }
}

enum ubyte all_forwarding = BpduFlags.learning | BpduFlags.forwarding;

// Two bridges in one process, which hear each other inside on_send
struct Nested
{
nothrow @nogc:
    Nested* peer;
    SpanningTree tree;
    TreePort[2] ports;
    Message last;

    void start(Nested* peer, ubyte n)
    {
        this.peer = peer;
        tree.on_send = &send;
        tree.on_change = &state_changed;
        tree.on_flush = &flush;
        tree.set_identity(MACAddress(2, 0, 0, 0, 0, n), 0x8000);
        foreach (i, ref p; ports)
            tree.add(&p, cast(ushort)(i + 1));
    }

    void send(TreePort* p, const(ubyte)[] bpdu)
    {
        decode_bpdu(bpdu, last);
        peer.tree.receive(&peer.ports[p - ports.ptr], bpdu);
    }

    void state_changed(TreePort*, PortState)
    {
    }

    void flush(TreePort*)
    {
    }
}

// BPDU coding
unittest
{
    Message m, back;
    m.type = BpduType.rapid;
    m.role = BpduRole.designated;
    m.flags = BpduFlags.proposal | BpduFlags.learning | BpduFlags.topology_change;
    m.times = Times(3, 20, 2, 15);
    m.priority = vector(0x8000_0200_0000_0001, 20_000, 0x9000_0200_0000_0002, 0x8003);

    ubyte[Bpdu.sizeof] buffer;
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

    m.type = BpduType.config;
    m.flags = BpduFlags.topology_change_ack;
    wire = encode_bpdu(m, buffer);
    assert(wire.length == 38 && decode_bpdu(wire, back) && back == m);
    foreach (length; 0 .. wire.length)
        assert(!decode_bpdu(wire[0 .. length], back));

    static void damage(ref ubyte[46] frame, size_t offset, ubyte value)
    {
        Message ignored;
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

    // Message Age rounds to the nearest second, but is compared with Max Age as it is
    static bool age(ref ubyte[46] frame, ushort message_age, ushort max_age, out Message decoded)
    {
        ubyte[46] aged = frame;
        aged[30 .. 32] = message_age.nativeToBigEndian;
        aged[32 .. 34] = max_age.nativeToBigEndian;
        return decode_bpdu(aged, decoded);
    }
    assert(age(padded, 0x017F, 0x1400, back) && back.times.message_age == 1);
    assert(age(padded, 0x0180, 0x1400, back) && back.times.message_age == 2);
    assert(age(padded, 0x13FF, 0x1400, back) && age(padded, 0x1400, 0x1401, back));
    assert(!age(padded, 0x1400, 0x1400, back) && !age(padded, 0x1401, 0x1400, back));

    padded[7] = 0x73;
    assert(decode_bpdu(padded, back) && back.type == BpduType.rapid);
    assert(back.role == BpduRole.designated && back.flags == BpduFlags.topology_change);

    m = Message(BpduType.topology_change);
    wire = encode_bpdu(m, buffer);
    assert(wire.length == 7 && decode_bpdu(wire, back) && back.type == BpduType.topology_change);

    assert(default_path_cost(1_000_000_000) == 20_000);
    assert(default_path_cost(10_000_000) == 2_000_000);
    assert(default_path_cost(0) == 200_000_000);
    assert(default_path_cost(ulong.max) == 1);
}

// Information from the designated port of a segment replaces what it said before, even when it is worse
unittest
{
    enum ulong root = 0x1000_0200_0000_0001, neighbour = 0x8000_0200_0000_0002, other = 0x8000_0200_0000_0003;
    Lone b;
    b.start();
    b.hear(0, vector(root, 0, neighbour, 0x8001), all_forwarding);
    assert(b.ports[0].role == PortRole.root && b.ports[0].state == PortState.forwarding);

    b.hear(0, vector(root, 50_000, neighbour, 0x8001), all_forwarding);
    assert(b.tree.root_path_cost == 70_000);
    assert(b.ports[0].role == PortRole.root && b.ports[0].state == PortState.forwarding);

    // the neighbour lost the root and we are better than it
    b.hear(0, vector(neighbour | 0xF000_0000_0000_0000, 0, neighbour, 0x8001), all_forwarding);
    assert(b.tree.is_root && b.ports[0].role == PortRole.designated && b.ports[0].state == PortState.forwarding);
    b.hear(0, vector(neighbour | 0xF000_0000_0000_0000, 0, neighbour, 0x8001), all_forwarding);
    assert(b.ports[0].state == PortState.discarding, "a neighbour that forwards and doesn't accept us is in dispute");

    Lone c;
    c.start();
    c.hear(0, vector(root, 0, neighbour, 0x8001), all_forwarding);
    c.hear(0, vector(root, 50_000, other, 0x8001), all_forwarding);
    assert(c.tree.root_path_cost == 20_000, "a worse vector from another bridge changes nothing");
}

// An RST BPDU with an unknown role is used, and doesn't make its port fall back to STP
unittest
{
    enum ulong root = 0x1000_0200_0000_0001;
    Lone b;
    b.start();
    b.tick(4);
    b.sent[0] = Message.init;
    b.hear(0, vector(root, 0, root, 0x8001), 0, BpduRole.unknown);
    assert(b.tree.root_id == root && b.ports[0].role == PortRole.root && !b.ports[0].speaks_stp);
    assert(b.sent[0].type == BpduType.rapid && b.sent[0].role == BpduRole.root);
}

// An agreement ends when what was agreed gets worse, and is only passed on once every other port has agreed or stopped
unittest
{
    enum ulong root = 0x1000_0200_0000_0001, above = 0x8000_0200_0000_0002, below = 0x8000_0200_0000_000A;
    Lone b;
    b.start();
    b.hear(0, vector(root, 0, above, 0x8001), all_forwarding);
    b.hear(1, vector(root, 40_000, below, 0x8001), BpduFlags.agreement, BpduRole.root);
    assert(b.ports[0].state == PortState.forwarding && b.ports[1].state == PortState.forwarding);

    b.sent[0] = Message.init;
    b.hear(0, vector(root, 50_000, above, 0x8001), all_forwarding);
    assert(b.ports[1].state == PortState.forwarding && !(b.sent[0].flags & BpduFlags.agreement));
    b.hear(0, vector(root, 50_000, above, 0x8001), all_forwarding | BpduFlags.proposal);
    assert(b.ports[1].state == PortState.discarding && (b.sent[0].flags & BpduFlags.agreement));
}

// The age of the root's information grows by a second per bridge, rounded to the nearest
unittest
{
    enum ulong root = 0x1000_0200_0000_0001;
    static immutable ubyte[4][3] cases = [[1, 0x7F, 2, 1], [1, 0x80, 3, 1], [19, 0x80, 0, 0]];
    foreach (ref c; cases)
    {
        Lone b;
        b.start();
        Message m = Message(BpduType.rapid, BpduRole.designated, all_forwarding, bridge_times, vector(root, 0, root, 0x8001));
        ubyte[Bpdu.sizeof] buffer;
        encode_bpdu(m, buffer);
        buffer[30] = c[0];
        buffer[31] = c[1];
        b.tree.receive(&b.ports[0], buffer);
        assert(b.tree.is_root == !c[3], "information is used until its age passes Max Age");
        assert(b.sent[1].times.message_age == c[2]);
    }
}

// The old root port stops before the new one starts
unittest
{
    enum ulong old_root = 0x2000_0200_0000_0001, new_root = 0x1000_0200_0000_0002;
    foreach (first; 0 .. 2)
    {
        Lone b;
        b.start(first);
        b.hear(0, vector(old_root, 0, old_root, 0x8001), all_forwarding);
        assert(b.ports[0].state == PortState.forwarding);

        b.count = 0;
        b.hear(1, vector(new_root, 0, new_root, 0x8001), all_forwarding);
        assert(b.ports[0].role == PortRole.designated && b.ports[1].role == PortRole.root);
        assert(b.count == 3 && b.events[0] == Lone.Event(0, PortState.discarding));
        assert(b.events[1] == Lone.Event(1, PortState.learning) && b.events[2] == Lone.Event(1, PortState.forwarding));
    }
}

// A port that was a backup until now waits before it becomes a forwarding root port
unittest
{
    enum ulong root = 0x1000_0200_0000_0001;
    Lone b;
    b.start();
    b.hear(1, b.sent[0].priority);
    assert(b.ports[1].role == PortRole.backup);
    b.hear(1, vector(root, 0, root, 0x8001), all_forwarding);
    assert(b.ports[1].role == PortRole.root && b.ports[1].state == PortState.discarding);

    b.tick(3);
    assert(b.ports[1].state == PortState.discarding);
    b.tick(1);
    assert(b.ports[1].state == PortState.forwarding);
}

// Every answer that arrives while a BPDU is being sent is acted on at once
unittest
{
    Nested a, b;
    a.start(&b, 1);
    b.start(&a, 2);
    foreach (i; 0 .. 2)
    {
        b.tree.link_changed(&b.ports[i], true);
        a.tree.link_changed(&a.ports[i], true);
        assert(a.ports[i].state == PortState.forwarding && (a.last.flags & BpduFlags.forwarding));
    }
    assert(a.tree.is_root && b.tree.root_id == a.tree.bridge_id);
    assert(b.ports[0].role == PortRole.root && b.ports[0].state == PortState.forwarding);
    assert(b.ports[1].role == PortRole.alternate && b.ports[1].state == PortState.discarding);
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
    net.nodes[1].tree.configure(&net.nodes[1].ports[1], cheap);
    net.run(1.seconds);
    assert(net.connected && net.role(1, 1) == PortRole.root && net.role(1, 0) == PortRole.alternate);

    PortConfig normal, preferred = { priority: 0x10 };
    net.nodes[1].tree.configure(&net.nodes[1].ports[1], normal);
    net.nodes[0].tree.configure(&net.nodes[0].ports[1], preferred);
    net.run(3.seconds);
    assert(net.connected && net.role(1, 1) == PortRole.root);

    net.nodes[1].tree.set_identity(MACAddress(2, 0, 0, 0, 0, 1), 0x1000);
    net.run(3.seconds);
    assert(net.connected && net.nodes[1].tree.is_root && !net.nodes[0].tree.is_root);

    net.nodes[0].tree.remove(&net.nodes[0].ports[1]);
    net.nodes[0].segment[1] = ubyte.max;
    net.run(1.seconds);
    assert(net.connected);
    net.nodes[0].tree.remove(&net.nodes[0].ports[0]);
    assert(net.nodes[0].tree.is_root);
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
    net.run(33.seconds);
    assert(net.state(0, 0) == PortState.learning, "max age, then the forward delay");
    net.run(2.seconds);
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
        assert(net.nodes[0].classic.root.root == net.nodes[2].tree.root_priority.root);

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
    assert(net.role(2, 1) == PortRole.designated && !net.nodes[2].ports[1].is_edge && net.state(1, 1) == PortState.discarding);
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
                net.nodes[n].tree.configure(&net.nodes[n].ports[random(seed, 3)], config);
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

// RSTP can close a loop while out-of-date information about a lost root still circulates. The port that closed it
// hears from its neighbour, or drops what it last heard, within three hello times.
enum Duration loop_limit = 6.seconds;
// Out-of-date information is gone after max age, and then ports without an agreement take two forward delays
enum Duration recovery_limit = 50.seconds;

// An interruption counts towards the recovery time however short it is
unittest
{
    Network* net = new_network();
    scope(exit) free_network(net);
    net.add_bridge(0, 0x1000);
    net.add_bridge(1, 0x2000);
    net.cable(0, 0, 0, 1, 0);
    net.run(60.seconds);
    immutable MonoTime start = net.now;
    net.run(recovery_limit + 20.msecs);
    assert(net.recovery(start) == Duration.init);
    net.set_segment(0, false);
    assert(!net.connected);
    net.run(10.msecs);
    net.set_segment(0, true);
    net.run(60.msecs);
    assert(net.connected && net.recovery(start) > recovery_limit);
}

// The root of a mesh loses power, loses its links or gets a worse priority, and comes back
unittest
{
    foreach (uint seed; 1 .. 11)
    {
        Network* net = new_mesh();
        scope(exit) free_network(net);
        net.may_loop = true;
        net.run(60.seconds);
        foreach (round; 0 .. 30)
        {
            ubyte root;
            foreach (ubyte n; 0 .. 6)
                if (net.nodes[n].tree.is_root)
                    root = n;
            immutable uint how = random(seed, 3);
            immutable MonoTime lost = net.now;
            if (how == 2)
                net.nodes[root].tree.set_identity(MACAddress(2, 0, 0, 0, 0, root), 0xF000);
            else
                net.power_off(root, how == 1);
            net.run(60.seconds);
            assert(net.recovery(lost) <= recovery_limit);

            immutable MonoTime back = net.now;
            if (how == 2)
                net.nodes[root].tree.set_identity(MACAddress(2, 0, 0, 0, 0, root), cast(ushort)(random(seed, 15) << 12));
            else
                net.power_on(root);
            immutable uint n = random(seed, 6);
            PortConfig config = { path_cost: 1 + random(seed, 40_000) };
            net.nodes[n].tree.configure(&net.nodes[n].ports[random(seed, 3)], config);
            net.run(60.seconds);
            assert(net.recovery(back) <= recovery_limit);
        }
        assert(net.longest_loop <= loop_limit);
    }
}

// Links, power, priorities and path costs of a mesh change before it has settled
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
                    net.nodes[n].tree.set_identity(MACAddress(2, 0, 0, 0, 0, n), cast(ushort)(random(seed, 16) << 12));
                else if (action == 1)
                {
                    PortConfig config = { path_cost: 1 + random(seed, 40_000) };
                    net.nodes[n].tree.configure(&net.nodes[n].ports[random(seed, 3)], config);
                }
                else if (action == 2)
                    net.power_off(n, true);
                else
                {
                    immutable s = cast(ubyte)random(seed, mesh_cables.length);
                    net.set_segment(s, !net.up[s]);
                }
                net.run(msecs(random(seed, round & 1 ? 20 : 3000)));
            }
            immutable MonoTime settling = net.now;
            foreach (ubyte n; 0 .. 6)
                if (net.nodes[n].dead)
                    net.power_on(n);
            foreach (ubyte s; 0 .. mesh_cables.length)
                if (!net.up[s])
                    net.set_segment(s, true);
            net.run(60.seconds);
            assert(net.recovery(settling) <= recovery_limit);
        }
        assert(net.longest_loop <= loop_limit);
    }
}
