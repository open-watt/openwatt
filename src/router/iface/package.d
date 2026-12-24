module router.iface;

import urt.array;
import urt.conv;
import urt.driver.wifi : WifiScanResult;
import urt.inet : AddressFamily, InetAddress, InetScopeProvider, register_inet_scope_provider;
import urt.lifetime;
import urt.map;
import urt.mem;
import urt.mem.pagepool : Page, page_alloc;
import urt.mem.ring;
import urt.meta.enuminfo : bitfield;
import urt.meta.nullable;
import urt.si.quantity;
import urt.si.unit;
import urt.string;
import urt.string.format;
import urt.time;

import manager : resolve_element;
import manager.base;
import manager.collection;
import manager.console;
import manager.element : Element, ElementLifecycleEvent, register_element_lifecycle_handler;
import manager.id : EID;
import manager.features;
import manager.panel : LightEffect;
import manager.plugin;

import router.iface.endpoint;
import router.iface.ethernet;
import router.iface.group;
import router.iface.udp;
import router.iface.vlan;
import router.stream : free_tx_chain, Stream;

public import router.iface.packet;
public import router.status;

// package modules...
public static import router.iface.bridge;
public static import router.iface.endpoint;
public static import router.iface.ethernet;
public static import router.iface.group;
public static import router.iface.udp;
public static import router.iface.vlan;
public static import router.iface.wifi;
public static import router.iface.wpan;

nothrow @nogc:

alias Milliseconds = Quantity!(float, ScaledUnit(Second, -3));

enum BufferOverflowBehaviour : byte
{
    drop_oldest,    // drop oldest data in buffer
    drop_newest,    // drop newest data in buffer (or don't add new data to full buffer)
    fail            // cause the call to fail
}

enum PacketDirection : ubyte
{
    incoming = 1,
    outgoing = 2,
    both = incoming | outgoing,
}

@bitfield enum InterfaceCaps : ushort
{
    none     = 0,
    ethernet = 1 << 0, // attaches to an ethernet segment; marshals exotic packets over the OW ethertype
    reliable = 1 << 1, // delivery is acknowledged and retransmitted; loss surfaces as an error, never silently
    ordered  = 1 << 2, // frames are delivered in transmit order
    hw_timestamp = 1 << 3, // creation_time of a received packet is when the MAC saw it, not when software did
    tx_checksum = 1 << 4, // the MAC completes a TCP or UDP checksum left pending
}

enum MessageState
{
    queued,
    in_flight,
    complete,
    failed,
    delivery_failed,
    aborted,
    timeout,
    expired,
    dropped
}

alias MessageCallback = void delegate(int msg_handle, MessageState state) nothrow @nogc;
alias IncomingPacketHandler = void delegate(Packet* p, BaseInterface i) nothrow @nogc;
// Submit a frame through forward() if tx_ready admits its class; a turn admits one. Return true to be invited again.
alias TxHandler = bool delegate(BaseInterface sink) nothrow @nogc;

struct WpanNetwork
{
    ubyte[8] extended_pan_id;
    ushort pan_id;
    ubyte lqi;
    bool allow_join;
}

struct ScanResult
{
    enum Kind : ubyte
    {
        wifi,
        wpan,
        peak,
        noise_floor,
        strongest_ap,
    }

    Kind kind;
    byte dbm;
    ushort channel;
    union
    {
        const(WifiScanResult)* wifi;
        const(WpanNetwork)* wpan;
    }
}

// Told of each result as it is heard, then of a null one as the scan ends, ok telling whether it ran to completion.
alias ScanResultHandler = void delegate(const(ScanResult)* result, bool ok) nothrow @nogc;

enum has_radio_scan = has!"zigbee" || (has!"wifi_radio" && has!"shell");

// Embedded in its producer, which must not move while it waits.
struct TxWaiter
{
nothrow @nogc:
    this(TxHandler handler) pure
    {
        this.handler = handler;
    }

    bool waiting() const pure
        => _sink !is null;

    void cancel()
    {
        if (_sink)
            _sink.unlink(this);
    }

    TxHandler handler;

private:
    TxWaiter* _next;
    BaseInterface _sink;
}

// tx_floor() when no class is admitted
enum ubyte tx_full = 8;

version (pcap_cli)
{
    enum uint capture_max_payload_bytes = 512;

    void write_capture_line(Session session, MonoTime begun, MonoTime timestamp, const(char)[] iface, PacketDirection direction, const(char)[] header, const(ubyte)[] payload, uint payload_bytes)
    {
        size_t shown = payload.length < payload_bytes ? payload.length : payload_bytes;
        char[capture_max_payload_bytes * 3] payload_buffer = void;
        const(char)[] payload_text = payload[0 .. shown].toHexString(payload_buffer[], 1);
        long elapsed_ms = (timestamp - begun).as!"msecs";
        if (elapsed_ms < 0)
            elapsed_ms = 0;

        session.write_line("+", elapsed_ms, "ms ", direction, " ", iface, " ", header, " len=", payload.length, shown ? " data=" : "", payload_text, shown < payload.length ? " ..." : "");
    }
}

__gshared IncomingPacketHandler[PacketType.count] _frame_handlers;

bool register_frame_handler(PacketType type, IncomingPacketHandler handler)
{
    if (_frame_handlers[type] !is null)
        return false;
    _frame_handlers[type] = handler;
    return true;
}

void unregister_frame_handler(PacketType type)
{
    _frame_handlers[type] = null;
}


struct TagAllocator
{
nothrow @nogc pure:
    int alloc()
    {
        foreach (_; 0 .. 255)
        {
            ++_next;
            if (_next == 0)
                _next = 1;
            if (!(_in_use[_next / _tag_bits] & (size_t(1) << (_next % _tag_bits))))
            {
                _in_use[_next / _tag_bits] |= size_t(1) << (_next % _tag_bits);
                return _next;
            }
        }
        return -1;
    }

    void free(ubyte tag)
    {
        _in_use[tag / _tag_bits] &= ~(size_t(1) << (tag % _tag_bits));
    }

private:
    enum _tag_bits = size_t.sizeof * 8;

    ubyte _next;
    size_t[256 / _tag_bits] _in_use;
}


struct PacketFilter
{
nothrow @nogc:
    PacketType type = PacketType.ethernet;
    PacketDirection direction = PacketDirection.incoming;
    MACAddress src;
    MACAddress dst;
    ushort ether_type;
    ushort ether_type_2;
    ushort vlan;

    bool match(const(Packet)* p)
    {
        if (type != PacketType.unknown)
        {
            if (type != p.type)
                return false;
            if (type == PacketType.ethernet)
            {
                if (ether_type)
                {
                    if (p.eth.ether_type != ether_type)
                    {
                        if (!ether_type_2 || p.eth.ether_type != ether_type_2)
                            return false;
                    }
                }
                else
                    debug assert(ether_type_2 == 0, "ether_type must be set if ether_type_2 is set!");
                if (src && p.eth.src != src)
                    return false;
                if (dst && p.eth.dst != dst)
                    return false;
            }
        }
        if (vlan && p.vid != vlan)
            return false;
        return true;
    }
}

struct InterfaceSubscriber
{
    alias PacketHandler = void delegate(const(Packet)* p, BaseInterface i, PacketDirection dir, void* u) nothrow @nogc;

    PacketFilter filter;
    PacketHandler recv_packet;
    void* user_data;
}

// MAC: 02:xx:xx:ra:nd:yy
//      02:13:37:xx:xx:yy
//      02:AC:1D:xx:xx:yy
//      02:C0:DE:xx:xx:yy
//      02:BA:BE:xx:xx:yy
//      02:DE:AD:xx:xx:yy
//      02:FE:ED:xx:xx:yy
//      02:B0:0B:xx:xx:yy

MACAddress generate_mac_address(const(char)[] name)
{
    import urt.crc;
    import manager.system : node_id;
    alias crc_fun = calculate_crc!(Algorithm.crc32_iso_hdlc);

    enum ushort MAGIC = 0x1337;

    // seeded by the node id: interfaces share names across nodes ("ether1" everywhere),
    // and two stations on one segment must never derive the same address
    uint crc = crc_fun(name);
    ulong id = node_id();
    crc ^= cast(uint)id ^ cast(uint)(id >> 32);
    MACAddress addr = MACAddress(0x02, MAGIC >> 8, MAGIC & 0xFF, crc & 0xFF, (crc >> 8) & 0xFF, crc >> 24);
    if (addr.b[5] < 100 || addr.b[5] >= 240)
        addr.b[5] ^= 0x80;
    return addr;
}

class BaseInterface : ActiveObject
{
    version (pcap_binary)
        alias PcapProperties = AliasSeq!(Prop!("pcap", pcap));
    else
        alias PcapProperties = AliasSeq!();

    alias Properties = AliasSeq!(Prop!("caps", caps),
                                 Prop!("actual-mtu", actual_mtu, null, "d"),
                                 Prop!("mtu", mtu, null, "d"),
                                 Prop!("l2mtu", l2mtu, null, "d"),
                                 Prop!("max-l2mtu", max_l2mtu, null, "d"),
                                 PcapProperties,
                                 Prop!("led", led),
                                 Prop!("last-status-change-time", last_status_change_time, "status"),
                                 Prop!("connected", connected, "status", "d"),
                                 Prop!("link-status", link_status, "status", "d"),
                                 Prop!("link-downs", link_downs, "status"),
                                 Prop!("tx-link-speed", tx_link_speed, "status"),
                                 Prop!("rx-link-speed", rx_link_speed, "status"),
                                 Prop!("tx-bytes", tx_bytes, "traffic", "d"),
                                 Prop!("rx-bytes", rx_bytes, "traffic", "d"),
                                 Prop!("tx-packets", tx_packets, "traffic", "d"),
                                 Prop!("rx-packets", rx_packets, "traffic", "d"),
                                 Prop!("tx-dropped", tx_dropped, "traffic", "d"),
                                 Prop!("rx-dropped", rx_dropped, "traffic", "d"),
                                 Prop!("tx-rate", tx_rate, "traffic", "d"),
                                 Prop!("rx-rate", rx_rate, "traffic", "d"),
                                 Prop!("tx-rate-max", tx_rate_max, "traffic"),
                                 Prop!("rx-rate-max", rx_rate_max, "traffic"),
                                 Prop!("avg-queue-time", avg_queue_time, "traffic"),
                                 Prop!("avg-service-time", avg_service_time, "traffic"),
                                 Prop!("max-service-time", max_service_time, "traffic"));
nothrow @nogc:

    ~this() {}

    enum type_name = "interface";
    enum path = "/interface";
    enum collection_id = CollectionType.interface_;

    this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(type_info, id, flags);
    }

    // Properties...

    // the packet size requested from and accepted by producers; it may exceed l2mtu, which bounds it in actual_mtu
    final ushort mtu() const pure
        => _mtu;
    final const(char)[] mtu(ushort value)
    {
        if (value == 0)
            return "mtu must be at least 1";
        _mtu = value;
        mark_set!(typeof(this), [ "mtu", "actual-mtu" ])();
        on_mtu_changed();
        return null;
    }
    final ushort actual_mtu() const pure
    {
        ushort room = cast(ushort)(_l2mtu - l2_header);
        return _mtu < room ? _mtu : room;
    }

    // what the link carries, including the l2_header the interface adds; set by the driver, 65535 where the
    // interface imposes no limit
    final ushort l2mtu() const pure
        => _l2mtu;
    // TODO: the largest jumbo the hardware takes, once l2mtu is writable on Ethernet
    final ushort max_l2mtu() const pure
        => _max_l2mtu;

    // TODO: maybe we should make the pcap instance a normal collection item?
