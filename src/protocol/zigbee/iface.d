module protocol.zigbee.iface;

version (zigbee):

import urt.array;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.temp;
import urt.meta.nullable;
import urt.result;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.collection;
import manager.element;

import protocol.zigbee;
import protocol.zigbee.aps;
import protocol.zigbee.client;
import protocol.zigbee.router;
import protocol.zigbee.coordinator;
version (zigbee_ezsp)
{
    import protocol.ezsp.client;
    import protocol.zigbee.ezsp;
}
version (zigbee_nwk)
{
    import protocol.zigbee.nwk;
    import router.iface.wpan;
}

import router.iface;
import router.iface.mac;
import router.iface.packet;
import router.iface.priority_queue;

//version = DebugZigbeeMessageFlow;
//version = DebugZigbeeLatency;

nothrow @nogc:


// devices who rx while idle (exclude sleepy devices)
enum broadcast_active           = EUI64(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFD);
// routing-capable devices (routers, coordinators)
enum broadcast_routers          = EUI64(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFC);
// low-power routers
enum broadcast_lowpower_routers = EUI64(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFB);
// zigbee multicast (group) address
enum zigbee_multicast(ushort group) = zigbee_multicast_addr(group);

bool is_zigbee_broadcast(EUI64 addr)
    => addr.b[0] == 0xFF && addr.b[1] == 0xFF && addr.b[2] == 0xFF && addr.b[3] == 0xFF && addr.b[4] == 0xFF && addr.b[5] == 0xFF && addr.b[6] == 0xFF && addr.b[7] >= 0xFB;
bool is_zigbee_multicast(EUI64 addr)
    => addr.b[0] == 0x3 && addr.b[1] == 0 && addr.b[2] == 0 && addr.b[3] == 0 && addr.b[4] == 0 && addr.b[5] == 0;

EUI64 zigbee_multicast_addr(ushort group)
    => EUI64(0x3, 0, 0, 0, 0, 0, group >> 8, cast(ubyte)group);


enum uint queue_timeout = 10_000; // milliseconds - safety net only; message_sent_handler is the real completion path

// IEEE 802.15.4 O-QPSK in the 2.4GHz band; the only PHY zigbee runs on here
enum ieee802154_phy_bitrate = 250_000;


// What a ZigbeeInterface stands on: it carries APS transactions to and from the air.
abstract class ZigbeeBackend
{
nothrow @nogc:

    this(ZigbeeInterface iface)
    {
        this.iface = iface;
    }

    ~this() {}

    abstract inout(BaseObject) foundation() inout pure;

    abstract CompletionStatus startup();
    abstract CompletionStatus shutdown();

    // runs once before the backend is freed, whatever state it is in
    abstract void detach();

    // completes through iface.tx_complete() unless it fails here
    abstract ZigbeeResult send(ubyte tag, ref const APSFrame hdr, const(ubyte)[] data, ubyte priority);

    void cancel(ubyte tag) {}

    void update() {}

    // keeps a sleepy child's indirect messages for as long as it may take to poll
    void extend_timeout(EUI64 eui) {}

    // leaves the network this interface coordinates and forgets it
    void destroy_network() {}

    void reboot_network() {}

    abstract void resolve_sender(ushort pan_id, ushort sender);

    abstract ushort pan_id() const pure;
    abstract ushort node_id() const pure;
    abstract EUI64 eui() const pure;
    abstract ubyte channel() const pure;
    abstract ubyte mac_capabilities() const pure;

protected:
    ZigbeeInterface iface;
}


final class ZigbeeInterface : BaseInterface
{
    version (zigbee_ezsp)
        private alias EzspProperties = AliasSeq!(Prop!("ezsp-client", ezsp_client));
    else
        private alias EzspProperties = AliasSeq!();
    version (zigbee_nwk)
        private alias NwkProperties = AliasSeq!(Prop!("wpan", wpan), Prop!("extended-pan-id", extended_pan_id));
    else
        private alias NwkProperties = AliasSeq!();

    alias Properties = AliasSeq!(EzspProperties,
                                 NwkProperties,
                                 Prop!("max-in-flight", max_in_flight),
                                 Prop!("pan-id", pan_id));
nothrow @nogc:

    ~this()
    {
        if (_backend)
        {
            _backend.detach();
            free(_backend);
        }
    }

