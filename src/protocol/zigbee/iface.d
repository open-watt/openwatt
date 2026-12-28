module protocol.zigbee.iface;

version (zigbee):

import urt.array;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem.temp;
import urt.meta.nullable;
import urt.result;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.collection;
import manager.element;

import protocol.ezsp.client;
import protocol.zigbee;
import protocol.zigbee.aps;
import protocol.zigbee.client;
import protocol.zigbee.coordinator;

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


final class ZigbeeInterface : RadioInterface
{
    alias Properties = AliasSeq!(Prop!("ezsp-client", ezsp_client),
                                 Prop!("max-in-flight", max_in_flight),
                                 Prop!("pan-id", pan_id));
nothrow @nogc:

    ~this() {}

    enum type_name = "zigbee";
    enum path = "/interface/zigbee";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ZigbeeInterface, id, flags);
        set_l2mtu(max_aps_frame);
    }

    // Properties...

    inout(EZSPClient) ezsp_client() inout pure
        => _ezsp_client;
    StringResult ezsp_client(EZSPClient value)
    {
        if (!value)
            return StringResult("ezsp-client cannot be null");
        if (_ezsp_client is value)
            return StringResult.success;
        if (_subscribed)
        {
            drop_scan();
            _ezsp_client.unsubscribe(&ezsp_state_change);
            set_ezsp_callbacks(false);
            if (is_coordinator)
                _coordinator.subscribe_client(_ezsp_client, false);
            _subscribed = false;
        }

        _ezsp_client = value;
        _network_status = EmberStatus.NETWORK_DOWN;
        mark_set!(typeof(this), "ezsp-client")();

        restart();
        return StringResult.success;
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

    bool is_coordinator() const pure
        => _coordinator !is null;

    ushort pan_id() const pure
        => _coordinator ? _coordinator.pan_id : 0;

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

//package: // TODO: should this be hidden in some way?
    void attach_coordiantor(ZigbeeCoordinator coordinator)
    {
        _coordinator = coordinator;
        mark_set!(typeof(this), "pan-id")();
        restart();
    }

    package void network_state_changed()
    {
        mark_set!(typeof(this), "pan-id")();
    }

protected:

    // a unicast APS data frame header
    override ushort l2_header() const pure
        => 8;

    override bool validate() const
        => _ezsp_client !is null;

    override CompletionStatus startup()
    {
        if (!_ezsp_client.running)
            return CompletionStatus.continue_;

        if (!_subscribed)
            set_ezsp_callbacks(true);

        if (is_coordinator)
        {
            if (_coordinator.ready)
            {
                _ezsp_client.subscribe(&ezsp_state_change);
                _coordinator.subscribe_client(_ezsp_client, true);
                _subscribed = true;
                _queue.init(_max_in_flight, _max_in_flight > 1 ? 1 : 0, PCP.vo, this);
                _queue.set_queue_timeout(queue_timeout.msecs);
                _queue.set_transport_timeout(queue_timeout.msecs);
                return CompletionStatus.complete;
            }
        }
        else
        {
            if (_ezsp_client.stack_type == EZSPStackType.coordinator)
            {
                writeError("EZSP device must run router firmware be used as an interface");
                return CompletionStatus.error;
            }

            _ezsp_client.subscribe(&ezsp_state_change);
            _subscribed = true;

            writeError("Zigbee router mode is not implemented");
            return CompletionStatus.error;
        }
        return CompletionStatus.continue_;
    }

    override void online()
    {
        super.online();

        // the radio's O-QPSK PHY rate, not the host UART's; the NCP link is never the constraint here
        set_link_speed(ieee802154_phy_bitrate);
    }

    override CompletionStatus shutdown()
    {
        // if the network is still up, leave before tearing down context
        if (_ezsp_client && _network_status == EmberStatus.NETWORK_UP)
        {
            if (_ezsp_client.running)
            {
                if (!_leave_sent)
                {
                    _ezsp_client.send_command!EZSP_LeaveNetwork(null);
                    _leave_sent = true;
                }
                // wait for status_handler to confirm NETWORK_DOWN
                return CompletionStatus.continue_;
            }

            _network_status = EmberStatus.NETWORK_DOWN;
        }
        _leave_sent = false;

        set_ezsp_callbacks(false);

        if (_subscribed)
        {
            drop_scan();
            _ezsp_client.unsubscribe(&ezsp_state_change);
            if (is_coordinator)
                _coordinator.subscribe_client(_ezsp_client, false);
            _subscribed = false;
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

        _last_ping = MonoTime();
        _counter_pending = false;

        if (_ezsp_client)
            _network_status = EmberStatus.NETWORK_DOWN;

        return CompletionStatus.complete;
    }

    override bool begin_radio_scan(bool energy, scope const(ushort)[] channels, Duration dwell)
    {
        uint mask = channels.length ? 0 : 0x07FFF800;
        foreach (c; channels)
        {
            if (c < 11 || c > 26)
                return false;
            mask |= 1u << c;
        }
        // the NCP listens for 2^n + 1 scan periods of 960 symbols
        ubyte exponent = 3;
        if (dwell > Duration.zero)
        {
            for (exponent = 0; exponent < 14 && ((1 << exponent) + 1) * 15_360 < dwell.as!"usecs"; ++exponent) {}
        }
        _next_scan = Scan(mask, exponent, energy);
        return _draining_scan || start_scan();
    }

    override void stop_radio_scan()
    {
        _next_scan = Scan.init;
        if (!_draining_scan && _scan_wait)
        {
            _draining_scan = true;
            if (_scan_wait & ScanWait.finish)
            {
                _scan_wait |= ScanWait.stop;
                if (!_ezsp_client.send_command!EZSP_StopScan(&scan_stopped, &_scan_wait))
                    scan_step(ScanWait.stop);
            }
        }
        end_radio_scan(false);
    }

    override void update()
    {
        MonoTime now = getTime();

        _queue.timeout_stale(now);

        send_queued_messages();

        // Counter polling - 200ms when idle, 2s hard maximum
        long ping_elapsed = (now - _last_ping).as!"msecs";
        if (ping_elapsed >= 2000 || (ping_elapsed >= 200 && !_queue.has_pending() && _queue.in_flight_count() == 0))
        {
            _last_ping = now;
            if (!_counter_pending)
            {
                _counter_pending = _ezsp_client.send_command!EZSP_ReadAndClearCounters(
                    &counter_response_handler, null, pcp_priority_map[PCP.bk], true);
            }
        }

        // TODO: should we poll EZSP_NetworkState? or expect the state change callback to inform us?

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
                if (_ezsp_client)
                {
                    writeWarning("Zigbee: cannot send raw NWK frames via EZSP");
                    goto default;
                }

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
            writeDebugf("ZBLAT txreq t={0} dst={1,04x} ep={2,02x} cl={3,04x} tag={4} ezspq={5}", zblat_us(), aps.dst, aps.dst_endpoint, aps.cluster_id, tag, _ezsp_client ? _ezsp_client.queued_count() : 0);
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
        tmp[16] = _coordinator.channel;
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

    ObjectRef!EZSPClient _ezsp_client;

    // this is used to store the sender EUI64 for the next incoming message
    EUI64 _sender_eui;
    package(protocol.zigbee) EmberStatus _network_status;
    ZigbeeCoordinator _coordinator;

    bool _leave_sent;
    bool _subscribed;
    bool _counter_pending;
    ubyte _max_in_flight = 3;

    enum ScanWait : ubyte
    {
        start  = 1,
        finish = 2,
        stop   = 4,
    }

    struct Scan
    {
        uint mask;
        ubyte exponent;
        bool energy;
    }

    Scan _next_scan;
    ubyte _scan_wait;
    bool _draining_scan;
    bool _scan_failed;

    MonoTime _last_ping;

    PriorityPacketQueue _queue;
    Map!(ubyte, PendingMessage) _pending;

    void send_queued_messages()
    {
        for (QueuedFrame* frame = _queue.dequeue(); frame !is null; frame = _queue.dequeue())
        {
            const(ubyte)[] data = cast(const(ubyte)[])frame.packet.data();

            // carry the packet's 802.1p priority (as a rank) into the EZSP queue so a high-priority
            // response jumps ahead of queued background traffic instead of waiting behind it FIFO
            ubyte priority = pcp_priority_map[frame.pcp];
            ZigbeeResult result = send_message(frame.tag, frame.packet.hdr!APSFrame, data, priority);
            if (result != ZigbeeResult.success)
            {
                add_tx_drop();
                _queue.complete(frame.tag, MessageState.failed);
            }
        }
    }

    ZigbeeResult send_message(ubyte tag, ref const APSFrame hdr, const(ubyte)[] data, ubyte priority = 1)
    {
        if (_ezsp_client)
        {
            if (hdr.type != APSFrameType.data)
            {
                writeWarning("Zigbee: cannot send non-data APS frames via EZSP");
                return ZigbeeResult.unsupported;
            }

            EmberApsFrame aps;
            aps.profileId = hdr.profile_id;
            aps.clusterId = hdr.cluster_id;
            aps.sourceEndpoint = hdr.src_endpoint;
            aps.destinationEndpoint = hdr.dst_endpoint;
            aps.options = hdr.security ? EmberApsOption.ENCRYPTION : EmberApsOption.NONE;
            aps.sequence = hdr.counter;

            void* user_data = cast(void*)size_t(tag);
            bool sent;
            if (hdr.delivery_mode == APSDeliveryMode.broadcast)
                sent = _ezsp_client.send_command!EZSP_SendBroadcast(&send_message_response, EmberNodeId(hdr.dst), aps, 0, tag, data, user_data, priority);
            else if (hdr.delivery_mode == APSDeliveryMode.group)
            {
                aps.groupId = hdr.dst;
                sent = _ezsp_client.send_command!EZSP_SendMulticast(&send_message_response, aps, 0, 7, tag, data, user_data, priority);
            }
            else
            {
                aps.options |= EmberApsOption.RETRY;

                NodeMap* n = get_module!ZigbeeProtocolModule.find_node(hdr.pan_id, hdr.dst);
                if (!n)
                    aps.options |= EmberApsOption.ENABLE_ROUTE_DISCOVERY;

                // TODO: handle fragmentation...
                if (hdr.fragmentation != APSFragmentation.none)
                {
                    aps.options |= EmberApsOption.FRAGMENT;
                    if (hdr.fragmentation == APSFragmentation.first)
                        aps.groupId = cast(ushort)(hdr.block_number << 8);
                    else
                        aps.groupId = hdr.block_number;
                }

                sent = _ezsp_client.send_command!EZSP_SendUnicast(&send_message_response, EmberOutgoingMessageType.DIRECT, EmberNodeId(hdr.dst), aps, tag, data, user_data, priority);
            }
            if (!sent)
            {
                version (DebugZigbeeMessageFlow)
                    writeDebugf("Zigbee: APS dispatch FAILED ({0,03}) - {1, 04x}:{2, 02x}->{3, 04x}:{4, 02x} [{5}:{6, 04x}]", tag, hdr.src, hdr.src_endpoint, hdr.dst, hdr.dst_endpoint, profile_name(hdr.profile_id), hdr.cluster_id);
                return ZigbeeResult.failed;
            }

            version (DebugZigbeeMessageFlow)
                writeDebugf("Zigbee: APS dispatch ({0,03}) - {1, 04x}:{2, 02x}->{3, 04x}:{4, 02x} [{5}:{6, 04x}] - [{7}]", tag, hdr.src, hdr.src_endpoint, hdr.dst, hdr.dst_endpoint, profile_name(hdr.profile_id), hdr.cluster_id, cast(void[])data);
        }
        else
        {
            writeWarning("Zigbee: no transport is available for APS transmit");
            return ZigbeeResult.no_network;
        }

        return ZigbeeResult.success;
    }

    void send_message_response(void* user_data, EmberStatus status, ubyte aps_sequence)
    {
        ubyte tag = cast(ubyte)(cast(size_t)user_data);

        if (status != EmberStatus.SUCCESS)
        {
            add_tx_drop();

            if (status == EmberStatus.NETWORK_DOWN)
                _network_status = EmberStatus.NETWORK_DOWN;

            version (DebugZigbeeMessageFlow)
                writeDebugf("Zigbee: APS send FAILED ({0,03}): EmberStatus {1, 02x}", tag, status);

            _queue.complete(tag, MessageState.failed);
            send_queued_messages();
            return;
        }

        if (auto pm = tag in _pending)
        {
            pm.aps.counter = aps_sequence;
            _status.tx_bytes += pm.message_length; // packet counter is adjusted by counter_response_handler()

            version (DebugZigbeeMessageFlow)
                writeDebugf("Zigbee: APS       sent ({0,03}) {1,4}ms - {2, 04x}:{3, 02x}->{4, 04x}:{5, 02x} [{6}:{7, 04x}]", tag, (getTime() - pm.send_time).as!"msecs", pm.aps.src, pm.aps.src_endpoint, pm.aps.dst, pm.aps.dst_endpoint, profile_name(pm.aps.profile_id), pm.aps.cluster_id);

            if (pm.callback)
                pm.callback(tag, MessageState.in_flight);
        }
    }

    void message_sent_handler(EmberOutgoingMessageType type, ushort index_or_destination, EmberApsFrame aps_frame, ubyte message_tag, EmberStatus status, const(ubyte)[] message) nothrow
    {
        if (auto pm = message_tag in _pending)
        {
            version (DebugZigbeeLatency)
                writeDebugf("ZBLAT txair t={0} dst={1,04x} ep={2,02x} cl={3,04x} tag={4} status={5} submit_dt={6}ms", zblat_us(), pm.aps.dst, pm.aps.dst_endpoint, pm.aps.cluster_id, message_tag, status, (getTime() - pm.send_time).as!"msecs");
            if (status != EmberStatus.SUCCESS)
                writeWarningf("Zigbee: APS delivery FAILED: {0} ({1,3}) {2,4}ms - {3, 04x}:{4, 02x}->{5, 04x}:{6, 02x} [{7}:{8, 04x}]", status, message_tag, (getTime() - pm.send_time).as!"msecs", pm.aps.src, pm.aps.src_endpoint, pm.aps.dst, pm.aps.dst_endpoint, profile_name(pm.aps.profile_id), pm.aps.cluster_id);
            else
            {
                version (DebugZigbeeMessageFlow)
                    writeDebugf("Zigbee: APS  delivered ({0,03}) {1,4}ms - {2, 04x}:{3, 02x}->{4, 04x}:{5, 02x} [{6}:{7, 04x}]", message_tag, (getTime() - pm.send_time).as!"msecs", pm.aps.src, pm.aps.src_endpoint, pm.aps.dst, pm.aps.dst_endpoint, profile_name(pm.aps.profile_id), pm.aps.cluster_id);
            }
        }
        else
        {
            version (DebugZigbeeMessageFlow)
                writeDebugf("Zigbee: APS unsolicited message sent ({0,03}) - {1, 04x}:{2, 02x}->{3, 04x}:{4, 02x} [{5}:{6, 04x}] - [{7}]", message_tag, _coordinator.node_id, aps_frame.sourceEndpoint, index_or_destination, aps_frame.destinationEndpoint, profile_name(aps_frame.profileId), aps_frame.clusterId, cast(void[])message);
        }

        _queue.complete(message_tag, status == EmberStatus.SUCCESS ? MessageState.complete : MessageState.delivery_failed);
        send_queued_messages();
    }

    void on_frame_complete(int tag, MessageState state)
    {
        // a transport timeout means the EZSP layer completed but the MessageSent callback never
        // arrived; with the completion contract below this, that should be rare enough to shout about
        if (state == MessageState.timeout)
            log.warningf("APS transport timeout (tag {0}); MessageSent callback lost", tag);

        ubyte t = cast(ubyte)tag;
        if (auto pm = t in _pending)
        {
            if (pm.callback)
                pm.callback(tag, state);
            _pending.remove(t);
        }
    }

    bool start_scan()
    {
        Scan scan = _next_scan;
        _next_scan = Scan.init;
        _scan_failed = false;
        _scan_wait = ScanWait.start | ScanWait.finish;
        auto kind = scan.energy ? EzspNetworkScanType.ENERGY_SCAN : EzspNetworkScanType.ACTIVE_SCAN;
        if (_ezsp_client.send_command!EZSP_StartScan(&scan_started, kind, scan.mask, scan.exponent, &_scan_wait))
            return true;
        _scan_wait = 0;
        return false;
    }

    // StopScan can answer before the last ScanComplete. Neither results nor
    // completion callbacks identify the scan, so keep the next request here.
    void scan_step(ubyte done)
    {
        if (!(_scan_wait & done))
            return;
        _scan_wait &= ~done;
        if (_scan_wait)
            return;
        if (!_draining_scan)
            return end_radio_scan(!_scan_failed);
        _draining_scan = false;
        if (_next_scan.mask && !start_scan())
            end_radio_scan(false);
    }

    void scan_started(void*, sl_status status)
    {
        if (status != sl_status.OK)
            _scan_failed = true;
        scan_step(status == sl_status.OK ? ScanWait.start : ScanWait.start | ScanWait.finish);
    }

    void scan_stopped(void*, EmberStatus)
    {
        scan_step(ScanWait.stop);
    }

    void scan_complete(ubyte, EmberStatus status)
    {
        // Errors describe individual channels. Only success ends the scan.
        if (status == EmberStatus.SUCCESS)
            scan_step(ScanWait.finish);
        else
            _scan_failed = true;
    }

    void energy_scan_result(ubyte channel, int8s rssi)
    {
        if (!_draining_scan)
            report_scan(ScanResult.Kind.peak, channel, rssi);
    }

    void network_found(EmberZigbeeNetwork network, ubyte lqi, int8s rssi)
    {
        if (_draining_scan)
            return;
        WpanNetwork n = WpanNetwork(network.extendedPanId, network.panId, lqi, network.allowingJoin);
        report_scan(ScanResult.Kind.wpan, network.channel, rssi, &n);
    }

    // the start and the stop may both be queued; their failures find nothing left to wait for
    void drop_scan()
    {
        _next_scan = Scan.init;
        _draining_scan = false;
        _scan_wait = 0;
        _ezsp_client.cancel_request(&_scan_wait);
        _ezsp_client.cancel_request(&_scan_wait);
    }

    void set_ezsp_callbacks(bool enable) nothrow
    {
        _sender_eui = EUI64();
        _ezsp_client.set_message_handler(enable ? &ezsp_message : null);
        _ezsp_client.set_callback_handler!EZSP_StackStatusHandler(enable ? &status_handler : null);
        _ezsp_client.set_callback_handler!EZSP_MessageSentHandler(enable ? &message_sent_handler : null);
        _ezsp_client.set_callback_handler!EZSP_MacPassthroughMessageHandler(enable ? &mac_passthrough_handler : null);
        _ezsp_client.set_callback_handler!EZSP_CustomFrameHandler(enable ? &custom_frame_handler : null);
        _ezsp_client.set_callback_handler!EZSP_CounterRolloverHandler(enable ? &counter_rollover_handler : null);
        _ezsp_client.set_callback_handler!EZSP_EnergyScanResultHandler(enable ? &energy_scan_result : null);
        _ezsp_client.set_callback_handler!EZSP_NetworkFoundHandler(enable ? &network_found : null);
        _ezsp_client.set_callback_handler!EZSP_ScanCompleteHandler(enable ? &scan_complete : null);
    }

    void ezsp_state_change(ActiveObject, StateSignal signal) nothrow
    {
        // an ASH reconnect resets the NCP, so the network never survives the client going down
        if (signal == StateSignal.offline || signal == StateSignal.destroyed)
            restart();
    }

    void status_handler(EmberStatus status)
    {
        writeInfo("Zigbee: EZSP NETWORK STATUS CHANGE: ", status);

        if (status == EmberStatus.NETWORK_UP || status == EmberStatus.NETWORK_DOWN)
        {
            _sender_eui = EUI64();
            _network_status = status;
        }
        else if (status == EmberStatus.NETWORK_OPENED)
        {
            // accept joins
        }
        else if (status == EmberStatus.NETWORK_CLOSED)
        {
            // no longer accept joins
        }
    }

    void incoming_message_handler(EUI64 identity, EmberIncomingMessageType type, EmberApsFrame aps_frame, ubyte last_hop_lqi, int8s last_hop_rssi, EmberNodeId sender, ubyte bindingIndex, ubyte addressIndex, const(ubyte)[] message) nothrow
    {
        if (_coordinator.node_id == 0xFFFE || sender >= 0xFFF8)
            return;

        StackPacket p;
        ref hdr = p.init!APSFrame(message);
        switch (type)
        {
            case EmberIncomingMessageType.UNICAST:
            case EmberIncomingMessageType.UNICAST_REPLY:
                // EZSP only provides unicast messages if they were destined for "me"
                hdr.dst = _coordinator.node_id;
                hdr.delivery_mode = APSDeliveryMode.unicast;
                break;
            case EmberIncomingMessageType.MULTICAST_LOOPBACK:
                if (sender != 0)
                    writeWarningf("Zigbee: multicast loopback has unexpected sender {0,04x}", sender);
                // TODO: this loopback message may be useful to bridge to other zigbee interfaces...?
                //       we'll ignore it for now!
                return;
            case EmberIncomingMessageType.MULTICAST:
                hdr.dst = aps_frame.groupId;
                hdr.delivery_mode = APSDeliveryMode.group;
                break;
            case EmberIncomingMessageType.BROADCAST_LOOPBACK:
                if (sender != 0)
                    writeWarningf("Zigbee: broadcast loopback has unexpected sender {0,04x}", sender);
                // TODO: this loopback message may be useful to bridge to other zigbee interfaces...?
                //       we'll ignore it for now!
                return;
            case EmberIncomingMessageType.BROADCAST:
                hdr.dst = 0xFFFF;
                hdr.delivery_mode = APSDeliveryMode.broadcast;
                break;
            case EmberIncomingMessageType.MANY_TO_ONE_ROUTE_REQUEST:
                writeWarning("TODO: Zigbee many-to-one route request is ignored");
                return;
            default:
                writeWarning("Zigbee: unhandled incoming message type: ", cast(int)type);
                return;
        }

        hdr.type = APSFrameType.data;
        hdr.pan_id = _coordinator.pan_id;
        hdr.src = sender;
        hdr.security = (aps_frame.options & EmberApsOption.ENCRYPTION) ? true : false;
        hdr.ack_request = false;

        hdr.dst_endpoint = aps_frame.destinationEndpoint;
        hdr.src_endpoint = aps_frame.sourceEndpoint;
        hdr.cluster_id = aps_frame.clusterId;
        hdr.profile_id = aps_frame.profileId;
        hdr.counter = aps_frame.sequence;

        hdr.flags |= aps_frame.options & EmberApsOption.ZDO_RESPONSE_REQUIRED;

        // TODO: do we need bookkeeping for messages that expect replies?
        //       older stack's required explicit SendReply for reply messages, and I can't determine if it's safe to ignore SendReply these days...
        //       What do we keep? How do we match the NCP bookkeeping expectations for SendReply translation?

        if (aps_frame.options & EmberApsOption.FRAGMENT)
        {
            hdr.block_number = cast(ubyte)aps_frame.groupId;
            if (hdr.block_number == 0)
            {
                hdr.fragmentation = APSFragmentation.first;
                hdr.block_number = aps_frame.groupId >> 8;
            }
            else
                hdr.fragmentation = APSFragmentation.fragment;
            hdr.ack_bitfield = 0; // TODO: ???
        }
        else
        {
            hdr.fragmentation = APSFragmentation.none;
            hdr.block_number = 0;
            hdr.ack_bitfield = 0;
        }

        hdr.last_hop_lqi = last_hop_lqi;
        hdr.last_hop_rssi = last_hop_rssi;

        // record sender...
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        auto n = mod_zb.find_node(_coordinator.pan_id, sender);
        bool identified = identity != EUI64() && !identity.is_zigbee_broadcast;
        if (identified && (!n || n.eui != identity))
        {
            n = mod_zb.attach_node(identity, hdr.pan_id, sender);
            n.via = this;
        }
        if (!n)
            lookup_sender(hdr.pan_id, sender);
        else
        {
            n.seen(identified);
            n.lqi = last_hop_lqi;
            n.rssi = last_hop_rssi;

            if (n.device)
            {
                if (Element* e = n.device.find_element("status.network.zigbee.rssi"))
                    e.value = n.rssi;
                if (Element* e = n.device.find_element("status.network.zigbee.lqi"))
                    e.value = n.lqi;
            }

            mod_zb.note_awake(n);
        }

        version (DebugZigbeeMessageFlow)
            writeDebugf("Zigbee: APS recv ({0, 03}) - {1, 04x}:{2, 02x}<-{3, 04x}:{4, 02x} [{5}:{6, 04x}] - [{7}]", hdr.counter, hdr.dst, hdr.dst_endpoint, hdr.src, hdr.src_endpoint, profile_name(hdr.profile_id), hdr.cluster_id, cast(void[])message);
        version (DebugZigbeeLatency)
            writeDebugf("ZBLAT rx    t={0} src={1,04x} ep={2,02x} cl={3,04x}", zblat_us(), hdr.src, hdr.src_endpoint, hdr.cluster_id);

        incoming_packet(&p.packet);
    }

    void lookup_sender(ushort pan, ushort sender)
    {
        auto zb = get_module!ZigbeeProtocolModule;
        foreach (ref unk; zb.unknown_nodes)
        {
            if (unk.pan_id != pan || unk.id != sender)
                continue;
            if (!unk.request)
                zb.note_work();
            else if (!unk.probing && unk.via is this && !_ezsp_client.lookup_pending(unk.request))
            {
                // A malformed reply can drain the EZSP queue without a callback.
                unk.request = 0;
                zb.note_work();
            }
            return;
        }

        auto pending = ZigbeeProtocolModule.UnknownNode(this, pan, sender);
        uint request = zb.begin_request(pending, false);
        zb.unknown_nodes.pushBack(pending);
        auto token = cast(void*)cast(size_t)request;
        if (!_ezsp_client.send_command!EZSP_LookupEui64ByNodeId(&lookup_eui_response, sender, token))
            lookup_eui_response(token, EmberStatus.ERR_FATAL, EmberEUI64.init);
    }

    void lookup_eui_response(void* user_data, EmberStatus status, EmberEUI64 eui64)
    {
        auto zb = get_module!ZigbeeProtocolModule;
        auto unk = zb.pending_request(user_data);
        if (!unk)
            return;
        if (_coordinator.node_id == 0xFFFE || unk.pan_id != _coordinator.pan_id)
        {
            zb.forget_pending(unk.pan_id, unk.id);
            return;
        }
        auto identity = EUI64(eui64[]);
        if (status == EmberStatus.SUCCESS && identity != EUI64() && !identity.is_zigbee_broadcast)
            zb.complete_request(*unk, identity);
        else
        {
            unk.request = 0;
            zb.note_work();
        }
    }

    void mac_passthrough_handler(EmberMacPassthroughType message_type, ubyte last_hop_lqi, int8s last_hop_rssi, const(ubyte)[] message) nothrow
    {
        writeWarningf("TODO: Zigbee MAC passthrough frame ignored: type={0}, length={1}", message_type, message.length);
    }

    void counter_response_handler(ushort[EmberCounterType.TYPE_COUNT] counters) nothrow
    {
        _counter_pending = false;

        // TODO: consider; should we count MAC_TX/RX_XXX or APS_DATA_TX/RX_XXX?
        _status.rx_packets += counters[EmberCounterType.MAC_RX_BROADCAST];
        _status.tx_packets += counters[EmberCounterType.MAC_TX_BROADCAST];
        _status.rx_packets += counters[EmberCounterType.MAC_RX_UNICAST];
        _status.tx_packets += counters[EmberCounterType.MAC_TX_UNICAST_SUCCESS];
        _status.tx_dropped += counters[EmberCounterType.MAC_TX_UNICAST_FAILED];

        // TODO: is there any other statistics we want to collect or log?
        //       useful debug information?
    }

    void counter_rollover_handler(EmberCounterType type) nothrow
    {
        switch (type)
        {
            case EmberCounterType.MAC_RX_BROADCAST:
                _status.rx_packets += 0x10000; break;
            case EmberCounterType.MAC_TX_BROADCAST:
                _status.tx_packets += 0x10000; break;
            case EmberCounterType.MAC_RX_UNICAST:
                _status.rx_packets += 0x10000; break;
            case EmberCounterType.MAC_TX_UNICAST_SUCCESS:
                _status.tx_packets += 0x10000; break;
            case EmberCounterType.MAC_TX_UNICAST_FAILED:
                _status.tx_dropped += 0x10000; break;
            default:
                // should we log this? is it interesting?
                writeWarning("Zigbee: EZSP counter rollover - ", type);
                break;
        }
    }

    void custom_frame_handler(const(ubyte)[] payload) nothrow
    {
        writeWarningf("TODO: Zigbee custom EZSP frame ignored: length={0}", payload.length);
    }

    void ezsp_message(ubyte sequence, ushort command, const(ubyte)[] message) nothrow
    {
        import protocol.ezsp : ezsp_deserialise;

        switch (command)
        {
            case EZSP_IncomingSenderEui64Handler.Command:
                EZSP_IncomingSenderEui64Handler.Response sender;
                _sender_eui = message.ezsp_deserialise(sender) ? EUI64(sender.senderEui64) : EUI64();
                break;
            case EZSP_IncomingMessageHandler.Command:
                // The sender belongs to this callback even if decoding fails.
                auto identity = _sender_eui;
                _sender_eui = EUI64();
                EZSP_IncomingMessageHandler.Response frame;
                if (message.ezsp_deserialise(frame))
                    incoming_message_handler(identity, frame.tupleof);
                break;
            default:
                writeErrorf("Zigbee: unhandled EZSP message: x{0,04x}", command);
        }
    }

    unittest
    {
        import urt.mem : alloc, free;

        auto clients = Collection!EZSPClient();
        auto client = clients.create("scanner", ObjectFlags.disabled);
        scope(exit) free(client);
        scope(exit) clients.remove(client);
        client.hold_commands_for_test(true);
        scope(exit) client.hold_commands_for_test(false);
        auto radio = alloc!ZigbeeInterface(CID(3));
        scope(exit) free(radio);
        radio._ezsp_client = client;
        radio._state = State.running;
        scope(exit) radio._state = State.disabled;

        static struct Heard
        {
        nothrow @nogc:
            uint results, completed, failed;
            void on(const(ScanResult)* r, bool ok)
            {
                if (r)
                {
                    assert(r.kind == ScanResult.Kind.peak && r.channel == 15 && r.dbm == -70);
                    ++results;
                }
                else if (ok)
                    ++completed;
                else
                    ++failed;
            }
        }
        Heard heard;
        ushort[1] channel = [27];
        assert(!radio.start_radio_scan(true, channel[], 100.msecs, &heard.on));
        channel[0] = 15;

        bool start()
            => radio.start_radio_scan(true, channel[], 100.msecs, &heard.on);

        assert(start() && client.queued_count == 1 && !start());
        radio.scan_started(null, sl_status.OK);
        radio.energy_scan_result(15, -70);
        radio.scan_complete(0, EmberStatus.SUCCESS);
        assert(heard == Heard(1, 1, 0));

        assert(start());
        client.cancel_request(&radio._scan_wait);
        assert(heard == Heard(1, 1, 1));

        // EZSP v13 answers StopScan, reports each unscanned channel, then completes.
        assert(start());
        radio.scan_started(null, sl_status.OK);
        radio.cancel_radio_scan();
        radio.scan_stopped(null, EmberStatus.SUCCESS);
        auto queued = client.queued_count;
        assert(start() && !start());
        foreach (i; 0 .. 15)
            radio.scan_complete(cast(ubyte)(12 + i), EmberStatus.MAC_COMMAND_TRANSMIT_FAILURE);
        radio.energy_scan_result(15, -70);
        assert(client.queued_count == queued && heard == Heard(1, 1, 1));
        radio.scan_complete(0, EmberStatus.SUCCESS);
        assert(client.queued_count == queued + 1 && !start());
        radio.scan_started(null, sl_status.OK);
        radio.energy_scan_result(15, -70);
        radio.scan_complete(0, EmberStatus.SUCCESS);
        assert(heard == Heard(2, 2, 1));

        // The terminal callback can also precede the stop response.
        assert(start());
        radio.scan_started(null, sl_status.OK);
        radio.cancel_radio_scan();
        radio.scan_complete(0, EmberStatus.SUCCESS);
        assert(start());
        radio.cancel_radio_scan();
        queued = client.queued_count;
        radio.scan_stopped(null, EmberStatus.INVALID_CALL);
        assert(client.queued_count == queued);

        // A refused stop leaves the scan to run out.
        assert(start());
        radio.scan_started(null, sl_status.OK);
        radio.cancel_radio_scan();
        radio.scan_stopped(null, EmberStatus.INVALID_CALL);
        assert(start());
        radio.scan_complete(0, EmberStatus.SUCCESS);
        radio.scan_started(null, sl_status.OK);
        radio.scan_complete(15, EmberStatus.INVALID_CALL);
        assert(!start() && heard == Heard(2, 2, 1));
        radio.scan_complete(0, EmberStatus.SUCCESS);
        assert(heard == Heard(2, 2, 2));

        assert(start());
        radio.offline();
        assert(heard == Heard(2, 2, 3));
        radio.drop_scan();
        radio.scan_complete(0, EmberStatus.SUCCESS);
        assert(heard == Heard(2, 2, 3));
    }
}

unittest
{
    import urt.mem : alloc, free;
    import manager.device;
    import manager.series : register_value_format;

    auto clients = Collection!EZSPClient();
    auto client = clients.create("sender", ObjectFlags.disabled);
    scope(exit) free(client);
    scope(exit) clients.remove(client);
    client.hold_commands_for_test(true);
    scope(exit) client.hold_commands_for_test(false);
    auto coord = alloc!ZigbeeCoordinator(CID(2));
    scope(exit) free(coord);
    auto radio = alloc!ZigbeeInterface(CID(3));
    scope(exit) free(radio);
    enum ushort pan = 0x1234, a = 101, b = 202;
    auto first = EUI64(2,1,2,3,4,5,6,7);
    auto second = EUI64(2,1,2,3,4,5,6,8);
    coord.set_test_pan(pan);
    scope(exit) coord.set_test_pan(0xFFFF);
    radio._coordinator = coord;
    radio._ezsp_client = client;
    radio.set_ezsp_callbacks(true);
    scope(exit) radio.set_ezsp_callbacks(false);
    coord.subscribe_client(client, true);
    scope(exit) coord.subscribe_client(client, false);
    auto zb = get_module!ZigbeeProtocolModule;

    void sender(EUI64 eui)
    {
        client.inject_callback_for_test(EZSP_IncomingSenderEui64Handler.Command, eui.b[]);
    }

    void frame(ushort id, ubyte kind = 0, byte strength = -40)
    {
        ubyte[19] data = [kind, 4,1, 10,0, 1,1, 0,0, 0,0, 1,
                          90, cast(ubyte)strength, cast(ubyte)id, cast(ubyte)(id >> 8), 255,255,0];
        client.inject_callback_for_test(EZSP_IncomingMessageHandler.Command, data[]);
    }

    void trust_leave(ushort id, EUI64 eui)
    {
        ubyte[14] trust;
        trust[0..2] = id.nativeToLittleEndian;
        trust[2..10] = eui.b[];
        trust[10] = EmberDeviceUpdate.DEVICE_LEFT;
        trust[11] = EmberJoinDecision.NO_ACTION;
        client.inject_callback_for_test(EZSP_TrustCenterJoinHandler.Command, trust[]);
    }

    void leave(ushort id, EUI64 eui)
    {
        ubyte[13] child;
        child[2..4] = id.nativeToLittleEndian;
        child[4..12] = eui.b[];
        child[12] = EmberNodeType.SLEEPY_END_DEVICE;
        client.inject_callback_for_test(EZSP_ChildJoinHandler.Command, child[]);
        trust_leave(id, eui);
    }

    foreach (i; 0..5)
    {
        auto n = zb.attach_node(first, pan, a);
        if (i != 4)
            sender(first);
        if (i == 1)
            frame(0, EmberIncomingMessageType.MULTICAST_LOOPBACK);
        else if (i == 2)
            client.inject_callback_for_test(EZSP_IncomingMessageHandler.Command, null);
        else
            frame(a);
        assert((n.rssi == -40) == (i != 1 && i != 2));
        auto prior = n.last_seen;
        leave(a, first);
        assert(!zb.find_node(pan, a) && !n.available);
        if (i == 3)
            sender(second);
        frame(b);
        if (i == 3)
        {
            assert(!client.queued_count);
            assert(zb.find_node(pan, b).rssi == -40);
        }
        else
        {
            assert(client.queued_count == 1 && !zb.find_node(pan, b));
            client.complete_lookup_for_test(second.b);
        }
        frame(b, 0, -66);
        auto owner = zb.find_node(pan, b);
        assert(owner && owner.eui == second && owner.rssi == -66);
        assert(!n.available && n.rssi != -66 && n.last_seen == prior);
        zb.remove_node(first);
        zb.remove_node(second);
    }

    DeviceTable devices;
    auto n = zb.attach_node(first, pan, a);
    scope(exit) zb.remove_node(first);
    auto builder = devices.create("sender-test");
    n.device = builder.device;
    auto address = builder.element("status.network.zigbee.address", register_value_format(n.id));
    address.value = n.id;
    auto signal = builder.element("status.network.zigbee.rssi", register_value_format!byte());
    builder.commit();
    n.seen();
    leave(a, first);
    assert(!n.available && address.value.asUint == 0xFFFE && !zb.find_node(pan, a));
    assert(n.device.online_status == OnlineStatus.offline);
    sender(first);
    frame(b, 0, -61);
    assert(zb.find_node(first) is n && zb.find_node(pan, b) is n);
    assert(n.id == b && address.value.asUint == b && signal.value.asLong == -61);
    assert(n.device.online_status == OnlineStatus.online);

    auto other = zb.attach_node(second, pan, a);
    scope(exit) zb.remove_node(second);
    leave(a, first);
    assert(zb.find_node(pan, a) is other && other.id == a);
    assert(zb.find_node(pan, b) is n && n.device.online_status == OnlineStatus.online);
    sender(second);
    frame(b, 0, -72);
    assert(!zb.find_node(pan, a) && zb.find_node(pan, b) is other);
    assert(zb.find_node(second) is other && other.id == b && other.rssi == -72);
    assert(zb.find_node(first) is n && !n.available && n.rssi == -61);
    assert(address.value.asUint == 0xFFFE && n.device.online_status == OnlineStatus.offline);

    frame(a);
    assert(client.queued_count == 1);
    sender(first);
    frame(a);
    client.complete_lookup_for_test(second.b);
    assert(zb.find_node(pan, a) is n && zb.find_node(pan, b) is other);
    assert(address.value.asUint == a && n.device.online_status == OnlineStatus.online);

    // Traffic without an EUI at the old address cannot confirm that it still belongs to first.
    enum ushort c = 303;
    frame(c);
    frame(c);
    frame(a, 0, -53);
    assert(n.rssi == -53);
    assert(client.queued_count == 1);
    client.complete_lookup_for_test(first.b);
    assert(!zb.find_node(pan, a) && zb.find_node(pan, c) is n && zb.find_node(first) is n);
    assert(n.id == c && address.value.asUint == c && n.device.online_status == OnlineStatus.online);

    // Newer evidence for the same EUI wins even at a different short address.
    frame(a);
    sender(first);
    frame(c);
    client.complete_lookup_for_test(first.b);
    assert(!zb.find_node(pan, a) && zb.find_node(pan, c) is n);
    assert(address.value.asUint == c && n.device.online_status == OnlineStatus.online);

    import protocol.zigbee.controller : ZigbeeController;
    import protocol.zigbee.zdo : ZDOStatus;
    auto controller = alloc!ZigbeeController(CID(4));
    scope(exit) free(controller);

    void* probe()
    {
        frame(a);
        client.complete_lookup_for_test(first.b, EmberStatus.ERR_FATAL);
        assert(zb.unknown_nodes.length == 1);
        ref unk = zb.unknown_nodes[0];
        assert(!unk.request && unk.pan_id == pan && unk.id == a);
        return cast(void*)cast(size_t)zb.begin_request(unk, true);
    }

    void answer(void* request, EUI64 eui)
    {
        ubyte[10] data;
        data[0..8] = eui.b[];
        data[8..10] = a.nativeToLittleEndian;
        controller.probe_response(ZigbeeResult.success, ZDOStatus.success, data[], request);
    }

    auto old = probe();
    sender(first);
    frame(a);
    assert(!zb.unknown_nodes.length);
    answer(old, second);
    assert(zb.find_node(pan, a) is n && zb.find_node(pan, b) is other && !zb.find_node(pan, c));
    assert(address.value.asUint == a && n.device.online_status == OnlineStatus.online);

    // A claim followed by a leave must invalidate both kinds of outstanding reply.
    leave(a, first);
    frame(a);
    sender(first);
    frame(a);
    leave(a, first);
    client.complete_lookup_for_test(second.b);
    assert(!zb.find_node(pan, a) && zb.find_node(pan, b) is other && !n.available);
    assert(address.value.asUint == 0xFFFE && n.device.online_status == OnlineStatus.offline);

    old = probe();
    sender(first);
    frame(a);
    leave(a, first);
    auto current = probe();
    answer(old, second);
    assert(!zb.find_node(pan, a) && zb.find_node(pan, b) is other && !n.available);
    assert(address.value.asUint == 0xFFFE && n.device.online_status == OnlineStatus.offline);
    answer(current, first);
    assert(!zb.unknown_nodes.length && zb.find_node(pan, a) is n && zb.find_node(first) is n);
    assert(n.id == a && address.value.asUint == a && n.device.online_status == OnlineStatus.online);

    // A trust-center leave before resolution retires only the outstanding request.
    leave(a, first);
    frame(a);
    trust_leave(a, first);
    client.complete_lookup_for_test(first.b);
    assert(!zb.unknown_nodes.length && !zb.find_node(pan, a) && !n.available);
    assert(address.value.asUint == 0xFFFE && n.device.online_status == OnlineStatus.offline);
    frame(a);
    client.complete_lookup_for_test(first.b);
    assert(zb.find_node(pan, a) is n && address.value.asUint == a && n.device.online_status == OnlineStatus.online);

    leave(a, first);
    old = probe();
    trust_leave(a, first);
    assert(!zb.unknown_nodes.length);
    current = probe();
    answer(old, first);
    assert(!zb.find_node(pan, a) && !n.available && zb.find_node(pan, b) is other);
    assert(address.value.asUint == 0xFFFE && n.device.online_status == OnlineStatus.offline);
    answer(current, first);
    trust_leave(a, second);
    assert(!zb.unknown_nodes.length && zb.find_node(pan, a) is n && zb.find_node(pan, b) is other);
    assert(n.id == a && address.value.asUint == a && n.device.online_status == OnlineStatus.online);
}