//    final const(char)[] pcap() const pure
//    {
//        assert(false, "TODO: we need to store the pcap thing!");
//    }
    version (pcap_binary)
    final const(char)[] pcap(const(char)[] value)
    {
        // TODO: unsubscribe from old pcap interface, if any...
        import router.pcap;
        PcapInterface* cap = get_module!PcapModule.findInterface(value);
        if (!cap)
            return tconcat("Failed to attach pcap interface '", value, "' to '", name, "'; doesn't exist");
        else
            cap.subscribe_interface(this);
        mark_set!(typeof(this), "pcap")();
        return null;
    }

    final const(char)[] led() const pure
        => _led[];
    final void led(const(char)[] value)
    {
        if (_led[] == value)
            return;
        locate(Duration.zero);
        show_link(false);
        _led = value.make_string();
        bind_led();
        mark_set!(typeof(this), "led")();
        show_link(link_up);
    }

    // zero ends it; Duration.max blinks until ended
    final void locate(Duration duration)
    {
        if (!_led)
            return;
        g_app.cancel(&locate_elapsed);
        show_locate(duration != Duration.zero);
        if (duration != Duration.zero && duration != Duration.max)
            g_app.schedule(getTime() + duration, &locate_elapsed);
    }

    final SysTime last_status_change_time() const => _status.link_status_change_time;
    final ConnectionStatus connected() const => _status.connected;
    final LinkStatus link_status() const => _status.link_status;
    final bool link_up() const => _status.link_status == LinkStatus.up;
    final ulong link_downs() const => _status.link_downs;
    final ulong tx_link_speed() const => _status.tx_link_speed;
    final ulong rx_link_speed() const => _status.rx_link_speed;
    final ulong tx_bytes() const => _status.tx_bytes;
    final ulong rx_bytes() const => _status.rx_bytes;
    final ulong tx_packets() const => _status.tx_packets;
    final ulong rx_packets() const => _status.rx_packets;
    final ulong tx_dropped() const => _status.tx_dropped;
    final ulong rx_dropped() const => _status.rx_dropped;
    final ulong rx_rate() const => _status.rate.rx;
    final ulong tx_rate() const => _status.rate.tx;
    final ulong tx_rate_max() const => _status.rate.tx_max;
    final ulong rx_rate_max() const => _status.rate.rx_max;
    final Milliseconds avg_queue_time() const => Milliseconds(float(_status.avg_queue_us) / 1000);
    final Milliseconds avg_service_time() const => Milliseconds(float(_status.avg_service_us) / 1000);
    final Milliseconds max_service_time() const => Milliseconds(float(_status.max_service_us) / 1000);

    // API...

    final ref const(IfStatus) status() const pure
        => _status;

    final void reset_counters()
    {
        _status.link_downs = 0;
        _status.tx_bytes = 0;
        _status.rx_bytes = 0;
        _status.tx_packets = 0;
        _status.rx_packets = 0;
        _status.tx_dropped = 0;
        _status.rx_dropped = 0;
        _status.rate.reset();
        _status.avg_queue_us = 0;
        _status.avg_service_us = 0;
        _status.max_service_us = 0;

        mark_set!(typeof(this), [ "link-downs", "tx-bytes", "rx-bytes", "tx-packets", "rx-packets", "tx-dropped", "rx-dropped",
                                  "tx-rate", "rx-rate", "tx-rate-max", "rx-rate-max", "avg-queue-time", "avg-service-time", "max-service-time" ]);
    }

    override const(char)[] status_message() const
        => running ? "Running" : super.status_message();

    void heartbeat(MonoTime now)
    {
        enum rate_props = prop_index!(typeof(this), "tx-rate");
        static assert(prop_mask!(typeof(this), [ "tx-rate", "rx-rate", "tx-rate-max", "rx-rate-max" ]) == ulong(0xF) << rate_props);
        ulong dirty = ulong(_status.rate.sample(now, _status.tx_bytes, _status.rx_bytes)) << rate_props;
        if (dirty)
        {
            _props_set |= dirty;
            _mark_dirty(dirty);
        }
    }

    final void set_master(ObjectRef!BaseInterface master, byte slave_id)
    {
        if (_master.name == master.name)
        {
            _slave_id = slave_id;
            subscribe_master();
            return;
        }
        unsubscribe_master();
        _master = master;
        _slave_id = slave_id;
        if (master.name.length)
            _flags |= ObjectFlags.slave;
        else
            _flags &= ~ObjectFlags.slave;
        mark_set!(typeof(this), "flags")();
        subscribe_master();
    }

    // Process-local zone identity: the InetAddress scope id that names this interface.
    // Dense, never reclaimed, and re-claimed by a same-name recreation; see interface_for_scope.
    final uint scope_id() const pure
        => id.slot;

    // OS netdev ifindex, set by a platform backend (e.g. the Linux kernel-bridge
    // offload) when this interface is backed by a kernel netdev that isn't a
    // LinuxRawEthernet. The IP mirror resolves it via this accessor.
    final int kernel_ifindex() const pure
        => _kernel_ifindex;
    // Windows numbers IPv4 and IPv6 bindings separately; everywhere else one index serves both.
    final int kernel_ifindex6() const pure
    {
        version (Windows)
            return _kernel_ifindex6;
        else
            return _kernel_ifindex;
    }
    final void set_kernel_ifindex(int idx, int idx6 = 0)
    {
        _kernel_ifindex = idx;
        version (Windows)
            _kernel_ifindex6 = idx6;
    }

    // alias the base functions into this scope to merge the overload sets
    alias subscribe = typeof(super).subscribe;
    alias unsubscribe = typeof(super).unsubscribe;

    final bool subscribe(InterfaceSubscriber.PacketHandler packet_handler, ref const PacketFilter filter, void* user_data = null)
    {
        if (_num_subscribers >= _subscribers.length)
        {
            log.error("subscriber table full (", cast(uint)_subscribers.length, " slots); refusing subscription");
            return false;
        }
        foreach (i, ref sub; _subscribers)
        {
            ubyte bit = cast(ubyte)(1 << i);
            if (_subscriber_mask & bit)
                continue;
            sub = InterfaceSubscriber(filter, packet_handler, user_data);
            _subscriber_mask |= bit;
            if (++_num_subscribers == 1)
                on_subscribers_changed(true);
            return true;
        }
        return false;
    }

    final void unsubscribe(InterfaceSubscriber.PacketHandler packet_handler)
    {
        foreach (i, ref sub; _subscribers)
        {
            ubyte bit = cast(ubyte)(1 << i);
            if ((_subscriber_mask & bit) && sub.recv_packet is packet_handler)
            {
                _subscriber_mask &= ~bit;
                for (auto dispatch = _subscriber_dispatch; dispatch; dispatch = dispatch.previous)
                    dispatch.pending &= ~bit;
                sub = InterfaceSubscriber.init;
                if (--_num_subscribers == 0)
                    on_subscribers_changed(false);
                return;
            }
        }
    }

    // Fired only on the 0<->1 subscriber transition. Default no-op leaves
    // standalone interfaces untouched; BridgeInterface overrides it to drive
    // CPU-port promisc on demand.
    protected void on_subscribers_changed(bool any)
    {
    }

    // Room for one maximum-sized frame of the class, including transport framing.
    final bool tx_ready(PCP pcp = PCP.be) const
        => !_tx_spent && pcp_priority_map[pcp] >= tx_floor();

    // Lowest priority rank admitted now, or tx_full.
    ubyte tx_floor() const
        => 0;

    // A stopped interface takes no waiters: offline() is what unlinks them before it is freed.
    final void wait_tx(ref TxWaiter waiter)
    {
        if (!running)
            return;
        if (waiter._sink !is this)
        {
            waiter.cancel();
            waiter._sink = this;
        }
        if (!linked(&waiter))
            append(&waiter);
        if (_tx_inviting)
            _tx_demand = true;
        else
            invite_tx();
    }

    // A pass repeats on progress, a frame admitted or the floor fallen; demand left over resumes on the next loop pass.
    final void invite_tx()
    {
        if (_tx_inviting)
            return;
        _tx_inviting = true;
        defer_tx(false);
        bool again;
        do
        {
            _tx_admitted = false;
            _tx_demand = false;
            ubyte floor = tx_floor();
            size_t turns = 0;
            for (TxWaiter* w = _tx_head; w; w = w._next)
                ++turns;
            // a waiter the floor refused keeps its place ahead of those that sent, so the next slot is its
            TxWaiter* sent_first = null;
            for (; turns && _tx_head && running && tx_floor() < tx_full; --turns)
            {
                TxWaiter* w = _tx_head;
                _tx_head = w._next;
                if (!_tx_head)
                    _tx_tail = null;
                w._next = null;
                _tx_bounced = false;
                bool more = w.handler(this);
                bool sent = _tx_spent;
                _tx_spent = false;
                if (w._sink !is this)
                    continue;
                if (linked(w))
                {
                    if (sent && !sent_first)
                        sent_first = w;
                    else if (!sent && sent_first)
                    {
                        remove(w);
                        insert_before(w, sent_first);
                    }
                    continue;
                }
                if (!more || !running || _tx_bounced)
                {
                    w._sink = null;
                    continue;
                }
                if (sent || !sent_first)
                {
                    append(w);
                    if (sent && !sent_first)
                        sent_first = w;
                }
                else
                    insert_before(w, sent_first);
            }
            again = _tx_admitted || tx_floor() < floor;
        }
        while (again && _tx_head && running && tx_floor() < tx_full);
        _tx_inviting = false;
        if (_tx_demand && _tx_head && running && tx_floor() < tx_full)
            defer_tx(true);
    }

    final void invite_tx_later()
    {
        if (_tx_head && running)
            defer_tx(true);
    }

    int forward(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null)
    {
        packet = admit(packet, callback);
        if (!packet)
            return -1;

        fire_subscribers(packet, PacketDirection.outgoing);

        int result = -1;
        if (Packet* writable = packet_mutable(packet))
            result = transmit(writable, callback, queue_policy);
        else
            add_tx_drop();
        if (result >= 0)
        {
            _tx_admitted = true;
            _tx_spent = _tx_inviting;
        }
        if (result <= 0 && callback)
            callback(result, result == 0 ? MessageState.complete : MessageState.failed);
        return result;
    }

    void abort(int msg_handle, MessageState reason = MessageState.aborted)
    {
        debug assert(msg_handle > 0, "Invalid message handle");
        assert(false, "Interface does not support message cancellation");
    }

    MessageState msg_state(int msg_handle) const
    {
        assert(msg_handle == 0, "Invalid message handle");
        return MessageState.complete;
    }

    final InterfaceCaps caps() const pure
        => _caps;

    ushort pcap_type() const
        => 0;

    void pcap_write(const(Packet)* packet, PacketDirection dir, scope void delegate(scope const void[] packet_data) nothrow @nogc sink) const
    {
    }