    enum type_name = "zigbee";
    enum path = "/interface/zigbee";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ZigbeeInterface, id, flags);
        set_l2mtu(max_aps_frame);
    }

    // Properties...

    version (zigbee_ezsp)
    {
        inout(EZSPClient) ezsp_client() inout pure
            => _backend ? dyn_cast!EZSPClient(_backend.foundation) : null;
        StringResult ezsp_client(EZSPClient value)
        {
            if (!value)
                return StringResult("ezsp-client cannot be null");
            if (ezsp_client is value)
                return StringResult.success;
            set_backend(alloc!EzspBackend(this, value));
            return StringResult.success;
        }
    }

    version (zigbee_nwk)
    {
        inout(WpanInterface) wpan() inout pure
            => _backend ? dyn_cast!WpanInterface(_backend.foundation) : null;
        StringResult wpan(WpanInterface value)
        {
            if (!value)
                return StringResult("wpan cannot be null");
            if (wpan is value)
                return StringResult.success;
            set_backend(alloc!NwkBackend(this, value));
            return StringResult.success;
        }

        // the network to join; any open network when unset
        EUI64 extended_pan_id() const pure
            => _extended_pan_id;
        void extended_pan_id(EUI64 value)
        {
            if (_extended_pan_id == value)
                return;
            _extended_pan_id = value;
            mark_set!(typeof(this), "extended-pan-id")();
            restart();
        }
    }

    ubyte max_in_flight() const pure
        => _max_in_flight;
    StringResult max_in_flight(ubyte value)
    {
        if (value == 0)
            return StringResult("max-in-flight must be non-zero");
        if (_max_in_flight == value)
            return StringResult.success;

        _max_in_flight = value;
        mark_set!(typeof(this), "max-in-flight")();
        if (running)
        {
            _queue.set_capacity(value, value > 1 ? 1 : 0, PCP.vo);
            send_queued_messages();
        }
        return StringResult.success;
    }

    ushort pan_id() const pure
        => _backend ? _backend.pan_id : 0;

    ushort node_id() const pure
        => _backend ? _backend.node_id : 0xFFFE;

    EUI64 eui() const pure
        => _backend ? _backend.eui : EUI64.broadcast;

    ubyte mac_capabilities() const pure
        => _backend ? _backend.mac_capabilities : 0;

    bool network_up() const pure
        => _network_up;

    bool is_router() const pure
    {
        const ZigbeeRouter router = _router.get;
        return router && router.iface is this;
    }

    // API...

    final override void abort(int msg_handle, MessageState reason = MessageState.aborted)
    {
        debug assert(msg_handle > 0, "Invalid message handle");

        ubyte t = cast(ubyte)msg_handle;
        if (auto pm = t in _pending)
        {
            if (pm.callback)
                pm.callback(msg_handle, reason);
            _pending.remove(t);
        }
        _backend.cancel(t);
        _queue.abort(t);
    }

    final override MessageState msg_state(int msg_handle) const
    {
        if (cast(ubyte)msg_handle in _pending)
            return MessageState.in_flight;
        if (_queue.is_queued(cast(ubyte)msg_handle))
            return MessageState.queued;
        return MessageState.complete;
    }

    final override ubyte tx_floor() const
        => _queue.floor();

    void extend_timeout(EUI64 eui)
    {
        if (_backend)
            _backend.extend_timeout(eui);
    }

    void attach_router(ZigbeeRouter router)
    {
        if (_router_subscribed)
        {
            _router.unsubscribe(&router_state_change);
            _router_subscribed = false;
        }
        _router = router;
        restart();
    }

    bool is_coordinator() const pure
        => _coordinator !is null;

    void attach_coordiantor(ZigbeeCoordinator coordinator)
    {
        _coordinator = coordinator;
        mark_set!(typeof(this), "pan-id")();
        restart();
    }

    package inout(ZigbeeCoordinator) coordinator() inout pure
        => _coordinator;

    void destroy_network()
    {
        _backend.destroy_network();
    }

    void reboot_network()
    {
        _backend.reboot_network();
    }

