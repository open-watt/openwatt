module protocol.zigbee.iface;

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

struct ZigbeeNetworkFound
{
    ubyte[8] extended_pan_id;
    ushort pan_id;
    ubyte channel;
    ubyte lqi;
    byte rssi;
    bool allow_join;
}

// a null network ends the scan, ok telling whether it ran to completion
alias NetworkScanHandler = void delegate(const(ZigbeeNetworkFound)* network, bool ok) nothrow @nogc;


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
        // the scan's owner may start another as it hears, so not before the old client is behind us
        ScanHandler handler;
        ScanState retired = retire_scan(handler);
        if (_subscribed)
        {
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
        scan_ended(retired, handler, null, false);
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

    override bool start_energy_scan(scope const(ushort)[] channels, Duration dwell, EnergyScanHandler handler)
    {
        uint mask = 0;
        foreach (c; channels)
        {
            if (c < 11 || c > 26)
                return false;
            mask |= 1u << c;
        }
        // the NCP listens for 2^n + 1 scan periods of 960 symbols
        enum long scan_period_us = 15_360;
        ubyte exponent = 0;
        while (exponent < 14 && ((1 << exponent) + 1) * scan_period_us < dwell.as!"usecs")
            ++exponent;
        ScanHandler h;
        h.energy = handler;
        return start_scan(ScanState.energy, mask, exponent, h);
    }

    override void cancel_energy_scan()
    {
        if (_scan == ScanState.energy)
            stop_scan();
    }

    // beacons for the networks in range; false where a scan is running or one cancelled has yet to stop
    bool start_network_scan(uint channels, NetworkScanHandler handler)
    {
        ScanHandler h;
        h.network = handler;
        return start_scan(ScanState.network, channels, 3, h);
    }

    void cancel_network_scan()
    {
        if (_scan == ScanState.network)
            stop_scan();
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

        abandon_scan();
        set_ezsp_callbacks(false);

        if (_subscribed)
        {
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

    // a scan that has reported its end stays in draining, holding off the next, until the NCP has
    // stopped scanning and the client holds no request of ours whose answer could be taken for the next scan's
    enum ScanState : ubyte
    {
        idle,
        energy,
        network,
        draining,
    }

    union ScanHandler
    {
        EnergyScanHandler energy;
        NetworkScanHandler network;
    }

    ScanHandler _scan_handler;
    ChannelEnergy[16] _energy_readings;
    ubyte _energy_count;
    ScanState _scan;
    bool _start_pending;
    bool _stop_pending;
    bool _ncp_scanning;

    // this is used to store the sender EUI64 for the next incoming message
    EUI64 _sender_eui;
    package(protocol.zigbee) EmberStatus _network_status;
    ZigbeeCoordinator _coordinator;

    bool _leave_sent;
    bool _subscribed;
    bool _counter_pending;
    ubyte _max_in_flight = 3;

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

    bool start_scan(ScanState kind, uint channels, ubyte duration, ScanHandler handler)
    {
        enum uint all_channels = 0x07FFF800;
        if (!running || _scan != ScanState.idle)
            return false;
        EzspNetworkScanType type = kind == ScanState.energy ? EzspNetworkScanType.ENERGY_SCAN : EzspNetworkScanType.ACTIVE_SCAN;
        // owned before the send, which can complete the request on the spot
        _scan = kind;
        _scan_handler = handler;
        _energy_count = 0;
        _start_pending = true;
        _ncp_scanning = true;
        set_scan_callbacks(true);
        if (!_ezsp_client.send_command!EZSP_StartScan(&scan_started, type, channels ? channels : all_channels, duration, &_scan))
        {
            reset_scan();
            return false;
        }
        return true;
    }

    void stop_scan()
    {
        _scan = ScanState.draining;
        // set before the send, which can fail the request on the spot; refused, the scan runs out on its own
        _stop_pending = true;
        if (!_ezsp_client.send_command!EZSP_StopScan(&scan_stopped, &_scan))
        {
            _stop_pending = false;
            drain_scan();
        }
    }

    void reset_scan()
    {
        if (_ezsp_client)
            set_scan_callbacks(false);
        _scan = ScanState.idle;
        _start_pending = false;
        _stop_pending = false;
        _ncp_scanning = false;
    }

    void end_scan(bool ok)
    {
        ScanState ended = _scan;
        ScanHandler handler = _scan_handler;
        _scan = ScanState.draining;
        drain_scan();
        // copied out: the handler may start the next scan, which fills the same buffer
        ChannelEnergy[_energy_readings.length] readings = _energy_readings;
        scan_ended(ended, handler, ok ? readings[0 .. _energy_count] : null, ok);
    }

    void drain_scan()
    {
        if (_scan == ScanState.draining && !_start_pending && !_stop_pending && !_ncp_scanning)
            reset_scan();
    }

    void abandon_scan()
    {
        ScanHandler handler;
        ScanState retired = retire_scan(handler);
        scan_ended(retired, handler, null, false);
    }

    // cancelling fails each request back into us, which finds nothing left to act on
    ScanState retire_scan(out ScanHandler handler)
    {
        ScanState retired = _scan;
        if (retired == ScanState.idle)
            return retired;
        handler = _scan_handler;
        bool start_pending = _start_pending, stop_pending = _stop_pending;
        reset_scan();
        if (EZSPClient c = _ezsp_client.get)
        {
            if (start_pending)
                c.cancel_request(&_scan);
            if (stop_pending)
                c.cancel_request(&_scan);
        }
        return retired;
    }

    static void scan_ended(ScanState ended, ScanHandler handler, scope const(ChannelEnergy)[] readings, bool ok)
    {
        if (ended == ScanState.energy)
            handler.energy(readings, ok);
        else if (ended == ScanState.network)
            handler.network(null, ok);
    }

    void set_scan_callbacks(bool enable)
    {
        _ezsp_client.set_callback_handler!EZSP_EnergyScanResultHandler(enable ? &energy_scan_result : null);
        _ezsp_client.set_callback_handler!EZSP_NetworkFoundHandler(enable ? &network_found : null);
        _ezsp_client.set_callback_handler!EZSP_ScanCompleteHandler(enable ? &scan_complete : null);
    }

    void scan_started(void*, sl_status status)
    {
        if (_scan == ScanState.idle)
            return;
        _start_pending = false;
        if (status == sl_status.OK)
            return drain_scan();
        _ncp_scanning = false;
        if (_scan == ScanState.energy || _scan == ScanState.network)
            end_scan(false);
        else
            drain_scan();
    }

    // a stop the NCP refused leaves its scan running, to end at scan_complete
    void scan_stopped(void*, EmberStatus status)
    {
        if (_scan == ScanState.idle)
            return;
        _stop_pending = false;
        if (status == EmberStatus.SUCCESS)
            _ncp_scanning = false;
        drain_scan();
    }

    void energy_scan_result(ubyte channel, int8s rssi)
    {
        if (_scan == ScanState.energy && _energy_count < _energy_readings.length)
            _energy_readings[_energy_count++] = ChannelEnergy(channel, rssi);
    }

    void network_found(EmberZigbeeNetwork network, ubyte lqi, int8s rssi)
    {
        if (_scan != ScanState.network)
            return;
        ZigbeeNetworkFound found;
        found.extended_pan_id = network.extendedPanId;
        found.pan_id = network.panId;
        found.channel = network.channel;
        found.lqi = lqi;
        found.rssi = rssi;
        found.allow_join = network.allowingJoin;
        _scan_handler.network(&found, true);
    }

    void scan_complete(ubyte channel, EmberStatus status)
    {
        _ncp_scanning = false;
        if (_scan == ScanState.energy || _scan == ScanState.network)
            end_scan(status == EmberStatus.SUCCESS);
        else
            drain_scan();
    }

    void set_ezsp_callbacks(bool enable) nothrow
    {
        _ezsp_client.set_message_handler(enable ? &unhandled_message : null);
        _ezsp_client.set_callback_handler!EZSP_StackStatusHandler(enable ? &status_handler : null);
        _ezsp_client.set_callback_handler!EZSP_IncomingSenderEui64Handler(enable ? &incoming_message_sender : null);
        _ezsp_client.set_callback_handler!EZSP_IncomingMessageHandler(enable ? &incoming_message_handler : null);
        _ezsp_client.set_callback_handler!EZSP_MessageSentHandler(enable ? &message_sent_handler : null);
        _ezsp_client.set_callback_handler!EZSP_MacPassthroughMessageHandler(enable ? &mac_passthrough_handler : null);
        _ezsp_client.set_callback_handler!EZSP_CustomFrameHandler(enable ? &custom_frame_handler : null);
        _ezsp_client.set_callback_handler!EZSP_CounterRolloverHandler(enable ? &counter_rollover_handler : null);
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
            _network_status = status;
        else if (status == EmberStatus.NETWORK_OPENED)
        {
            // accept joins
        }
        else if (status == EmberStatus.NETWORK_CLOSED)
        {
            // no longer accept joins
        }
    }

    void incoming_message_sender(ubyte[8] sender) nothrow
    {
        _sender_eui = EUI64(sender);
    }
    void incoming_message_handler(EmberIncomingMessageType type, EmberApsFrame aps_frame, ubyte last_hop_lqi, int8s last_hop_rssi, EmberNodeId sender, ubyte bindingIndex, ubyte addressIndex, const(ubyte)[] message) nothrow
    {
        if (_coordinator.node_id == 0xFFFE)
            return; // not joined to a network...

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
        if (!n)
        {
            if (_sender_eui != EUI64())
            {
                n = mod_zb.attach_node(_sender_eui, _coordinator.pan_id, sender);    
                n.via = this;
                _sender_eui = EUI64();
            }
            else
                _ezsp_client.send_command!EZSP_LookupEui64ByNodeId(&lookup_eui_response, sender, cast(void*)(size_t(_coordinator.pan_id) << 16 | sender));
        }
        else
        {
            n.seen();
            n.lqi = last_hop_lqi;
            n.rssi = last_hop_rssi;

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
            writeDebugf("Zigbee: APS recv ({0, 03}) - {1, 04x}:{2, 02x}<-{3, 04x}:{4, 02x} [{5}:{6, 04x}] - [{7}]", hdr.counter, hdr.dst, hdr.dst_endpoint, hdr.src, hdr.src_endpoint, profile_name(hdr.profile_id), hdr.cluster_id, cast(void[])message);
        version (DebugZigbeeLatency)
            writeDebugf("ZBLAT rx    t={0} src={1,04x} ep={2,02x} cl={3,04x}", zblat_us(), hdr.src, hdr.src_endpoint, hdr.cluster_id);

        incoming_packet(&p.packet);
    }

    void lookup_eui_response(void* user_data, EmberStatus status, EmberEUI64 eui64)
    {
        ushort sender = cast(ushort)(cast(size_t)user_data);
        // the network may have gone down, or come up as another, while the lookup was out
        if (_coordinator.node_id == 0xFFFE || cast(ushort)(cast(size_t)user_data >> 16) != _coordinator.pan_id)
            return;
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;

        if (status == EmberStatus.SUCCESS)
        {
            auto n = mod_zb.attach_node(EUI64(eui64[]), _coordinator.pan_id, sender);
            n.seen();
            n.via = this;
            mod_zb.note_awake(n);
        }
        else
            mod_zb.discover_node(this, _coordinator.pan_id, sender);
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

    void unhandled_message(ubyte sequence, ushort command, const(ubyte)[] message) nothrow
    {
        switch (command)
        {
            default:
                writeErrorf("Zigbee: unhandled EZSP message: x{0,04x}", command);
        }
    }

}


unittest
{
    import manager.expression : NamedArgument;

    alias ScanState = ZigbeeInterface.ScanState;

    static struct Seen
    {
    nothrow @nogc:
        uint readings, completed, failed, networks, ended;
        bool ended_ok;
        void energy(scope const(ChannelEnergy)[] heard, bool ok)
        {
            foreach (ref r; heard)
            {
                assert(r.channel == 15 && r.dbm == -70);
                ++readings;
            }
            if (ok)
                ++completed;
            else
            {
                assert(!heard.length);
                ++failed;
            }
        }
        void network(const(ZigbeeNetworkFound)* found, bool ok)
        {
            if (found)
            {
                assert(found.channel == 20 && found.pan_id == 0x1A2B && found.lqi == 200 && found.rssi == -60 && found.allow_join);
                ++networks;
            }
            else
            {
                ++ended;
                ended_ok = ok;
            }
        }
    }

    // never started: the client refuses every send, which is the rejection path
    EZSPClient client = Collection!EZSPClient().create("scan-test-ezsp", ObjectFlags.dynamic);
    assert(client);
    ZigbeeInterface z = Collection!ZigbeeInterface().create("scan-test-zigbee", ObjectFlags.dynamic, NamedArgument("ezsp-client", client));
    assert(z);
    scope (exit)
    {
        z.destroy();
        client.destroy();
        Collection!BaseInterface().update_all();
        Collection!EZSPClient().update_all();
    }

    Seen seen;
    assert(!z.start_energy_scan(null, 100.msecs, &seen.energy) && !z.start_network_scan(0, &seen.network));
    ushort[1] off_band = [27];
    assert(!z.start_energy_scan(off_band[], 100.msecs, &seen.energy));
    assert(z._scan == ScanState.idle && !z._start_pending && !z._ncp_scanning);

    // as start_scan leaves it once the client has taken the request
    void begin_energy()
    {
        z._scan = ScanState.energy;
        z._scan_handler.energy = &seen.energy;
        z._energy_count = 0;
        z._start_pending = true;
        z._ncp_scanning = true;
    }
    // the unstarted client refuses the stop, so stand in for one it queued
    void cancel_energy(bool stop_queued)
    {
        z.cancel_energy_scan();
        assert(z._scan == ScanState.draining && !z._stop_pending);
        z._stop_pending = stop_queued;
    }

    begin_energy();
    z.scan_started(null, sl_status.OK);
    z.energy_scan_result(15, -70);
    assert(z._scan == ScanState.energy);
    z.scan_complete(0, EmberStatus.SUCCESS);
    assert(seen.readings == 1 && seen.completed == 1 && seen.failed == 0 && z._scan == ScanState.idle);

    // what the client makes of a start it could not deliver
    begin_energy();
    z.scan_started(null, sl_status.FAIL);
    assert(seen.failed == 1 && z._scan == ScanState.idle);

    begin_energy();
    z.scan_started(null, sl_status.OK);
    z.scan_complete(15, EmberStatus.ERR_FATAL);
    assert(seen.failed == 2 && z._scan == ScanState.idle);

    // a cancelled scan reports nothing more, and the stop's answer frees the next
    begin_energy();
    z.scan_started(null, sl_status.OK);
    cancel_energy(true);
    z.energy_scan_result(15, -70);
    z.scan_stopped(null, EmberStatus.SUCCESS);
    assert(z._scan == ScanState.idle && seen.readings == 1 && seen.completed == 1 && seen.failed == 2);

    // the scan running out first still waits on the stop's answer, which the client would deliver here
    begin_energy();
    z.scan_started(null, sl_status.OK);
    cancel_energy(true);
    z.scan_complete(0, EmberStatus.SUCCESS);
    assert(z._scan == ScanState.draining && z._stop_pending);
    z.scan_stopped(null, EmberStatus.INVALID_CALL);
    assert(z._scan == ScanState.idle && seen.completed == 1);

    // a refused stop leaves the NCP scanning until it says otherwise
    begin_energy();
    z.scan_started(null, sl_status.OK);
    cancel_energy(true);
    z.scan_stopped(null, EmberStatus.INVALID_CALL);
    assert(z._scan == ScanState.draining && z._ncp_scanning);
    z.scan_complete(0, EmberStatus.SUCCESS);
    assert(z._scan == ScanState.idle);

    // a stop refused after the scan is already over has nothing left to wait for
    begin_energy();
    z.scan_started(null, sl_status.OK);
    z._ncp_scanning = false;
    z.cancel_energy_scan();
    assert(z._scan == ScanState.idle);

    // as does one the client would not queue
    begin_energy();
    z.scan_started(null, sl_status.OK);
    cancel_energy(false);
    assert(z._scan == ScanState.draining);
    z.scan_complete(0, EmberStatus.SUCCESS);
    assert(z._scan == ScanState.idle);

    // cancelled before its start was answered
    begin_energy();
    cancel_energy(true);
    z.scan_started(null, sl_status.FAIL);
    assert(z._scan == ScanState.draining && z._stop_pending && seen.failed == 2);
    z.scan_stopped(null, EmberStatus.INVALID_CALL);
    assert(z._scan == ScanState.idle);

    // answers to a scan that is over reach nobody
    z.scan_started(null, sl_status.FAIL);
    z.scan_stopped(null, EmberStatus.SUCCESS);
    z.scan_complete(0, EmberStatus.SUCCESS);
    assert(z._scan == ScanState.idle && seen.completed == 1 && seen.failed == 2);

    begin_energy();
    z._scan = ScanState.network;
    z._scan_handler.network = &seen.network;
    z.cancel_energy_scan();
    assert(z._scan == ScanState.network);
    z.scan_started(null, sl_status.OK);
    EmberZigbeeNetwork network;
    network.channel = 20;
    network.panId = 0x1A2B;
    network.allowingJoin = true;
    z.network_found(network, 200, -60);
    z.scan_complete(0, EmberStatus.SUCCESS);
    assert(seen.networks == 1 && seen.ended == 1 && seen.ended_ok && z._scan == ScanState.idle);

    // a handler that starts the next scan still reads the scan it was told about
    static struct Rescanner
    {
    nothrow @nogc:
        ZigbeeInterface z;
        uint told;
        void energy(scope const(ChannelEnergy)[] heard, bool ok)
        {
            assert(ok && heard.length == 1);
            z._energy_count = 1;
            z._energy_readings[0] = ChannelEnergy(26, 0);
            assert(heard[0].channel == 15 && heard[0].dbm == -70);
            ++told;
        }
    }
    Rescanner rescanner = Rescanner(z);
    begin_energy();
    z._scan_handler.energy = &rescanner.energy;
    z.scan_started(null, sl_status.OK);
    z.energy_scan_result(15, -70);
    z.scan_complete(0, EmberStatus.SUCCESS);
    assert(rescanner.told == 1 && z._scan == ScanState.idle);

    // going down fails a live scan, and is already idle when its owner hears
    static struct Restarter
    {
    nothrow @nogc:
        ZigbeeInterface z;
        uint failed;
        bool idle_when_told;
        void energy(scope const(ChannelEnergy)[] heard, bool ok)
        {
            assert(!ok && !heard.length);
            ++failed;
            idle_when_told = z._scan == ZigbeeInterface.ScanState.idle && !z._start_pending && !z._stop_pending;
        }
    }
    Restarter restarter = Restarter(z);
    begin_energy();
    z._scan_handler.energy = &restarter.energy;
    z.abandon_scan();
    assert(restarter.failed == 1 && restarter.idle_when_told && z._scan == ScanState.idle);

    // changing client retires the scan against the old one before its owner can act on the new
    static struct Swapped
    {
    nothrow @nogc:
        ZigbeeInterface z;
        EZSPClient expected;
        uint failed;
        void energy(scope const(ChannelEnergy)[] heard, bool ok)
        {
            assert(!ok && !heard.length && z.ezsp_client is expected && z._scan == ZigbeeInterface.ScanState.idle);
            ++failed;
        }
    }
    EZSPClient other = Collection!EZSPClient().create("scan-test-ezsp-2", ObjectFlags.dynamic);
    assert(other);
    Swapped swapped = Swapped(z, other);
    begin_energy();
    z._scan_handler.energy = &swapped.energy;
    assert(z.ezsp_client(other));
    assert(swapped.failed == 1);
    assert(z.ezsp_client(client));
    other.destroy();

    // and takes a drained-but-unanswered stop with it
    begin_energy();
    z.scan_started(null, sl_status.OK);
    cancel_energy(true);
    z.scan_complete(0, EmberStatus.SUCCESS);
    z.abandon_scan();
    assert(z._scan == ScanState.idle && !z._stop_pending && seen.failed == 2);
}