protected:
    IfStatus _status;
    InterfaceCaps _caps;
    ushort _mtu = default_mtu;
    ushort _l2mtu = ushort.max;
    ushort _max_l2mtu = ushort.max;

    BufferOverflowBehaviour _send_behaviour;
    BufferOverflowBehaviour _recv_behaviour;

    enum ushort default_mtu = 1500;

    void on_mtu_changed() {}

    ushort l2_header() const pure
        => 0;

    final bool mtu_configured() const pure
        => (_props_set & (ulong(1) << prop_index!(BaseInterface, "mtu"))) != 0;

    // an mtu the user has not configured follows the link: l2mtu less its header, or default_mtu where nothing
    // limits the link
    // every forward() passes this first: a packet the link can send and the caller may edit, or null having dropped it
    final Packet* admit(Packet* packet, MessageCallback callback)
    {
        if (running && packet.length <= actual_mtu)
        {
            if (Packet* writable = packet_mutable(packet))
                return writable;
        }
        else
            packet_free(packet);
        if (running)
            add_tx_drop();
        if (callback)
            callback(-1, MessageState.failed);
        return null;
    }

    final void set_l2mtu(ushort value)
        => set_l2mtu(value, value);

    final void set_l2mtu(ushort value, ushort max)
    {
        _l2mtu = value;
        _max_l2mtu = max;
        ulong dirty = prop_mask!(BaseInterface, [ "l2mtu", "max-l2mtu", "actual-mtu" ]);
        if (!mtu_configured)
        {
            _mtu = value == ushort.max ? default_mtu : cast(ushort)(value - l2_header);
            dirty |= prop_mask!(BaseInterface, [ "mtu" ]);
        }
        _mark_dirty(dirty);
    }

    override void online()
    {
        subscribe_master();
        _status.rate.rebase();
        if (carrier())
            set_link(true);
    }

    override void offline()
    {
        locate(Duration.zero);
        unsubscribe_master();
        set_link(false);
        _status.rate.tx = 0;
        _status.rate.rx = 0;
        _status.avg_queue_us = 0;
        _status.avg_service_us = 0;
        _status.max_service_us = 0;
        mark_set!(typeof(this), [ "tx-rate", "rx-rate", "avg-queue-time", "avg-service-time", "max-service-time" ])();

        set_link_speed(0);
        defer_tx(false);
        _tx_bounced = true;
        while (TxWaiter* w = _tx_head)
        {
            _tx_head = w._next;
            w._next = null;
            w._sink = null;
        }
        _tx_tail = null;
    }

    // An interface whose carrier is apart from its lifetime reports it here and drives set_link() while running.
    bool carrier() const
        => true;

    void link_changed(bool up)
    {
    }

    final void set_link(bool up)
    {
        if (link_up == up)
            return;
        _status.link_status = up ? LinkStatus.up : LinkStatus.down;
        _status.link_status_change_time = getSysTime();
        if (!up)
            ++_status.link_downs;
        mark_set!(typeof(this), [ "link-status", "last-status-change-time", "link-downs" ])();
        show_link(up);
        link_changed(up);
        signal_link(up);
    }

    abstract int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null);

    final void defer_tx(bool on)
    {
        if (on == _tx_deferred)
            return;
        _tx_deferred = on;
        // a unittest has no loop: it resumes by hand
        version (unittest)
            if (!g_app)
                return;
        if (on)
            g_app.schedule(getTime(), &resume_tx);
        else
            g_app.cancel(&resume_tx);
    }

    final void incoming_packet(Packet* packet)
    {
        packet = packet_mutable(packet);
        if (!packet)
            return add_rx_drop();
        if (_flags & ObjectFlags.slave)
        {
            add_rx_frame(packet.length);
            if (!_master_running)
                return drop(packet);
            BaseInterface master = _master;
            byte port = _slave_id;
            fire_subscribers(packet);
            if (!_master_running || _master !is master || _slave_id != port)
                return drop(packet);
            if (Packet* writable = packet_mutable(packet))
                master.slave_incoming(writable, port);
            else
                add_rx_drop();
            return;
        }

        ingress(packet);
    }

    // Ingress stage between reception and local delivery: switching and station
    // transforms live here. Default: everything terminates locally.
    void ingress(Packet* packet)
    {
        dispatch(packet);
    }

    final void dispatch(Packet* packet)
    {
        debug assert(!(_flags & ObjectFlags.slave), "dispatch() on a slaved interface; ingress must enter via incoming_packet()");

        add_rx_frame(packet.length);

        if (packet.has_inline_vlan_tag && !packet.promote_vlan_tag())
            return drop(packet);

        fire_subscribers(packet);
        packet = packet_mutable(packet);
        if (!packet)
            return add_rx_drop();

        while (packet.vlan_tag != VlanTag.none)
        {
            ushort vid = packet.vid;
            if (vid == 0)
            {
                packet.consume_vlan_tag();
                if (!packet.has_inline_vlan_tag)
                    break;
                if (!packet.promote_vlan_tag())
                    return drop(packet);
                continue;
            }

            if (_vlans.length > 0)
            {
                auto v = _vlans[].ptr;
                VLANInterface vif = v[0];
                if (vif.vlan == vid && vif.tag == packet.vlan_tag)
                    goto got_vlan;
                foreach (i; 1 .. _vlans.length)
                {
                    vif = v[i];
                    if (vif.vlan == vid && vif.tag == packet.vlan_tag)
                    {
                        v[i] = v[i-1];
                        v[i-1] = vif;
                        goto got_vlan;
                    }
                }
                goto no_vlan;

            got_vlan:
                vif.vlan_incoming(packet);
                return;

            no_vlan:
                return drop(packet);
            }
            return drop(packet);
        }

        if (auto handler = _frame_handlers[packet.type])
            handler(packet, this);
        else
            packet_free(packet);
    }

    final void drop(Packet* packet)
    {
        add_rx_drop();
        packet_free(packet);
    }

    void slave_incoming(Packet* packet, byte slave_id)
    {
        assert(false, "Override this method to implement a _master interface");
    }

    final void fire_subscribers(const(Packet)* packet, PacketDirection direction = PacketDirection.incoming)
    {
        if (!_num_subscribers)
            return;
        SubscriberDispatch dispatch = SubscriberDispatch(_subscriber_dispatch, _subscriber_mask);
        _subscriber_dispatch = &dispatch;
        scope (exit) _subscriber_dispatch = dispatch.previous;

        // Each active walk keeps its own membership; removal cancels pending deliveries even after slot reuse.
        foreach (i, ref subscriber; _subscribers)
        {
            ubyte bit = cast(ubyte)(1 << i);
            if (!(dispatch.pending & bit))
                continue;
            dispatch.pending &= ~bit;
            if ((subscriber.filter.direction & direction) && subscriber.filter.match(packet))
                subscriber.recv_packet(packet, this, direction, subscriber.user_data);
        }
    }

    bool bind_vlan(VLANInterface vlan_interface, bool remove)
    {
        if (remove)
        {
            foreach (i, v; _vlans[])
            {
                if (v is vlan_interface)
                {
                    _vlans.remove(i);
                    return true;
                }
            }
            return false;
        }
        debug
        {
            foreach (v; _vlans[])
                assert(!(v.tag == vlan_interface.tag && v.vlan == vlan_interface.vlan), "VLAN already bound!");
        }
        _vlans ~= vlan_interface;
        return true;
    }

    final void update_service_times(uint wait_us, uint service_us)
    {
        // EWMA: 7/8 * old + 1/8 * new
        _status.avg_queue_us = (_status.avg_queue_us*7 + wait_us) / 8;
        _status.avg_service_us = (_status.avg_service_us*7 + service_us) / 8;

        ulong dirty = ulong(1) << prop_index!(typeof(this), "avg-queue-time") |
                      ulong(1) << prop_index!(typeof(this), "avg-service-time");

        if (service_us > _status.max_service_us)
        {
            _status.max_service_us = service_us;
            dirty |= ulong(1) << prop_index!(typeof(this), "max-service-time");
        }

        _props_set |= dirty;
        _mark_dirty(dirty);
    }

    final void set_link_speed(ulong tx, ulong rx)
    {
        if (_status.tx_link_speed == tx && _status.rx_link_speed == rx)
            return;
        _status.tx_link_speed = tx;
        _status.rx_link_speed = rx;
        mark_set!(typeof(this), [ "tx-link-speed", "rx-link-speed" ])();

        // a tagged interface rides its parent's wire, so it inherits whatever rate we just learned
        foreach (v; _vlans[])
            v.set_link_speed(tx, rx);
        if (_master)
            _master.on_slave_link_speed_changed();
    }

    final void set_link_speed(ulong speed)
        => set_link_speed(speed, speed);

    void on_slave_link_speed_changed() {}

    final void add_tx_frame(size_t bytes)
    {
        ++_status.tx_packets;
        _status.tx_bytes += bytes;
        mark_set!(typeof(this), [ "tx-bytes", "tx-packets" ])();
        show_activity();
    }

    final void add_rx_frame(size_t bytes)
    {
        ++_status.rx_packets;
        _status.rx_bytes += bytes;
        mark_set!(typeof(this), [ "rx-bytes", "rx-packets" ])();
        show_activity();
    }

    final void add_tx_drop()
    {
        ++_status.tx_dropped;
        mark_set!(typeof(this), [ "tx-dropped" ])();
    }

    final int drop_tx(Packet* packet)
    {
        add_tx_drop();
        packet_free(packet);
        return -1;
    }

    final Page* frame_page(size_t length)
    {
        Page* page = page_alloc(length);
        if (!page)
            add_tx_drop();
        return page;
    }

    final int send_frame(Stream stream, Page* frame)
    {
        size_t length = frame.length;
        if (!stream)
            free_tx_chain(frame);
        else if (stream.send(frame))
        {
            add_tx_frame(length);
            return 0;
        }
        add_tx_drop();
        return -1;
    }

    final void add_rx_drop()
    {
        ++_status.rx_dropped;
        mark_set!(typeof(this), [ "rx-dropped" ])();
    }

    // TODO: this package section should be refactored out of existence!
package:
    ObjectRef!BaseInterface _master;
    byte _slave_id;
    bool _master_subscribed;
    bool _master_running;

    Packet[] _send_queue;

    final void queue_update_service_times(uint wait_us, uint service_us)
    {
        update_service_times(wait_us, service_us);
    }

//private:
protected: // TODO: should probably be private?
    struct SubscriberDispatch
    {
        SubscriberDispatch* previous;
        ubyte pending;
    }

    SubscriberDispatch* _subscriber_dispatch;
    InterfaceSubscriber[8] _subscribers;
    ubyte _subscriber_mask;
    ubyte _num_subscribers;
    bool _tx_admitted;
    bool _tx_inviting;
    bool _tx_spent;
    bool _tx_bounced;
    bool _tx_demand;
    bool _tx_deferred;
    TxWaiter* _tx_head;
    TxWaiter* _tx_tail;
    int _kernel_ifindex;    // OS netdev ifindex when a platform backend backs this interface (0 = none)
    version (Windows)
        int _kernel_ifindex6;
    Array!VLANInterface _vlans;

private:
    enum led_pulse_period = 100.msecs;

    String _led;
    EID _led_switch;
    EID _led_indicate;
    EID _led_pulse;
    MonoTime _led_pulsed;

    void resume_tx(MonoTime)
    {
        _tx_deferred = false;
        invite_tx();
    }

    bool linked(const(TxWaiter)* w) const pure
        => w._next !is null || _tx_tail is w;

    void append(TxWaiter* w)
    {
        (_tx_tail ? _tx_tail._next : _tx_head) = w;
        _tx_tail = w;
    }

    void insert_before(TxWaiter* w, TxWaiter* at)
    {
        TxWaiter* prev = null;
        TxWaiter* n = _tx_head;
        for (; n && n !is at; n = n._next)
            prev = n;
        if (!n)
            return append(w);
        w._next = at;
        (prev ? prev._next : _tx_head) = w;
    }

    void unlink(ref TxWaiter waiter)
    {
        waiter._sink = null;
        if (linked(&waiter))
            remove(&waiter);
    }

    void remove(TxWaiter* waiter)
    {
        TxWaiter* prev = null;
        for (TxWaiter* w = _tx_head; w !is waiter; w = w._next)
            prev = w;
        (prev ? prev._next : _tx_head) = waiter._next;
        if (_tx_tail is waiter)
            _tx_tail = prev;
        waiter._next = null;
    }

    // by EID, so a light that goes away is found absent rather than dangling
    void bind_led()
    {
        _led_switch = led_part("switch");
        _led_indicate = led_part("indicate");
        _led_pulse = led_part("pulse");
    }

    EID led_part(const(char)[] id)
    {
        Element* e = _led ? g_app.find_element(tconcat(_led[], '.', id)) : null;
        return e ? e.ensure_eid() : EID.invalid;
    }

    static Element* resolve(EID part)
        => part ? resolve_element(part) : null;

    void show_link(bool up)
    {
        if (Element* e = resolve(_led_switch))
            e.value(up);
    }

    void show_locate(bool on)
    {
        if (Element* e = resolve(_led_indicate))
            e.value(on ? LightEffect.blink : LightEffect.none);
    }

    void locate_elapsed(MonoTime)
    {
        show_locate(false);
    }

    // one pulse per period at most: the light blanks for half of it, and ignores traffic for the rest
    void show_activity()
    {
        if (!_led_pulse)
            return;
        MonoTime now = getTime();
        if (now - _led_pulsed < led_pulse_period)
            return;
        _led_pulsed = now;
        if (Element* e = resolve(_led_pulse))
            e.value(true);
    }

    void subscribe_master()
    {
        if (!_master_subscribed && running)
            if (auto master = dyn_cast!(router.iface.bridge.BridgeInterface)(_master.get))
            {
                master.subscribe(&master_state_change);
                _master_subscribed = true;
                _master_running = master.running;
            }
    }

    void unsubscribe_master()
    {
        _master_running = false;
        if (_master_subscribed)
        {
            if (_master)
                _master.unsubscribe(&master_state_change);
            _master_subscribed = false;
        }
    }

    void master_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.destroyed)
            unsubscribe_master();
        else if (lifecycle_signal(signal))
            _master_running = signal == StateSignal.online;
    }
}