protected:

    // a unicast APS data frame header
    override ushort l2_header() const pure
        => 8;

    override bool validate() const
        => _backend !is null && _backend.foundation !is null;

    override CompletionStatus startup()
    {
        if (!_router_subscribed && is_router)
        {
            _router.subscribe(&router_state_change);
            _router_subscribed = true;
        }

        CompletionStatus s = _backend.startup();
        if (s != CompletionStatus.complete)
            return s;

        _queue.init(_max_in_flight, _max_in_flight > 1 ? 1 : 0, PCP.vo, this);
        _queue.set_queue_timeout(queue_timeout.msecs);
        _queue.set_transport_timeout(queue_timeout.msecs);
        return CompletionStatus.complete;
    }

    override void online()
    {
        super.online();

        // the radio's O-QPSK PHY rate, not the host UART's; the NCP link is never the constraint here
        set_link_speed(ieee802154_phy_bitrate);
    }

    override CompletionStatus shutdown()
    {
        if (_router_subscribed)
        {
            _router.unsubscribe(&router_state_change);
            _router_subscribed = false;
        }

        if (_backend)
        {
            CompletionStatus s = _backend.shutdown();
            if (s != CompletionStatus.complete)
                return s;
        }

        get_module!ZigbeeProtocolModule.detach_all_nodes(this);

        // abort all pending messages
        foreach (kvp; _pending[])
        {
            if (kvp.value.callback)
                kvp.value.callback(kvp.key, MessageState.aborted);
        }
        _pending.clear();
        _queue.abort_all();

        _network_up = false;

        return CompletionStatus.complete;
    }

    override void update()
    {
        _queue.timeout_stale(getTime());

        send_queued_messages();

        _backend.update();

        super.update();
    }

    final override int transmit(Packet* packet, MessageCallback callback = null,
        const(QueuePolicy)* queue_policy = null) nothrow @nogc
    {
        // can only handle zigbee packets
        switch (packet.type)
        {
            case PacketType.zigbee_aps:
                // the APS code follows this switch...
                break;

            case PacketType.zigbee_nwk:
                writeWarning("Zigbee: raw NWK transmit is not implemented");
                packet_free(packet);
                return -1;

            default:
                return drop_tx(packet);
        }

        PendingMessage pending = PendingMessage(callback, packet.hdr!APSFrame, cast(ushort)packet.data.length, getTime());
        int tag = _queue.enqueue(packet, &on_frame_complete, queue_policy);
        if (tag < 0)
        {
            add_tx_drop();
            return -1;
        }

        _pending[cast(ubyte)tag] = pending;

        version (DebugZigbeeLatency)
        {
            ref const aps = pending.aps;
            writeDebugf("ZBLAT txreq t={0} dst={1,04x} ep={2,02x} cl={3,04x} tag={4}", zblat_us(), aps.dst, aps.dst_endpoint, aps.cluster_id, tag);
        }

        send_queued_messages();
        return tag;
    }

    override ushort pcap_type() const
        => 283; // DLT_IEEE802_15_4_TAP

    override void pcap_write(const(Packet)* packet, PacketDirection dir, scope void delegate(scope const void[] packetData) nothrow @nogc sink) const
    {
        ref aps = packet.hdr!APSFrame;
        const(ubyte)[] data = cast(ubyte[])packet.data;

        ubyte[28] tmp = 0;

        // write the TAP header
        ubyte tlv_len = 20;
        tmp[6] = 1; // FCS_TYPE len
        tmp[12] = 3; tmp[14] = 3; // channel
        tmp[16] = _backend.channel;
        if (dir == PacketDirection.incoming)
        {
            tmp[20] = 1; tmp[22] = 4; // RSSI
            tmp[24..28] = float(aps.last_hop_rssi).nativeToLittleEndian;
            tlv_len += 8;
        }
        tmp[2] = tlv_len; // TLV header length
        sink(tmp[0 .. tlv_len]);

        // MAC header
        tmp[0] = 0x41; // data frame | pan comp
        tmp[1] = 0x98;
        tmp[2] = 1; // seq num (TODO: should we fake a sequence?)
        tmp[3..5] = aps.pan_id.nativeToLittleEndian; // PAN
        if (aps.delivery_mode == APSDeliveryMode.broadcast)
            tmp[5..7] = ushort(0xFFFF).nativeToLittleEndian; // FFFD/FFFC are not used in MAC
        else
            tmp[5..7] = aps.dst.nativeToLittleEndian; // dst addr
        tmp[7..9] = aps.src.nativeToLittleEndian; // src addr
        sink(tmp[0 .. 9]);

        // NWK header
        size_t len = 8;
        tmp[0] = 0x08; // fcf-low
        tmp[1] = 0; // fcf-high (0x08 = dst eui, 0x10 = src eui)
        tmp[2..4] = aps.dst.nativeToLittleEndian; // dst addr
        tmp[4..6] = aps.src.nativeToLittleEndian; // src addr
        tmp[6] = 30; // radius
        tmp[7] = 1; // seq num (TODO: should we fake a sequence?)
        if (NodeMap* n = get_module!ZigbeeProtocolModule.find_node(aps.pan_id, dir == PacketDirection.incoming ? aps.src : aps.dst))
        {
            tmp[1] |= dir == PacketDirection.incoming ? 0x10 : 0x08;
            tmp[8..16] = n.eui.b; // dst eui64
            len += 8;
        }
        sink(tmp[0 .. len]);

        // write the APS frame
        len = aps.format_aps_frame(tmp);
        sink(tmp[0 .. len]);

        // and finally, the payload...
        sink(data);
    }