abstract class RadioInterface : BaseInterface
{
nothrow @nogc:

    ~this() {}

    static if (has_radio_scan)
    {
        // No channels asks for all of them, and no dwell for the radio's own.
        final bool start_radio_scan(bool energy, scope const(ushort)[] channels, Duration dwell, ScanResultHandler handler)
        {
            if (!running || _scan_active)
                return false;
            _scan_active = true;
            _scan_handler = handler;
            if (begin_radio_scan(energy, channels, dwell))
                return true;
            _scan_active = false;
            _scan_handler = null;
            return false;
        }

        // The handler hears no more. The radio may take a while to be free for another scan.
        final void cancel_radio_scan()
        {
            _scan_handler = null;
            if (_scan_active)
                stop_radio_scan();
        }
    }

protected:
    this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(type_info, id, flags);
    }

    static if (has_radio_scan)
    {
        abstract bool begin_radio_scan(bool energy, scope const(ushort)[] channels, Duration dwell);

        // end_radio_scan follows once the radio is free
        abstract void stop_radio_scan();

        final void report_scan(ScanResult.Kind kind, ushort channel, byte dbm, const(void)* network = null)
        {
            if (!_scan_handler)
                return;
            ScanResult r;
            r.kind = kind;
            r.dbm = dbm;
            r.channel = channel;
            r.wifi = cast(const(WifiScanResult)*)network;
            _scan_handler(&r, true);
        }

        final void end_radio_scan(bool ok)
        {
            ScanResultHandler handler = _scan_handler;
            _scan_active = false;
            _scan_handler = null;
            if (handler)
                handler(null, ok);
        }

        override void offline()
        {
            super.offline();
            if (_scan_active)
            {
                stop_radio_scan();
                end_radio_scan(false);
            }
        }

    private:
        ScanResultHandler _scan_handler;
        bool _scan_active;
    }
}

// Zone ids (InetAddress.scope_id): an OpenWatt interface's collection slot, or foreign_scope | host
// index for a link OpenWatt does not manage. Contract: docs/wip/NETWORKING.draft.md, "Interface scope ids".
enum uint foreign_scope = 0x8000_0000;

BaseInterface interface_for_scope(uint scope_id)
{
    if (scope_id == 0 || scope_id > CID.id_mask)
        return null;
    return get_item!BaseInterface(scope_cid(scope_id));
}

BaseInterface interface_for_kernel_index(AddressFamily family, int index)
{
    if (index == 0)
        return null;
    foreach (iface; Collection!BaseInterface().values)
        if ((family == AddressFamily.ipv6 ? iface.kernel_ifindex6 : iface.kernel_ifindex) == index)
            return iface;
    return null;
}

private bool scope_to_native(AddressFamily family, uint scope_id, out uint native)
{
    if (scope_id & foreign_scope)
    {
        native = scope_id & ~foreign_scope;
        return native != 0;
    }
    BaseInterface iface = interface_for_scope(scope_id);
    if (!iface)
        return false;
    int index = family == AddressFamily.ipv6 ? iface.kernel_ifindex6 : iface.kernel_ifindex;
    if (index == 0)
        return false;
    native = uint(index);
    return true;
}

private uint scope_from_native(AddressFamily family, uint native)
{
    debug assert(native < foreign_scope, "host interface index has no foreign encoding");
    if (BaseInterface iface = interface_for_kernel_index(family, int(native)))
        return iface.scope_id;
    return foreign_scope | native;
}

// the name outlives the object: a destroyed interface's zone still prints as its name
private const(char)[] scope_name(uint scope_id, char[] buffer)
{
    if (scope_id & foreign_scope)
        return (scope_id & ~foreign_scope) ? buffer[0 .. (scope_id & ~foreign_scope).format_uint(buffer)] : null;
    return scope_id <= CID.id_mask ? get_id_dstring(scope_cid(scope_id)) : null;
}

private uint scope_parse(const(char)[] zone)
{
    BaseInterface iface = Collection!BaseInterface().get(zone);
    return iface ? iface.scope_id : 0;
}

private CID scope_cid(uint scope_id) pure
    => CID((uint(BaseInterface.collection_id) << CID.id_bits) | scope_id);

private __gshared immutable InetScopeProvider g_scope_provider = InetScopeProvider(&scope_to_native, &scope_from_native, &scope_name, &scope_parse);


struct InterfaceModule
{
    mixin DeclareStaticModule!"interface";
    static __gshared InterfaceModule module_state;
nothrow @nogc:

    void pre_init()
    {
        g_app.register_bitfield!InterfaceCaps();
        g_app.register_enum!ConnectionStatus();
        g_app.register_enum!LinkStatus();
        g_app.register_enum!VlanTag();

        g_app.console.register_collection!BaseInterface();
    }

    void init()
    {
        register_inet_scope_provider(&g_scope_provider);
        register_element_lifecycle_handler(&led_created);
        version (UseInternalIPStack) {}
        else
            register_frame_handler(PacketType.ethernet, &on_ethernet_frame);

        g_app.console.register_collection!InterfaceGroup();
        g_app.console.register_collection!UDPInterface();
        g_app.console.register_collection!VLANInterface();
        version (pcap_cli)
        {
            g_app.register_enum!PacketDirection();
            g_app.register_enum!PacketType();
            register_packet_codec!UDPFrame();
            g_app.console.register_command!(interface_capture, "capture")("/interface", &this);
        }
    }

    void post_init()
    {
        // post_init: the platform ethernet collections own the scope by now, so these extend it
        g_app.console.register_command!(ping, "ping")("/", &this);
        g_app.console.register_command!(mac_discover, "discover")("/interface/ethernet", &this);
        g_app.console.register_command!locate("/interface", &this);
        static if (has_radio_scan)
            g_app.console.register_command!scan("/interface", &this);
    }

    void deinit()
    {
        version (UseInternalIPStack) {}
        else
            unregister_frame_handler(PacketType.ethernet);

        close_udp_endpoints();
        register_inet_scope_provider(null);
    }

    void update()
    {
        Collection!BaseInterface().update_all();
        update_udp_endpoints();
        expire_mac_probes();
    }

    version (pcap_cli)
    {
        CaptureState interface_capture(Session session, BaseInterface iface, Nullable!PacketType type, Nullable!PacketDirection direction, Nullable!uint count, Nullable!Duration duration, Nullable!uint bytes)
        {
            import router.stream.console : ConsoleStream;
            if (!dyn_cast!ConsoleStream(session.stream))
            {
                session.write_line("Packet capture requires a direct system console");
                return null;
            }

            if (!iface)
            {
                session.write_line("capture requires an interface");
                return null;
            }

            PacketDirection dir = direction ? direction.value : PacketDirection.both;
            if (dir != PacketDirection.incoming && dir != PacketDirection.outgoing && dir != PacketDirection.both)
            {
                session.write_line("capture direction must be incoming, outgoing, or both");
                return null;
            }

            uint payload_bytes = bytes ? bytes.value : 64;
            if (payload_bytes > CaptureState.max_payload_bytes)
                payload_bytes = CaptureState.max_payload_bytes;

            CaptureState state = alloc!CaptureState(session, iface, PacketFilter(type ? type.value : PacketType.unknown, dir), count ? count.value : 0, duration ? duration.value : Duration.zero, payload_bytes);
            if (!state.armed)
            {
                session.write_line("interface '", iface.name[], "' has no free packet subscriber slots");
                free(state);
                return null;
            }
            session.write_line("Capturing '", iface.name[], "' (Ctrl+C to stop)");
            return state;
        }

        static final class CaptureState : CommandState
        {
        nothrow @nogc:

            enum uint max_payload_bytes = capture_max_payload_bytes;

            this(Session session, BaseInterface iface, PacketFilter filter, uint limit, Duration duration, uint payload_bytes)
            {
                super(session, null);
                _iface = iface;
                _limit = limit;
                _duration = duration;
                _payload_bytes = payload_bytes;
                _begun = getTime();
                iface.subscribe(&iface_state_change);
                _state_subscribed = true;
                _packet_subscribed = iface.subscribe(&packet_handler, filter);
                if (!_packet_subscribed)
                {
                    iface.unsubscribe(&iface_state_change);
                    _state_subscribed = false;
                }
            }

            ~this()
            {
                close();
            }

            bool armed() const pure
                => _packet_subscribed;

            override CommandCompletionState update()
            {
                if (_cancelled)
                {
                    close();
                    return CommandCompletionState.cancelled;
                }
                if (_destroyed || (_limit && _captured >= _limit) || (_duration > Duration.zero && getTime() - _begun >= _duration))
                {
                    close();
                    session.write_line(_captured, " packets captured");
                    return CommandCompletionState.finished;
                }
                return CommandCompletionState.in_progress;
            }

            override void request_cancel()
            {
                _cancelled = true;
            }

        private:
            ObjectRef!BaseInterface _iface;
            MonoTime _begun;
            Duration _duration;
            uint _limit;
            uint _payload_bytes;
            uint _captured;
            bool _packet_subscribed;
            bool _state_subscribed;
            bool _cancelled;
            bool _destroyed;

            void packet_handler(const(Packet)* packet, BaseInterface iface, PacketDirection direction, void*)
            {
                if (_cancelled || _destroyed || (_limit && _captured >= _limit))
                    return;
                ++_captured;

                char[256] header_buffer = void;
                ptrdiff_t header_len = packet.format_text(header_buffer[]);
                const(char)[] header = header_len >= 0 ? header_buffer[0 .. header_len] : "packet";

                write_capture_line(session, _begun, packet.creation_time, iface.name[], direction, header, cast(const(ubyte)[])packet.data, _payload_bytes);
            }

            void iface_state_change(ActiveObject, StateSignal signal)
            {
                if (signal == StateSignal.destroyed)
                    _destroyed = true;
            }

            void close()
            {
                BaseInterface iface = _iface.get;
                if (iface && _packet_subscribed)
                    iface.unsubscribe(&packet_handler);
                if (iface && _state_subscribed)
                    iface.unsubscribe(&iface_state_change);
                _packet_subscribed = false;
                _state_subscribed = false;
            }
        }
    }

    void locate(Session session, BaseInterface iface, Nullable!Duration duration)
    {
        if (!iface.running || !iface._led)
        {
            session.write_line(iface.name, " has no running light to locate with");
            return;
        }
        iface.locate(duration ? duration.value : Duration.max);
    }

    static if (has_radio_scan)
    {
        RadioScanState scan(Session session, RadioInterface iface, Nullable!(ushort[]) channels, Nullable!Duration dwell, Nullable!bool energy)
        {
            RadioScanState state = alloc!RadioScanState(session, iface);
            if (!iface.start_radio_scan(energy ? energy.value : false, channels ? channels.value : null, dwell ? dwell.value : Duration.zero, &state.on_result))
                state.on_result(null, false);
            return state;
        }

        static final class RadioScanState : CommandState
        {
        nothrow @nogc:

            this(Session session, RadioInterface iface)
            {
                super(session, null);
                _iface = iface;
            }

            ~this()
            {
                stop(CommandCompletionState.cancelled);
            }

            override CommandCompletionState update()
                => _state;

            override void request_cancel()
            {
                stop(CommandCompletionState.cancelled);
            }

        private:
            ObjectRef!RadioInterface _iface;
            CommandCompletionState _state = CommandCompletionState.in_progress;

            void stop(CommandCompletionState state)
            {
                if (_state != CommandCompletionState.in_progress)
                    return;
                _state = state;
                if (RadioInterface i = _iface.get)
                    i.cancel_radio_scan();
            }

            void on_result(const(ScanResult)* r, bool ok)
            {
                if (!r)
                {
                    if (!ok)
                        session.write_line("scan failed");
                    _state = ok ? CommandCompletionState.finished : CommandCompletionState.error;
                    return;
                }
                session.writef("channel {0}: {1}dBm ", r.channel, r.dbm);
                final switch (r.kind)
                {
                    case ScanResult.Kind.wifi:
                        session.write_line(MACAddress(r.wifi.bssid), " '", r.wifi.ssid, '\'');
                        break;
                    case ScanResult.Kind.wpan:
                        session.writef("PAN {0,04x} ({1, 0}) lqi {2}{3}\n", r.wpan.pan_id, cast(void[])r.wpan.extended_pan_id[], r.wpan.lqi, r.wpan.allow_join ? " allow-join" : "");
                        break;
                    case ScanResult.Kind.peak:
                        session.write_line("peak");
                        break;
                    case ScanResult.Kind.noise_floor:
                        session.write_line("noise floor");
                        break;
                    case ScanResult.Kind.strongest_ap:
                        session.write_line("strongest AP");
                        break;
                }
            }
        }
    }

    void led_created(Element* e, ElementLifecycleEvent event)
    {
        if (event != ElementLifecycleEvent.created || (e.id[] != "switch" && e.id[] != "indicate" && e.id[] != "pulse"))
            return;
        char[256] buf = void;
        ptrdiff_t len = e.full_path(buf);
        if (len <= 0 || len > buf.length)
            return;
        const(char)[] light = buf[0 .. len - e.id.length - 1];
        foreach (iface; Collection!BaseInterface().values)
        {
            if (iface._led[] == light)
            {
                iface.bind_led();
                iface.show_link(iface.link_up);
            }
        }
    }

    CommandState ping(Session session, const(char)[] address, Nullable!uint count, Nullable!BaseInterface iface)
    {
        import urt.inet : InetAddress, AddressFamily;
        InetAddress destination;
        if (!parse_ping_address(address, destination) || destination.addr_any)
        {
            session.write_line("ping requires an IPv4, IPv6 or MAC destination address");
            return null;
        }
        if (destination.family == AddressFamily.ether)
        {
            MACAddress mac;
            mac.b = destination._a.ether.addr;
            return mac_ping(session, mac, count, iface ? iface.value : null);
        }
        BaseInterface selected = iface ? iface.value : null;
        if (destination.family == AddressFamily.ipv6 && destination._a.ipv6.scope_id)
        {
            BaseInterface zone = interface_for_scope(destination._a.ipv6.scope_id);
            if (!zone || (selected && selected !is zone))
            {
                session.write_line(zone ? "zone and iface name different interfaces" : "zone is not an OpenWatt interface");
                return null;
            }
            selected = zone;
        }
        static if (has!"ip_stack")
        version (UseInternalIPStack)
        {
            import protocol.ip : IPModule;
            return get_module!IPModule.ping(session, destination, count, selected);
        }
        session.write_line("IP ping is unavailable in this build");
        return null;
    }

    private static bool parse_ping_address(const(char)[] text, out InetAddress address)
    {
        import urt.inet : InetAddress, IPAddr, IPv6Addr;
        if (!text.length)
            return false;
        IPAddr v4;
        if (v4.fromString(text) == text.length)
        {
            address = InetAddress(v4, 0);
            return true;
        }
        IPv6Addr v6;
        ptrdiff_t taken = v6.fromString(text);
        if (taken == text.length)
        {
            address = InetAddress(v6, 0);
            return true;
        }
        if (taken > 0 && text[taken] == '%')
        {
            import urt.inet : inet_scope_parse;
            uint scope_id;
            ptrdiff_t zone = inet_scope_parse(text[taken + 1 .. $], scope_id);
            if (zone > 0 && taken + 1 + zone == text.length)
            {
                address = InetAddress(v6, 0, 0, scope_id);
                return true;
            }
        }
        MACAddress mac;
        if (mac.fromString(text) == text.length)
        {
            address = InetAddress(mac.b, 0);
            return true;
        }
        return false;
    }

    static if (has_radio_scan)
    unittest
    {
        auto console = Console(null, StringLit!"test.scan");
        auto session = console.createSession!StringSession();
        scope(exit)
        {
            console.destroy_session(session);
            Collection!Session().update_all();
        }
        auto state = alloc!RadioScanState(session, null);
        scope(exit) free(state);
        WpanNetwork network = WpanNetwork([1, 2, 3, 4, 5, 6, 7, 8], 0x1234, 87, false);
        ScanResult row;
        row.kind = ScanResult.Kind.wpan;
        row.channel = 15;
        row.dbm = 6;
        row.wpan = &network;
        foreach (open; [false, true])
        {
            network.allow_join = open;
            state.on_result(&row, true);
            assert(session.getOutput().contains("channel 15: 6dBm PAN 1234"));
            assert(session.getOutput().contains(open ? "lqi 87 allow-join" : "lqi 87\n"));
            session.clearOutput();
        }
        state.on_result(null, true);
    }

    unittest
    {
        import urt.inet : AddressFamily;
        import urt.variant : Variant;
        InetAddress address;
        assert(parse_ping_address("192.0.2.1", address) && address.family == AddressFamily.ipv4);
        assert(parse_ping_address("2001:db8::1", address) && address.family == AddressFamily.ipv6);
        assert(parse_ping_address("fe80::1", address) && address.family == AddressFamily.ipv6);
        assert(parse_ping_address("::1", address) && address.family == AddressFamily.ipv6);
        assert(parse_ping_address("02:13:37:aa:bb:64", address) && address.family == AddressFamily.ether);
        assert(parse_ping_address("021337aabb64", address) && address.family == AddressFamily.ether);
        assert(parse_ping_address("0213:37aa:bb64", address) && address.family == AddressFamily.ether);
        assert(parse_ping_address("fe80::1%3", address) && address._a.ipv6.scope_id == 3);
        foreach (text; ["", "host.example", "192.0.2.1:80", "[::1]:80", "fe80::1%eth0", "fe80::1%", "fe80::1%3:80", "2001:db8::1junk", "02:13:37:aa:bb:64junk"])
            assert(!parse_ping_address(text, address));

        InterfaceModule* module_ = alloc!InterfaceModule();
        scope(exit) free(module_);
        Console* console = alloc!Console(null, StringLit!"test.ping-dispatch");
        console.register_command!(ping, "ping")("/", module_);
        StringSession session = console.createSession!StringSession();
        scope(exit)
        {
            console.destroy_session(session);
            Collection!Session().update_all();
        }
        Variant result;
        console.execute(session, "/ping address=ff:ff:ff:ff:ff:ff", result);
        assert(session.getOutput().contains("use discover"));
        session.clearOutput();
        console.execute(session, "/ping address=garbage", result);
        assert(session.getOutput().contains("requires an IPv4, IPv6 or MAC destination address"));
    }

    private MacPingState mac_ping(Session session, MACAddress address, Nullable!uint count, BaseInterface iface)
    {
        if (!address)
        {
            session.write_line("ping requires a destination mac address");
            return null;
        }
        if (address.is_multicast)
        {
            session.write_line("ping is unicast; use discover to enumerate the segment");
            return null;
        }
        EthernetStation station = dyn_cast!EthernetStation(iface);
        if (iface && !station)
        {
            session.write_line("MAC ping requires an Ethernet station");
            return null;
        }
        return alloc!MacPingState(session, address, count ? count.value : 4, station);
    }

    static final class MacPingState : CommandState
    {
    nothrow @nogc:

        CommandCompletionState state = CommandCompletionState.in_progress;

        MACAddress dst;
        uint count;
        uint sent;
        uint replies;
        MonoTime last_send;
        Array!uint txids;
        ObjectRef!EthernetStation iface;
        bool subscribed;

        this(Session session, MACAddress dst, uint count, EthernetStation iface)
        {
            super(session, null);
            this.dst = dst;
            this.count = count ? count : 1;
            this.iface = iface;
            if (iface)
            {
                if (!iface.running)
                {
                    request_cancel();
                    return;
                }
                iface.subscribe(&iface_state_change);
                subscribed = true;
            }
            send_round();
        }

        ~this()
        {
            cancel_round();
            release_interface();
        }

        override CommandCompletionState update()
        {
            if (state == CommandCompletionState.cancel_requested)
            {
                cancel_round();
                state = CommandCompletionState.cancelled;
                return state;
            }
            if (state != CommandCompletionState.in_progress)
                return state;
            if (getTime() - last_send >= 1.seconds)
            {
                cancel_round();
                if (sent >= count)
                {
                    session.write_line(replies, " replies for ", sent, " requests");
                    state = CommandCompletionState.finished;
                }
                else
                    send_round();
            }
            return state;
        }

        override void request_cancel()
        {
            if (state == CommandCompletionState.in_progress)
            {
                cancel_round();
                release_interface();
                state = CommandCompletionState.cancel_requested;
            }
        }

    private:
        void release_interface()
        {
            if (subscribed)
            {
                if (auto i = iface.get)
                    i.unsubscribe(&iface_state_change);
                subscribed = false;
            }
        }

        void iface_state_change(ActiveObject, StateSignal signal)
        {
            if (signal == StateSignal.offline || signal == StateSignal.destroyed)
                request_cancel();
        }

        void send_round()
        {
            if (subscribed && iface is null)
            {
                request_cancel();
                return;
            }
            ++sent;
            last_send = getTime();
            if (auto i = iface.get)
            {
                txids ~= i.ping(dst, &on_reply);
                return;
            }
            foreach_ether_station((EthernetStation s) {
                if (s.running)
                    txids ~= s.ping(dst, &on_reply);
            });
        }

        void cancel_round()
        {
            foreach (t; txids[])
                mac_ping_cancel(t);
            txids.clear();
        }

        void on_reply(MACAddress from, Duration rtt, scope const(char)[] identity)
        {
            ++replies;
            if (identity.length)
                session.write_line("reply from ", from, ": time=", rtt, " \"", identity, "\"");
            else
                session.write_line("reply from ", from, ": time=", rtt);
        }
    }

    MacDiscoverState mac_discover(Session session)
    {
        return alloc!MacDiscoverState(session);
    }

    static final class MacDiscoverState : CommandState
    {
    nothrow @nogc:

        ~this() {}

        CommandCompletionState state = CommandCompletionState.in_progress;

        uint txid;
        MonoTime begun;
        Array!MACAddress seen;

        this(Session session)
        {
            super(session, null);
            begun = getTime();
            txid = mac_discover_begin(&on_report);
            foreach_ether_station((EthernetStation s) {
                if (s.running)
                    s.discover(txid);
            });
        }

        override CommandCompletionState update()
        {
            if (state == CommandCompletionState.cancel_requested)
            {
                mac_discover_cancel(txid);
                state = CommandCompletionState.cancelled;
                return state;
            }
            if (getTime() - begun >= 2.seconds)
            {
                mac_discover_cancel(txid);
                session.write_line(seen.length, " stations found");
                state = CommandCompletionState.finished;
            }
            return state;
        }

        override void request_cancel()
        {
            if (state == CommandCompletionState.in_progress)
                state = CommandCompletionState.cancel_requested;
        }

    private:
        void on_report(MACAddress from, scope const(char)[] identity, scope const(ulong)[] addresses)
        {
            // stations answer each of our querying stations; report each responder once
            foreach (m; seen[])
            {
                if (m == from)
                    return;
            }
            seen ~= from;

            if (identity.length)
                session.write_line(from, " \"", identity, "\"");
            else
                session.write_line(from);
            foreach (a; addresses)
            {
                import urt.conv : format_uint;
                char[15] hex = void;
                ptrdiff_t len = format_uint(a & 0x0FFF_FFFF_FFFF_FFFF, hex, 16, 15, '0');
                session.write_line("    ", cast(PacketType)(a >> 60), ":", hex[0 .. len]);
            }
        }
    }

    String add_interface_name(Session session, const(char)[] name, const(char)[] default_name_prefix)
    {
        if (name.empty)
            name = Collection!BaseInterface().generate_name(default_name_prefix);
        else if (Collection!BaseInterface().get(name))
        {
            session.write_line("Interface '", name, " already exists");
            return String();
        }

        return name.make_string();
    }