package:

    void network_state_changed()
    {
        mark_set!(typeof(this), "pan-id")();
    }

    void set_network_up(bool up)
    {
        _network_up = up;
    }

    ref IfStatus if_status()
        => _status;

    void tx_dropped()
    {
        add_tx_drop();
    }

    bool tx_idle() const
        => !_queue.has_pending() && _queue.in_flight_count() == 0;

    void tx_accepted(ubyte tag, ubyte aps_counter)
    {
        if (auto pm = tag in _pending)
        {
            pm.aps.counter = aps_counter;
            _status.tx_bytes += pm.message_length;

            version (DebugZigbeeMessageFlow)
                writeDebugf("Zigbee: APS       sent ({0,03}) {1,4}ms - {2, 04x}:{3, 02x}->{4, 04x}:{5, 02x} [{6}:{7, 04x}]", tag, (getTime() - pm.send_time).as!"msecs", pm.aps.src, pm.aps.src_endpoint, pm.aps.dst, pm.aps.dst_endpoint, profile_name(pm.aps.profile_id), pm.aps.cluster_id);

            if (pm.callback)
                pm.callback(tag, MessageState.in_flight);
        }
    }

    void tx_complete(ubyte tag, MessageState state)
    {
        if (auto pm = tag in _pending)
        {
            version (DebugZigbeeLatency)
                writeDebugf("ZBLAT txair t={0} dst={1,04x} ep={2,02x} cl={3,04x} tag={4} state={5} submit_dt={6}ms", zblat_us(), pm.aps.dst, pm.aps.dst_endpoint, pm.aps.cluster_id, tag, state, (getTime() - pm.send_time).as!"msecs");
            if (state == MessageState.delivery_failed)
                writeWarningf("Zigbee: APS delivery FAILED ({0,3}) {1,4}ms - {2, 04x}:{3, 02x}->{4, 04x}:{5, 02x} [{6}:{7, 04x}]", tag, (getTime() - pm.send_time).as!"msecs", pm.aps.src, pm.aps.src_endpoint, pm.aps.dst, pm.aps.dst_endpoint, profile_name(pm.aps.profile_id), pm.aps.cluster_id);
            else version (DebugZigbeeMessageFlow)
                writeDebugf("Zigbee: APS  {0} ({1,03}) {2,4}ms - {3, 04x}:{4, 02x}->{5, 04x}:{6, 02x} [{7}:{8, 04x}]", state, tag, (getTime() - pm.send_time).as!"msecs", pm.aps.src, pm.aps.src_endpoint, pm.aps.dst, pm.aps.dst_endpoint, profile_name(pm.aps.profile_id), pm.aps.cluster_id);
        }
        _queue.complete(tag, state);
        send_queued_messages();
    }

    // sender_eui is whatever the backend learned of the sender with this frame
    void receive(ref StackPacket p, EUI64 sender_eui = EUI64())
    {
        ref hdr = p.packet.hdr!APSFrame;

        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        NodeMap* n = mod_zb.find_node(hdr.pan_id, hdr.src);
        if (!n)
        {
            if (sender_eui != EUI64())
            {
                n = mod_zb.attach_node(sender_eui, hdr.pan_id, hdr.src);
                n.via = this;
            }
            else
                _backend.resolve_sender(hdr.pan_id, hdr.src);
        }
        else
        {
            n.seen();
            n.lqi = hdr.last_hop_lqi;
            n.rssi = hdr.last_hop_rssi;

            if (n.device)
            {
                if (Element* e = n.device.find_element("status.network.zigbee.rssi"))
                    e.value = n.rssi;
                if (Element* e = n.device.find_element("status.network.zigbee.lqi"))
                    e.value = n.lqi;
            }

            if (n.desc.type == NodeType.sleepy_end_device)
            {
                // TODO: we can try and send some queued messages here?
            }
        }

        if (n)
            mod_zb.note_awake(n);

        version (DebugZigbeeMessageFlow)
            writeDebugf("Zigbee: APS recv ({0, 03}) - {1, 04x}:{2, 02x}<-{3, 04x}:{4, 02x} [{5}:{6, 04x}] - [{7}]", hdr.counter, hdr.dst, hdr.dst_endpoint, hdr.src, hdr.src_endpoint, profile_name(hdr.profile_id), hdr.cluster_id, p.data);
        version (DebugZigbeeLatency)
            writeDebugf("ZBLAT rx    t={0} src={1,04x} ep={2,02x} cl={3,04x}", zblat_us(), hdr.src, hdr.src_endpoint, hdr.cluster_id);

        incoming_packet(&p.packet);
    }