    import urt.meta.nullable;

/+ // TODO: generic print does this now, but we need to improve generic print to show the right columns!!
    // /interface/print command
    void print(Session session, Nullable!bool stats)
    {
        import urt.util;

        size_t name_len = 4;
        size_t type_len = 4;
        foreach (iface; interfaces.values)
        {
            name_len = max(name_len, iface.name.length);
            type_len = max(type_len, iface.type.length);

            // TODO: MTU stuff?
        }

        session.write_line("Flags: R - RUNNING; S - SLAVE");
        if (stats)
        {
            size_t rx_len = 7;
            size_t tx_len = 7;
            size_t rp_len = 9;
            size_t tp_len = 9;
            size_t rd_len = 7;
            size_t td_len = 7;

            foreach (iface; interfaces.values)
            {
                rx_len = max(rx_len, iface.status.rx_bytes.format_int(null));
                tx_len = max(tx_len, iface.status.tx_bytes.format_int(null));
                rp_len = max(rp_len, iface.status.rx_packets.format_int(null));
                tp_len = max(tp_len, iface.status.tx_packets.format_int(null));
                rd_len = max(rd_len, iface.status.rx_dropped.format_int(null));
                td_len = max(td_len, iface.status.tx_dropped.format_int(null));
            }

            session.writef(" ID     {0, -*1}  {2, *3}  {4, *5}  {6, *7}  {8, *9}  {10, *11}  {12, *13}\n",
                            "NAME", name_len,
                            "RX-BYTE", rx_len, "TX-BYTE", tx_len,
                            "RX-PACKET", rp_len, "TX-PACKET", tp_len,
                            "RX-DROP", rd_len, "TX-DROP", td_len);

            size_t i = 0;
            foreach (iface; interfaces.values)
            {
                session.writef("{0, 3} {1}{2}  {3, -*4}  {5, *6}  {7, *8}  {9, *10}  {11, *12}  {13, *14}  {15, *16}\n",
                                i, iface.status.link_status ? 'R' : ' ', iface.flags & ObjectFlags.slave ? 'S' : ' ',
                                iface.name, name_len,
                                iface.status.rx_bytes, rx_len, iface.status.tx_bytes, tx_len,
                                iface.status.rx_packets, rp_len, iface.status.tx_packets, tp_len,
                                iface.status.rx_dropped, rd_len, iface.status.tx_dropped, td_len);
                ++i;
            }
        }
        else
        {
            session.writef(" ID     {0, -*1}  {2, -*3}  MAC-ADDRESS\n", "NAME", name_len, "TYPE", type_len);
            size_t i = 0;
            foreach (iface; interfaces.values)
            {
                session.writef("{0, 3} {6}{7}  {1, -*2}  {3, -*4}  {5}\n", i, iface.name, name_len, iface.type, type_len, iface.mac, iface.status.link_status ? 'R' : ' ', iface.flags & ObjectFlags.slave ? 'S' : ' ');
                ++i;
            }
        }
    }
+/

private:
    void on_ethernet_frame(Packet* packet, BaseInterface iface)
    {
        if (packet.eth.ether_type == EtherType.ow)
            ether_transport_input(packet, iface);
        else
            packet_free(packet);
    }
}


private:

unittest
{
    import urt.inet : IPv6Addr, inet_scope_from_native, inet_scope_to_native;
    import urt.mem : alloc, free;

    static class Link : EthernetStation
    {
        enum type_name = "scope-test-link";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Link, id, flags);
            _state = State.running;
        }
        override void medium_tx(Packet* packet) { packet_free(packet); }
    }

    Link a = Collection!Link().create("scope-test-a");
    Link b = Collection!Link().create("scope-test-b");
    uint sa = a.scope_id, sb = b.scope_id;
    assert(sa && sb && sa != sb && sa < foreign_scope && sb < foreign_scope);
    assert(interface_for_scope(sa) is a && interface_for_scope(sb) is b);
    assert(interface_for_scope(0) is null && interface_for_scope(foreign_scope | sa) is null && interface_for_scope(CID.id_mask) is null);

    // the same link-local bytes on two links are two addresses, each resolving to its own interface
    IPv6Addr ll = IPv6Addr(0xfe80, 0, 0, 0, 0, 0, 0, 1);
    InetAddress on_a = InetAddress(ll, 0, 0, sa), on_b = InetAddress(ll, 0, 0, sb);
    assert(on_a != on_b && on_a.same_addr(on_b));
    assert(interface_for_scope(on_a._a.ipv6.scope_id) is a && interface_for_scope(on_b._a.ipv6.scope_id) is b);

    // native translation follows the kernel index and refuses zones the host stack cannot name
    register_inet_scope_provider(&g_scope_provider);
    scope(exit) register_inet_scope_provider(null);
    uint native;
    assert(!inet_scope_to_native(AddressFamily.ipv6, sa, native));
    a.set_kernel_ifindex(7, 7);
    assert(inet_scope_to_native(AddressFamily.ipv6, sa, native) && native == 7);
    assert(inet_scope_to_native(AddressFamily.ipv4, sa, native) && native == 7);
    assert(inet_scope_from_native(AddressFamily.ipv6, 7) == sa);
    assert(inet_scope_from_native(AddressFamily.ipv6, 99) == (foreign_scope | 99));
    assert(inet_scope_to_native(AddressFamily.ipv6, foreign_scope | 99, native) && native == 99);
    assert(!inet_scope_to_native(AddressFamily.ipv6, sb, native));
    assert(!inet_scope_to_native(AddressFamily.ipv6, CID.id_mask, native));

    // text form: names are OpenWatt interfaces, numbers are host indices
    char[64] tmp;
    assert(tmp[0 .. on_a.toString(tmp, null, null)] == "[fe80::1%scope-test-a]:0");
    InetAddress parsed;
    assert(parsed.fromString("fe80::1%scope-test-b") == 20 && parsed == on_b);
    assert(parsed.fromString("fe80::1%7") == 9 && parsed._a.ipv6.scope_id == sa);
    assert(parsed.fromString("fe80::1%99") == 10 && parsed._a.ipv6.scope_id == (foreign_scope | 99));
    assert(tmp[0 .. parsed.toString(tmp, null, null)] == "[fe80::1%99]:0");
    assert(parsed.fromString("fe80::1%no-such-iface") == -1);
    assert(!inet_scope_to_native(AddressFamily.ipv6, foreign_scope, native));
    parsed._a.ipv6.scope_id = foreign_scope;
    assert(parsed.toString(tmp, null, null) == -1);
    assert(!inet_scope_to_native(AddressFamily.ipv6, foreign_scope, native));
    parsed._a.ipv6.scope_id = foreign_scope;
    assert(parsed.toString(tmp, null, null) == -1);


    // destruction leaves the id dangling; recreation at the same name reclaims it, a new name never does
    a.destroy();
    Collection!BaseInterface().update_all();
    assert(interface_for_scope(sa) is null);
    assert(!inet_scope_to_native(AddressFamily.ipv6, sa, native));
    assert(tmp[0 .. on_a.toString(tmp, null, null)] == "[fe80::1%scope-test-a]:0");
    assert(parsed.fromString("fe80::1%scope-test-a") == -1);
    Link a2 = Collection!Link().create("scope-test-a");
    Link c = Collection!Link().create("scope-test-c");
    scope(exit)
    {
        a2.destroy();
        b.destroy();
        c.destroy();
        Collection!BaseInterface().update_all();
    }
    assert(a2.scope_id == sa && interface_for_scope(sa) is a2);
    assert(c.scope_id != sa && c.scope_id != sb);

    import router.iface.packet : RawFrame;

    static class Sink : BaseInterface
    {
        enum type_name = "tx-handler-test-sink";
    nothrow @nogc:

        ~this() {}
        this(const CollectionTypeInfo* type_info, CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(type_info, id, flags);
            _state = State.running;
        }
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            this(collection_type_info!Sink, id, flags);
        }
        override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*)
        {
            pending += packet.length;
            packet_free(packet);
            return 0;
        }
        size_t pending;
    }

    static final class Bounded : Sink
    {
        enum type_name = "tx-handler-test-bounded";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Bounded, id, flags);
        }
        override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
        {
            ++frames;
            ++by_len[packet.length];
            return super.transmit(packet, callback, policy);
        }
        override ubyte tx_floor() const
        {
            foreach (ubyte rank, limit; limits)
                if (frames < limit)
                    return rank;
            return tx_full;
        }
        void drain(size_t n)
        {
            frames -= n;
            invite_tx();
        }
        void stop()
        {
            _state = State.disabled;
            offline();
        }
        void start()
        {
            _state = State.running;
        }
        static immutable ubyte[8] limits = [4, 6, 8, 8, 10, 12, 14, 16];
        size_t frames;
        size_t[64] by_len;
    }

    static struct Producer
    {
    nothrow @nogc:
        bool produce(BaseInterface sink)
        {
            ++calls;
            PCP pcp = urgent ? PCP.vo : PCP.bk;
            size_t* left = urgent ? &urgent : &remaining;
            if (*left && sink.tx_ready(pcp))
            {
                ubyte[64] buf;
                StackPacket p;
                p.init!RawFrame(buf[0 .. urgent ? frame + 1 : frame]);
                p.pcp = pcp;
                sink.forward(&p.packet);
                --*left;
            }
            if (cancel)
                cancel.waiter.cancel();
            if (rearm)
            {
                rearm = false;
                sink.wait_tx(waiter);
                return false;
            }
            if (rearm_always)
                sink.wait_tx(waiter);
            return remaining + urgent != 0;
        }
        size_t remaining;
        size_t frame = 10;
        size_t urgent;
        size_t calls;
        Producer* cancel;
        bool rearm;
        bool rearm_always;
        TxWaiter waiter;
    }

    Sink open = Collection!Sink().create("tx-handler-test-open");
    Bounded bounded = Collection!Bounded().create("tx-handler-test-bounded");
    scope(exit)
    {
        open.destroy();
        bounded.destroy();
        Collection!BaseInterface().update_all();
    }

    Producer whole = Producer(10);
    whole.waiter = TxWaiter(&whole.produce);
    open.wait_tx(whole.waiter);
    assert(whole.calls == 10 && whole.remaining == 0 && open.pending == 100 && !whole.waiter.waiting);

    // a producer re-arming inside its own turn stays queued whatever it returns
    Producer again = Producer(1);
    again.rearm = true;
    again.waiter = TxWaiter(&again.produce);
    open.wait_tx(again.waiter);
    assert(again.calls == 2 && again.remaining == 0 && !again.waiter.waiting);

    // two bulk producers on one bounded link share it frame for frame
    Producer pa = Producer(10, 10);
    Producer pb = Producer(10, 20);
    pa.waiter = TxWaiter(&pa.produce);
    pb.waiter = TxWaiter(&pb.produce);
    bounded.wait_tx(pa.waiter);
    assert(bounded.frames == 4 && pa.remaining == 6 && pa.waiter.waiting);
    bounded.wait_tx(pb.waiter);
    assert(pb.calls == 1 && pb.remaining == 10, "a floor above bulk admits none of it");
    bounded.drain(4);
    assert(bounded.frames == 4 && bounded.by_len[10] == 6 && bounded.by_len[20] == 2);

    // one slot at a time alternates between them: the one refused keeps its place ahead, re-armed in its turn or not
    size_t a_before = bounded.by_len[10], b_before = bounded.by_len[20];
    foreach (_; 0 .. 2)
        bounded.drain(1);
    pb.rearm_always = true;
    foreach (_; 0 .. 2)
        bounded.drain(1);
    pb.rearm_always = false;
    assert(bounded.by_len[10] - a_before == 2 && bounded.by_len[20] - b_before == 2);

    // urgent work clears a floor that refuses bulk, without waiting for it to drain
    pb.urgent = 2;
    bounded.wait_tx(pb.waiter);
    assert(pb.urgent == 0 && bounded.by_len[21] == 2 && bounded.frames == 6);
    assert(pa.remaining == 2 && pb.remaining == 6);

    // a waiter cancelled by another during a round gets no further turn
    pa.cancel = &pb;
    size_t b_calls = pb.calls;
    bounded.drain(6);
    assert(!pb.waiter.waiting && pb.calls == b_calls && pa.remaining == 0 && !pa.waiter.waiting);

    // a turn admits one frame however hard its producer pushes
    static struct Burst
    {
    nothrow @nogc:
        bool produce(BaseInterface sink)
        {
            ++calls;
            while (left && sink.tx_ready(PCP.bk))
            {
                ubyte[12] buf;
                StackPacket p;
                p.init!RawFrame(buf[]);
                p.pcp = PCP.bk;
                sink.forward(&p.packet);
                --left;
            }
            if (rearm)
                sink.wait_tx(waiter);
            if (poke)
            {
                if (feed)
                    poke.left = 1;
                sink.wait_tx(poke.waiter);
            }
            if (spawn)
                sink.wait_tx(spawn.waiter);
            if (churn)
            {
                waiter.cancel();
                sink.wait_tx(waiter);
            }
            if (stop || bounce)
                (cast(Bounded)sink).stop();
            if (bounce)
                (cast(Bounded)sink).start();
            return left != 0 || hold || (poke && !feed) || churn;
        }
        size_t left;
        size_t calls;
        Burst* poke;
        Burst* spawn;
        bool rearm;
        bool feed;
        bool hold;
        bool churn;
        bool stop;
        bool bounce;
        TxWaiter waiter;
    }
    bounded.frames = bounded.limits[0];
    Burst burst = Burst(10);
    burst.waiter = TxWaiter(&burst.produce);
    Producer single = Producer(10, 13);
    single.waiter = TxWaiter(&single.produce);
    bounded.wait_tx(burst.waiter);
    bounded.wait_tx(single.waiter);
    bounded.drain(4);
    assert(bounded.by_len[12] == 2 && bounded.by_len[13] == 2);
    burst.waiter.cancel();
    single.waiter.cancel();

    // re-arming without sending defers to the next loop pass rather than spinning
    Burst idle;
    idle.rearm = true;
    idle.waiter = TxWaiter(&idle.produce);
    bounded.wait_tx(idle.waiter);
    assert(idle.calls == 1 && idle.waiter.waiting && bounded._tx_deferred);
    bounded.resume_tx(MonoTime());
    assert(idle.calls == 2 && bounded._tx_deferred, "each loop pass runs one round, never a synchronous spin");
    idle.waiter.cancel();

    // nor does poking a waiter already queued, or cancelling and re-arming in a turn
    Burst first, second;
    first.waiter = TxWaiter(&first.produce);
    second.waiter = TxWaiter(&second.produce);
    first.poke = &second;
    second.poke = &first;
    bounded.wait_tx(first.waiter);
    bounded.wait_tx(second.waiter);
    assert(first.calls <= 4 && second.calls <= 4 && first.waiter.waiting && second.waiter.waiting);
    first.waiter.cancel();
    second.waiter.cancel();
    Burst churn;
    churn.churn = true;
    churn.waiter = TxWaiter(&churn.produce);
    bounded.wait_tx(churn.waiter);
    assert(churn.calls == 1 && churn.waiter.waiting && bounded._tx_deferred);
    churn.waiter.cancel();
    bounded.resume_tx(MonoTime());
    assert(churn.calls == 1 && !bounded._tx_deferred);

    // work handed to a queued waiter inside another's turn is sent in the same round
    bounded.drain(bounded.frames);
    Burst parked, feeder;
    parked.hold = true;
    parked.waiter = TxWaiter(&parked.produce);
    bounded.wait_tx(parked.waiter);
    assert(parked.calls == 1 && parked.waiter.waiting);
    feeder.poke = &parked;
    feeder.feed = true;
    feeder.waiter = TxWaiter(&feeder.produce);
    bounded.wait_tx(feeder.waiter);
    assert(!feeder.waiter.waiting);
    while (bounded._tx_deferred)
        bounded.resume_tx(MonoTime());
    assert(parked.left == 0 && bounded.frames == 1);

    // however long the chain of hand-offs, the work it reaches is sent
    Burst relay, giver;
    giver.poke = &parked;
    giver.feed = true;
    giver.waiter = TxWaiter(&giver.produce);
    relay.spawn = &giver;
    relay.waiter = TxWaiter(&relay.produce);
    bounded.wait_tx(relay.waiter);
    while (bounded._tx_deferred)
        bounded.resume_tx(MonoTime());
    assert(parked.left == 0 && bounded.frames == 2 && !relay.waiter.waiting && !giver.waiter.waiting);
    parked.waiter.cancel();
    bounded.frames = bounded.limits[0];

    // a turn that bounces its interface leaves no stale wait behind
    Burst bouncing = Burst(5);
    bouncing.bounce = true;
    bouncing.waiter = TxWaiter(&bouncing.produce);
    bounded.wait_tx(bouncing.waiter);
    assert(bouncing.calls == 1 && !bouncing.waiter.waiting && bounded.running);

    // a turn that stops its interface leaves the waiter unlinked
    Burst stopping = Burst(1);
    stopping.stop = true;
    stopping.waiter = TxWaiter(&stopping.produce);
    bounded.drain(1);
    bounded.wait_tx(stopping.waiter);
    assert(stopping.calls == 1 && !stopping.waiter.waiting && !bounded.running);
    bounded.start();
    stopping.stop = false;
    bounded.wait_tx(stopping.waiter);
    assert(!stopping.waiter.waiting, "nothing left to send");

    // offline unlinks every waiter
    pa.cancel = null;
    Producer held = Producer(100);
    held.waiter = TxWaiter(&held.produce);
    bounded.wait_tx(held.waiter);
    assert(held.waiter.waiting && bounded.frames == bounded.limits[0]);
    bounded.offline();
    assert(!held.waiter.waiting);

    // a queue that frees a slot, by dispatch, abort or teardown, invites its waiters
    import router.iface.priority_queue : PriorityPacketQueue, QueuedFrame;

    static final class Queued : Sink
    {
        enum type_name = "tx-handler-test-queued";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Queued, id, flags);
            queue.init(1, 0, PCP.vo, this);
        }
        override int transmit(Packet* packet, MessageCallback callback, const(QueuePolicy)* policy)
            => queue.enqueue(packet, callback, policy);
        override ubyte tx_floor() const
            => queue.floor();
        PriorityPacketQueue queue;
    }
    Queued queued = Collection!Queued().create("tx-handler-test-queued");
    scope(exit) queued.destroy();
    Producer bulk = Producer(8);
    bulk.waiter = TxWaiter(&bulk.produce);
    queued.wait_tx(bulk.waiter);
    assert(bulk.remaining == 4 && queued.queue.has_pending() && bulk.waiter.waiting);
    QueuedFrame* selected = queued.queue.dequeue();
    assert(selected && bulk.remaining == 4 && queued._tx_deferred, "dispatch defers the invite past its caller");
    queued.resume_tx(MonoTime());
    assert(bulk.remaining == 3);
    assert(queued.queue.abort(2) && bulk.remaining == 2);
    queued.queue.abort_all();
    assert(bulk.remaining == 0 && !bulk.waiter.waiting);
    queued.queue.abort_all();

    static final class Port : BaseInterface
    {
        enum type_name = "link-test-port";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Port, id, flags);
        }
        void start()
        {
            set_state(State.starting);
        }
        void carrier_change(bool up)
        {
            set_link(up);
        }
        override bool carrier() const
            => has_carrier;
        override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*) { packet_free(packet); return -1; }
        bool has_carrier = true;
    }

    struct Signals
    {
        StateSignal[8] seen;
        uint count;
        void record(ActiveObject, StateSignal signal) nothrow @nogc
        {
            seen[count++] = signal;
        }
    }

    // Without a carrier of its own, the link follows the lifecycle.
    Port follows = Collection!Port().alloc("link-test-follows");
    Signals s1;
    follows.subscribe(&s1.record);
    Collection!Port().add(follows);
    follows.start();
    assert(follows.running && follows.link_up);
    follows.disabled = true;
    assert(!follows.link_up && follows.link_downs == 1);
    assert(s1.count == 4 && s1.seen[0 .. 4] == [StateSignal.link_up, StateSignal.online, StateSignal.offline, StateSignal.link_down]);

    // With one, it comes online dark and signals the carrier alone.
    Port own = Collection!Port().alloc("link-test-own");
    own.has_carrier = false;
    Signals s2;
    own.subscribe(&s2.record);
    Collection!Port().add(own);
    own.start();
    assert(own.running && !own.link_up);
    own.carrier_change(true);
    own.carrier_change(true);
    own.carrier_change(false);
    own.carrier_change(true);
    own.disabled = true;
    assert(s2.count == 6 && s2.seen[0 .. 6] == [StateSignal.online, StateSignal.link_up, StateSignal.link_down, StateSignal.link_up, StateSignal.offline, StateSignal.link_down]);
    assert(own.link_downs == 2);

    // A VLAN carries its parent's link.
    import manager.expression : NamedArgument;
    import router.iface.vlan : VLANInterface;
    Port dark = Collection!Port().alloc("link-test-dark");
    dark.has_carrier = false;
    Collection!Port().add(dark);
    dark.start();
    VLANInterface vlan = Collection!VLANInterface().create("link-test-vlan", ObjectFlags.none, NamedArgument("interface", dark), NamedArgument("vlan", 10));
    assert(vlan && vlan.running && !vlan.link_up);
    // on a parent that is not ethernet the vlan decaps: no tag, no header
    assert(vlan.l2mtu == dark.l2mtu && vlan.max_l2mtu == dark.max_l2mtu && vlan.actual_mtu == 1500);
    dark.carrier_change(true);
    assert(vlan.link_up);
    dark.carrier_change(false);
    assert(!vlan.link_up);
    dark.carrier_change(true);
    dark.disabled = true;
    assert(vlan.running && !vlan.link_up && vlan.link_downs == 2);

    vlan.destroy();
    follows.destroy();
    own.destroy();
    dark.destroy();
    Collection!BaseInterface().update_all();

    // a vlan takes its parent's capacity again each time the parent comes up
    Port narrow = Collection!Port().alloc("link-test-narrow");
    narrow.set_l2mtu(256);
    Collection!Port().add(narrow);
    VLANInterface child = Collection!VLANInterface().create("link-test-child", ObjectFlags.none, NamedArgument("interface", narrow), NamedArgument("vlan", 30));
    assert(child && child.l2mtu == 256);
    narrow.set_l2mtu(180);
    narrow.start();
    assert(narrow.running && child.l2mtu == 180 && child.max_l2mtu == 180);
    narrow.disabled = true;
    narrow.set_l2mtu(120);
    narrow.disabled = false;
    narrow.start();
    assert(narrow.running && child.l2mtu == 120 && child.actual_mtu == 120);
    child.destroy();
    narrow.destroy();
    Collection!BaseInterface().update_all();

    static final class Sized : BaseInterface
    {
        enum type_name = "mtu-test-link";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!Sized, id, flags);
            _state = State.running;
        }
        override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*)
        {
            ++sent;
            packet_free(packet);
            return 0;
        }

        uint sent;
    }

    // an ethernet station's l2mtu is the frame: the default mtu leaves room for the header
    a2.set_l2mtu(1514);
    assert(a2.mtu == 1500 && a2.actual_mtu == 1500);
    assert(a2.mtu(1514) is null && a2.actual_mtu == 1500);

    {
        ubyte[1488] payload;

        version (i2c)
        {
            import router.iface.i2c : I2CFrame;
            register_packet_codec!I2CFrame();

            StackPacket exotic;
            exotic.init!I2CFrame(payload[0 .. 1487]);
            assert(a2.forward(&exotic.packet) == 0);
            ulong drops = a2.tx_dropped;
            exotic.init!I2CFrame(payload[]);
            assert(a2.forward(&exotic.packet) < 0 && a2.tx_dropped == drops + 1);
        }

        // a vlan admits against its own mtu, which its parent cannot know
        VLANInterface tagged = Collection!VLANInterface().create("mtu-test-vlan", ObjectFlags.none, NamedArgument("interface", a2), NamedArgument("vlan", 20));
        assert(tagged && tagged.running);
        assert(tagged.l2mtu == 1510 && tagged.max_l2mtu == 1510 && tagged.actual_mtu == 1496);
        assert(tagged.mtu(100) is null);
        StackPacket framed;
        framed.init!Ethernet(payload[0 .. 200]);
        BaseInterface through = tagged;
        assert(through.forward(&framed.packet) < 0 && tagged.tx_dropped == 1);
        framed.init!Ethernet(payload[0 .. 100]);
        assert(through.forward(&framed.packet) >= 0);
        tagged.destroy();
    }

    Sized link = Collection!Sized().create("mtu-test-a");
    assert(link.l2mtu == ushort.max && link.max_l2mtu == ushort.max && link.mtu == 1500 && link.actual_mtu == 1500);

    version (pcap_cli)
    {
        import router.stream.console : ConsoleStream;
        import urt.system : sleep;
        import urt.variant : Variant;

        InterfaceModule interface_module;
        Console* console = alloc!Console(null, StringLit!"test.capture-dispatch");
        scope (exit) free(console);
        console.register_command!(InterfaceModule.interface_capture, "capture")("/interface", &interface_module);
        Variant result;
        enum capture_cmd = "/interface/capture iface=mtu-test-a";

        version (telnet)
        {
            import protocol.telnet.stream : TelnetStream;
            auto remote = Collection!TelnetStream().alloc("capture-test-telnet", ObjectFlags.disabled);
            Collection!TelnetStream().add(remote);
            auto remote_session = alloc!StringSession(CID(1), ObjectFlags.disabled, *console);
            remote_session.stream(remote);
            assert(!console.execute(remote_session, capture_cmd, result));
            assert(remote_session.getOutput().contains("requires a direct system console") && link._num_subscribers == 0);
            free(remote_session);
            remote.destroy();
            Collection!Stream().update_all();
        }

        auto local = Collection!ConsoleStream().alloc("capture-test-console", ObjectFlags.disabled);
        Collection!ConsoleStream().add(local);
        scope (exit)
        {
            local.destroy();
            Collection!Stream().update_all();
        }
        auto session = alloc!StringSession(CID(1), ObjectFlags.disabled, *console);
        scope (exit) free(session);
        session.stream(local);

        assert(!console.execute(session, capture_cmd ~ " type=not-a-packet", result));
        assert(session.getOutput().contains("Argument 'type' error"));
        assert(link._num_subscribers == 0);
        session.clearOutput();

        auto command = console.execute(session, capture_cmd ~ " type=raw direction=outgoing count=2 bytes=2", result);
        assert(command && link._num_subscribers == 1);
        ubyte[3] payload = [0xab, 0xcd, 0xef];
        StackPacket raw;
        raw.init!RawFrame(payload[]).is_text = false;
        StackPacket ethernet;
        ethernet.init!Ethernet(payload[]);
        link.fire_subscribers(&raw.packet);
        assert(link.forward(&ethernet.packet) == 0);
        assert(!session.getOutput().contains(" len="));
        assert(command.update() == CommandCompletionState.in_progress);

        assert(link.forward(&raw.packet) == 0);
        assert(session.getOutput().contains("outgoing mtu-test-a raw text=false len=3 data=AB CD ..."));
        size_t output_length = session.getOutput().length;
        assert(command.update() == CommandCompletionState.in_progress);
        assert(session.getOutput().length == output_length);
        assert(link.forward(&raw.packet) == 0);
        assert(command.update() >= CommandCompletionState.finished);
        assert(session.getOutput().contains("2 packets captured") && link._num_subscribers == 0);
        free(command);

        session.clearOutput();
        command = console.execute(session, capture_cmd ~ " duration=10ms", result);
        assert(command && link._num_subscribers == 1);
        output_length = session.getOutput().length;
        sleep(20.msecs);
        assert(session.getOutput().length == output_length);
        assert(command.update() >= CommandCompletionState.finished);
        assert(session.getOutput().contains("0 packets captured") && link._num_subscribers == 0);
        free(command);

        session.clearOutput();
        command = console.execute(session, capture_cmd, result);
        assert(command && link._num_subscribers == 1);
        command.request_cancel();
        assert(command.update() >= CommandCompletionState.finished && link._num_subscribers == 0);
        output_length = session.getOutput().length;
        assert(link.forward(&raw.packet) == 0);
        assert(session.getOutput().length == output_length);
        free(command);
        link.sent = 0;
    }

    ubyte[2000] bytes;
    StackPacket big;
    big.init!RawFrame(bytes[]);
    assert(link.forward(&big.packet) < 0 && link.sent == 0 && link.tx_dropped == 1);

    link.set_l2mtu(100);
    assert(link.mtu == 100 && link.actual_mtu == 100);
    assert(link.mtu(0) !is null && link.mtu == 100);
    assert(link.mtu(2000) is null && link.mtu == 2000 && link.actual_mtu == 100);
    link.set_l2mtu(1800);
    assert(link.mtu == 2000 && link.actual_mtu == 1800);
    assert(link.mtu(60) is null && link.actual_mtu == 60);
    link.set_l2mtu(50);
    assert(link.mtu == 60 && link.actual_mtu == 50);

    StackPacket fits, over;
    fits.init!RawFrame(bytes[0 .. 50]);
    over.init!RawFrame(bytes[0 .. 51]);
    assert(link.forward(&fits.packet) == 0 && link.sent == 1);
    assert(link.forward(&over.packet) < 0 && link.sent == 1 && link.tx_dropped == 2);

    // an edit after a subscriber kept the frame, or before ingress when the caller kept it, leaves that copy alone
    static struct Keeper
    {
        Packet* kept;
        void keep(const(Packet)* p, BaseInterface, PacketDirection, void*) nothrow @nogc { kept = packet_retain(p); }
    }
    Sink port = Collection!Sink().create("shared-edit-test");
    Keeper keeper;
    PacketFilter filter;
    port.subscribe(&keeper.keep, filter);
    Packet* frame = alloc_packet!Ethernet(4);
    frame.vlan_tag = VlanTag._8100;
    frame.pcp = PCP.vo;
    port.incoming_packet(frame);
    assert(keeper.kept && keeper.kept.vlan_tag == VlanTag._8100 && keeper.kept.pcp == PCP.vo);
    packet_free(keeper.kept);
    static immutable ubyte[8] tagged = [0x00, 0x05, 0x08, 0x00, 1, 2, 3, 4];
    frame = alloc_packet!Ethernet(tagged[]);
    frame.hdr!Ethernet.ether_type = EtherType.vlan;
    Packet* kept = packet_retain(frame);
    port.incoming_packet(frame);
    assert(kept.hdr!Ethernet.ether_type == EtherType.vlan && kept.data.length == 8);
    packet_free(kept);
    packet_free(keeper.kept);
    port.unsubscribe(&keeper.keep);

    port.destroy();
    link.destroy();
    Collection!BaseInterface().update_all();

    static final class DispatchPort : BaseInterface
    {
        enum type_name = "dispatch-test-port";
    nothrow @nogc:
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!DispatchPort, id, flags);
            _state = State.running;
        }
        ~this() {}
        override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*)
        {
            packet_free(packet);
            return 0;
        }
        override void on_subscribers_changed(bool any) { ++changes; }
        void feed(const(Packet)* packet) { fire_subscribers(packet); }
        uint count() { return _num_subscribers; }
        uint changes;
    }

    static struct DispatchWatcher
    {
        DispatchWatcher* remove;
        bool resubscribe;
        bool nested;
        uint calls;
        PacketFilter filter;

        void recv(const(Packet)* packet, BaseInterface port, PacketDirection direction, void*) nothrow @nogc
        {
            ++calls;
            if (packet.type == PacketType.ethernet)
                assert(direction == PacketDirection.outgoing && packet.vid == 21 && packet.vlan_tag == VlanTag._8100);
            if (remove)
            {
                auto target = remove;
                remove = null;
                port.unsubscribe(&target.recv);
                if (resubscribe)
                    assert(port.subscribe(&target.recv, filter));
            }
            if (nested)
            {
                nested = false;
                StackPacket outgoing;
                outgoing.init!RawFrame(null);
                assert(port.forward(&outgoing.packet) == 0);
            }
        }
    }

    DispatchPort dispatch_port = Collection!DispatchPort().create("subscriber-dispatch-test");
    scope (exit)
    {
        dispatch_port.destroy();
        Collection!BaseInterface().update_all();
    }
    DispatchWatcher[8] watchers;
    PacketFilter dispatch_filter;
    dispatch_filter.type = PacketType.unknown;
    dispatch_filter.direction = PacketDirection.both;
    foreach (ref watcher; watchers)
        watcher.filter = dispatch_filter;
    StackPacket dispatched;
    dispatched.init!RawFrame(null);

    foreach (ref watcher; watchers[0 .. 3])
        dispatch_port.subscribe(&watcher.recv, dispatch_filter);
    watchers[0].remove = &watchers[0];
    dispatch_port.feed(&dispatched.packet);
    assert(watchers[0].calls == 1 && watchers[1].calls == 1 && watchers[2].calls == 1);
    foreach (ref watcher; watchers[1 .. 3])
        dispatch_port.unsubscribe(&watcher.recv);
    assert(dispatch_port.count == 0 && dispatch_port.changes == 2);

    foreach (ref watcher; watchers[0 .. 3])
    {
        watcher.calls = 0;
        dispatch_port.subscribe(&watcher.recv, dispatch_filter);
    }
    // The inner walk replaces a slot still pending in both walks.
    watchers[0].nested = true;
    watchers[1].remove = &watchers[2];
    watchers[1].resubscribe = true;
    dispatch_port.feed(&dispatched.packet);
    assert(watchers[0].calls == 2 && watchers[1].calls == 2 && watchers[2].calls == 0);
    dispatch_port.feed(&dispatched.packet);
    assert(watchers[2].calls == 1);
    watchers[1].resubscribe = false;
    foreach (ref watcher; watchers[0 .. 3])
        watcher.calls = 0;

    watchers[0].remove = &watchers[2];
    watchers[0].nested = true;
    watchers[1].remove = &watchers[0];
    dispatch_port.feed(&dispatched.packet);
    assert(watchers[0].calls == 2 && watchers[1].calls == 2 && watchers[2].calls == 0);
    dispatch_port.unsubscribe(&watchers[1].recv);
    assert(dispatch_port.count == 0 && dispatch_port.changes == 4);

    foreach (ref watcher; watchers)
    {
        watcher.calls = 0;
        dispatch_port.subscribe(&watcher.recv, dispatch_filter);
    }
    DispatchWatcher extra;
    assert(!dispatch_port.subscribe(&extra.recv, dispatch_filter));
    watchers[0].remove = &watchers[0];
    watchers[0].resubscribe = true;
    dispatch_port.feed(&dispatched.packet);
    assert(dispatch_port.count == 8);
    foreach (ref watcher; watchers)
        assert(watcher.calls == 1);
    watchers[0].remove = &watchers[7];
    StackPacket restarted;
    restarted.init!RawFrame(null);
    assert(dispatch_port.forward(&restarted.packet) == 0);
    assert(dispatch_port.count == 8 && watchers[7].calls == 1);
    dispatch_port.feed(&dispatched.packet);
    foreach (i, ref watcher; watchers)
    {
        assert(watcher.calls == (i == 7 ? 2 : 3));
        dispatch_port.unsubscribe(&watcher.recv);
    }
    assert(dispatch_port.count == 0 && dispatch_port.changes == 6);
    watchers[0].remove = &watchers[0];
    watchers[0].resubscribe = false;
    dispatch_port.subscribe(&watchers[0].recv, dispatch_filter);
    dispatch_port.feed(&dispatched.packet);
    assert(dispatch_port.count == 0 && dispatch_port.changes == 8 && watchers[0].calls == 4);

    VLANInterface tagged_port = Collection!VLANInterface().create("dispatch-vlan", ObjectFlags.none, NamedArgument("interface", c), NamedArgument("vlan", 21));
    scope (exit) tagged_port.destroy();
    DispatchWatcher observer, removed, parent_watch;
    observer.remove = &removed;
    assert(tagged_port.subscribe(&observer.recv, dispatch_filter));
    assert(tagged_port.subscribe(&removed.recv, dispatch_filter));
    StackPacket ethernet_frame;
    ethernet_frame.init!Ethernet(null);
    assert(c.subscribe(&parent_watch.recv, dispatch_filter));
    BaseInterface through_vlan = tagged_port;
    assert(through_vlan.forward(&ethernet_frame.packet) >= 0);
    assert(observer.calls == 1 && removed.calls == 0 && parent_watch.calls == 1);
    c.unsubscribe(&parent_watch.recv);
    tagged_port.unsubscribe(&observer.recv);
}