private:

    // the 127-byte PSDU less FCS 2, intra-PAN MAC header 9, NWK header 8, and NWK security 18
    enum ushort max_aps_frame = 90;

    version (DebugZigbeeLatency)
    {
        // Shared monotonic reference so rx/tx markers can be subtracted directly.
        __gshared MonoTime _zblat_epoch;
        static ulong zblat_us() nothrow @nogc
        {
            MonoTime now = getTime();
            if (_zblat_epoch == MonoTime())
                _zblat_epoch = now;
            return (now - _zblat_epoch).as!"usecs";
        }
    }

    struct PendingMessage
    {
        MessageCallback callback;
        APSFrame aps;
        ushort message_length;
        MonoTime send_time;
    }

    ZigbeeBackend _backend;
    ObjectRef!ZigbeeRouter _router;
    ZigbeeCoordinator _coordinator;
    version (zigbee_nwk)
        EUI64 _extended_pan_id;

    bool _network_up;
    bool _router_subscribed;
    ubyte _max_in_flight = 3;

    PriorityPacketQueue _queue;
    Map!(ubyte, PendingMessage) _pending;

    void set_backend(ZigbeeBackend backend)
    {
        if (_backend)
        {
            _backend.detach();
            free(_backend);
        }
        _backend = backend;
        _network_up = false;
        version (zigbee_ezsp)
            mark_set!(typeof(this), "ezsp-client")();
        version (zigbee_nwk)
            mark_set!(typeof(this), "wpan")();
        restart();
    }

    void router_state_change(ActiveObject, StateSignal signal)
    {
        if (signal != StateSignal.destroyed)
            return;
        _router_subscribed = false;
        restart();
    }

    void send_queued_messages()
    {
        for (QueuedFrame* frame = _queue.dequeue(); frame !is null; frame = _queue.dequeue())
        {
            const(ubyte)[] data = cast(const(ubyte)[])frame.packet.data();

            // carry the packet's 802.1p priority (as a rank) into the EZSP queue so a high-priority
            // response jumps ahead of queued background traffic instead of waiting behind it FIFO
            ubyte priority = pcp_priority_map[frame.pcp];
            ZigbeeResult result = _backend.send(frame.tag, frame.packet.hdr!APSFrame, data, priority);
            if (result != ZigbeeResult.success)
            {
                add_tx_drop();
                _queue.complete(frame.tag, MessageState.failed);
            }
        }
    }

    void on_frame_complete(int tag, MessageState state)
    {
        if (state == MessageState.timeout)
            log.warningf("APS transport timeout (tag {0}); the backend never completed it", tag);

        ubyte t = cast(ubyte)tag;
        _backend.cancel(t);
        if (auto pm = t in _pending)
        {
            if (pm.callback)
                pm.callback(tag, state);
            _pending.remove(t);
        }
    }
}
