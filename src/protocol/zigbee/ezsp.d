module protocol.zigbee.ezsp;

version (zigbee_ezsp):

import urt.log;
import urt.time;

import manager;
import manager.base;

import protocol.ezsp.client;
import protocol.zigbee;
import protocol.zigbee.aps;
import protocol.zigbee.coordinator;
import protocol.zigbee.iface;

import router.iface;
import router.iface.mac;
import router.iface.packet;
import router.iface.priority_queue;

//version = DebugZigbeeMessageFlow;

nothrow @nogc:


// The NCP runs NWK and APS; this side only moves APS payloads through EZSP.
final class EzspBackend : ZigbeeBackend
{
nothrow @nogc:

    this(ZigbeeInterface iface, EZSPClient client)
    {
        super(iface);
        _client = client;
    }

    override inout(BaseObject) foundation() inout pure
        => _client.get;

    override CompletionStatus startup()
    {
        if (!_client.running)
            return CompletionStatus.continue_;

        if (!_subscribed)
            set_ezsp_callbacks(true);

        ZigbeeCoordinator coordinator = iface.coordinator;
        if (coordinator)
        {
            if (coordinator.ready)
            {
                _client.subscribe(&ezsp_state_change);
                coordinator.subscribe_client(_client, true);
                _subscribed = true;
                return CompletionStatus.complete;
            }
        }
        else
        {
            if (_client.stack_type == EZSPStackType.coordinator)
            {
                writeError("EZSP device must run router firmware be used as an interface");
                return CompletionStatus.error;
            }

            _client.subscribe(&ezsp_state_change);
            _subscribed = true;

            writeError("Zigbee router mode is not implemented");
            return CompletionStatus.error;
        }
        return CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        // if the network is still up, leave before tearing down context
        if (_client && iface.network_up)
        {
            if (_client.running)
            {
                if (!_leave_sent)
                {
                    _client.send_command!EZSP_LeaveNetwork(null);
                    _leave_sent = true;
                }
                // wait for status_handler to confirm NETWORK_DOWN
                return CompletionStatus.continue_;
            }
            iface.set_network_up(false);
        }
        detach();
        return CompletionStatus.complete;
    }

    override void detach()
    {
        _leave_sent = false;
        _counter_pending = false;
        _last_ping = MonoTime();
        _sender_eui = EUI64();

        if (_client)
            set_ezsp_callbacks(false);

        if (_subscribed)
        {
            _client.unsubscribe(&ezsp_state_change);
            if (ZigbeeCoordinator coordinator = iface.coordinator)
                coordinator.subscribe_client(_client, false);
            _subscribed = false;
        }
    }

    override void update()
    {
        // Counter polling - 200ms when idle, 2s hard maximum
        MonoTime now = getTime();
        long ping_elapsed = (now - _last_ping).as!"msecs";
        if (ping_elapsed >= 2000 || (ping_elapsed >= 200 && iface.tx_idle))
        {
            _last_ping = now;
            if (!_counter_pending)
            {
                _counter_pending = _client.send_command!EZSP_ReadAndClearCounters(
                    &counter_response_handler, null, pcp_priority_map[PCP.bk], true);
            }
        }

        // TODO: should we poll EZSP_NetworkState? or expect the state change callback to inform us?
    }

    override ZigbeeResult send(ubyte tag, ref const APSFrame hdr, const(ubyte)[] data, ubyte priority)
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
            sent = _client.send_command!EZSP_SendBroadcast(&send_message_response, EmberNodeId(hdr.dst), aps, 0, tag, data, user_data, priority);
        else if (hdr.delivery_mode == APSDeliveryMode.group)
        {
            aps.groupId = hdr.dst;
            sent = _client.send_command!EZSP_SendMulticast(&send_message_response, aps, 0, 7, tag, data, user_data, priority);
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

            sent = _client.send_command!EZSP_SendUnicast(&send_message_response, EmberOutgoingMessageType.DIRECT, EmberNodeId(hdr.dst), aps, tag, data, user_data, priority);
        }
        if (!sent)
        {
            version (DebugZigbeeMessageFlow)
                writeDebugf("Zigbee: APS dispatch FAILED ({0,03}) - {1, 04x}:{2, 02x}->{3, 04x}:{4, 02x} [{5}:{6, 04x}]", tag, hdr.src, hdr.src_endpoint, hdr.dst, hdr.dst_endpoint, profile_name(hdr.profile_id), hdr.cluster_id);
            return ZigbeeResult.failed;
        }

        version (DebugZigbeeMessageFlow)
            writeDebugf("Zigbee: APS dispatch ({0,03}) - {1, 04x}:{2, 02x}->{3, 04x}:{4, 02x} [{5}:{6, 04x}] - [{7}]", tag, hdr.src, hdr.src_endpoint, hdr.dst, hdr.dst_endpoint, profile_name(hdr.profile_id), hdr.cluster_id, cast(void[])data);

        return ZigbeeResult.success;
    }

    override void resolve_sender(ushort pan_id, ushort sender)
    {
        _client.send_command!EZSP_LookupEui64ByNodeId(&lookup_eui_response, sender, cast(void*)(size_t(pan_id) << 16 | sender));
    }

    override void extend_timeout(EUI64 eui)
    {
        _client.send_command!EZSP_SetExtendedTimeout(null, eui.b, true);
    }

    override ushort pan_id() const pure
        => iface.coordinator ? iface.coordinator.pan_id : 0;

    override ushort node_id() const pure
        => iface.coordinator ? iface.coordinator.node_id : 0xFFFE;

    override EUI64 eui() const pure
        => iface.coordinator ? iface.coordinator.eui : EUI64.broadcast;

    override ubyte channel() const pure
        => iface.coordinator ? iface.coordinator.channel : 0;

    // the NCP answers its own node descriptor
    override ubyte mac_capabilities() const pure
        => 0;

private:

    ObjectRef!EZSPClient _client;

    // the sender EUI64 the NCP announces ahead of the next incoming message
    EUI64 _sender_eui;
    MonoTime _last_ping;

    bool _leave_sent;
    bool _subscribed;
    bool _counter_pending;

    void send_message_response(void* user_data, EmberStatus status, ubyte aps_sequence)
    {
        ubyte tag = cast(ubyte)(cast(size_t)user_data);

        if (status != EmberStatus.SUCCESS)
        {
            if (status == EmberStatus.NETWORK_DOWN)
                iface.set_network_up(false);

            version (DebugZigbeeMessageFlow)
                writeDebugf("Zigbee: APS send FAILED ({0,03}): EmberStatus {1, 02x}", tag, status);

            iface.tx_dropped();
            iface.tx_complete(tag, MessageState.failed);
            return;
        }

        // the packet counter is adjusted by counter_response_handler()
        iface.tx_accepted(tag, aps_sequence);
    }

    void message_sent_handler(EmberOutgoingMessageType type, ushort index_or_destination, EmberApsFrame aps_frame, ubyte message_tag, EmberStatus status, const(ubyte)[] message) nothrow
    {
        if (status != EmberStatus.SUCCESS)
            writeWarningf("Zigbee: APS delivery FAILED: {0} ({1,3}) - {2, 04x}:{3, 02x} [{4}:{5, 04x}]", status, message_tag, index_or_destination, aps_frame.destinationEndpoint, profile_name(aps_frame.profileId), aps_frame.clusterId);

        iface.tx_complete(message_tag, status == EmberStatus.SUCCESS ? MessageState.complete : MessageState.delivery_failed);
    }

    void set_ezsp_callbacks(bool enable) nothrow
    {
        _client.set_message_handler(enable ? &unhandled_message : null);
        _client.set_callback_handler!EZSP_StackStatusHandler(enable ? &status_handler : null);
        _client.set_callback_handler!EZSP_IncomingSenderEui64Handler(enable ? &incoming_message_sender : null);
        _client.set_callback_handler!EZSP_IncomingMessageHandler(enable ? &incoming_message_handler : null);
        _client.set_callback_handler!EZSP_MessageSentHandler(enable ? &message_sent_handler : null);
        _client.set_callback_handler!EZSP_MacPassthroughMessageHandler(enable ? &mac_passthrough_handler : null);
        _client.set_callback_handler!EZSP_CustomFrameHandler(enable ? &custom_frame_handler : null);
        _client.set_callback_handler!EZSP_CounterRolloverHandler(enable ? &counter_rollover_handler : null);
        _client.set_callback_handler!EZSP_IdConflictHandler(enable ? &id_conflict_handler : null);
        _client.set_callback_handler!EZSP_IncomingRouteErrorHandler(enable ? &incoming_route_error_handler : null);
        _client.set_callback_handler!EZSP_PollHandler(enable ? &poll_handler : null);
    }

    void ezsp_state_change(ActiveObject, StateSignal signal) nothrow
    {
        // an ASH reconnect resets the NCP, so the network never survives the client going down
        if (signal == StateSignal.offline || signal == StateSignal.destroyed)
            iface.restart();
    }

    void status_handler(EmberStatus status)
    {
        writeInfo("Zigbee: EZSP NETWORK STATUS CHANGE: ", status);

        if (status == EmberStatus.NETWORK_UP || status == EmberStatus.NETWORK_DOWN)
            iface.set_network_up(status == EmberStatus.NETWORK_UP);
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
        ZigbeeCoordinator coordinator = iface.coordinator;
        if (!coordinator || coordinator.node_id == 0xFFFE)
            return; // not joined to a network...

        StackPacket p;
        ref hdr = p.init!APSFrame(message);
        switch (type)
        {
            case EmberIncomingMessageType.UNICAST:
            case EmberIncomingMessageType.UNICAST_REPLY:
                // EZSP only provides unicast messages if they were destined for "me"
                hdr.dst = coordinator.node_id;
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
        hdr.pan_id = coordinator.pan_id;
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

        EUI64 sender_eui = _sender_eui;
        _sender_eui = EUI64();
        iface.receive(p, sender_eui);
    }

    void lookup_eui_response(void* user_data, EmberStatus status, EmberEUI64 eui64)
    {
        ushort sender = cast(ushort)(cast(size_t)user_data);
        // the network may have gone down, or come up as another, while the lookup was out
        ZigbeeCoordinator coordinator = iface.coordinator;
        if (!coordinator || coordinator.node_id == 0xFFFE || cast(ushort)(cast(size_t)user_data >> 16) != coordinator.pan_id)
            return;
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;

        if (status == EmberStatus.SUCCESS)
        {
            auto n = mod_zb.attach_node(EUI64(eui64[]), coordinator.pan_id, sender);
            n.seen();
            n.via = iface;
            mod_zb.note_awake(n);
        }
        else
            mod_zb.discover_node(iface, coordinator.pan_id, sender);
    }

    void id_conflict_handler(EmberNodeId id)
    {
        writeWarningf("Zigbee: NCP detected an address conflict for node {0,04x}; dropping its local mapping", id);
        get_module!ZigbeeProtocolModule.detach_node(pan_id, id);
    }

    void incoming_route_error_handler(EmberStatus status, EmberNodeId target)
    {
        // TODO: a route to or from the target failed; nothing acts on it yet
        version (DebugZigbeeMessageFlow)
            writeDebugf("Zigbee: incoming route error from target {0,04x} - status: {1}", target, status);
    }

    void poll_handler(EmberNodeId child_id, bool transmit_expected)
    {
        version (DebugZigbeeMessageFlow)
            writeDebugf("Zigbee: poll request from {0,04x} - transmit_expected: {1}", child_id, transmit_expected);

        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        NodeMap* n = mod_zb.find_node(pan_id, child_id);
        if (!n)
            return;
        // only a sleepy child polls; classify an unknown node from its behaviour rather than
        // waiting on a node descriptor exchange that needs this classification to succeed
        if (n.desc.type == NodeType.unknown)
        {
            n.desc.type = NodeType.sleepy_end_device;
            extend_timeout(n.eui);
        }
        mod_zb.note_awake(n);
    }

    void mac_passthrough_handler(EmberMacPassthroughType message_type, ubyte last_hop_lqi, int8s last_hop_rssi, const(ubyte)[] message) nothrow
    {
        writeWarningf("TODO: Zigbee MAC passthrough frame ignored: type={0}, length={1}", message_type, message.length);
    }

    void counter_response_handler(ushort[EmberCounterType.TYPE_COUNT] counters) nothrow
    {
        _counter_pending = false;

        // TODO: consider; should we count MAC_TX/RX_XXX or APS_DATA_TX/RX_XXX?
        ref status = iface.if_status;
        status.rx_packets += counters[EmberCounterType.MAC_RX_BROADCAST];
        status.tx_packets += counters[EmberCounterType.MAC_TX_BROADCAST];
        status.rx_packets += counters[EmberCounterType.MAC_RX_UNICAST];
        status.tx_packets += counters[EmberCounterType.MAC_TX_UNICAST_SUCCESS];
        status.tx_dropped += counters[EmberCounterType.MAC_TX_UNICAST_FAILED];

        // TODO: is there any other statistics we want to collect or log?
        //       useful debug information?
    }

    void counter_rollover_handler(EmberCounterType type) nothrow
    {
        ref status = iface.if_status;
        switch (type)
        {
            case EmberCounterType.MAC_RX_BROADCAST:
                status.rx_packets += 0x10000; break;
            case EmberCounterType.MAC_TX_BROADCAST:
                status.tx_packets += 0x10000; break;
            case EmberCounterType.MAC_RX_UNICAST:
                status.rx_packets += 0x10000; break;
            case EmberCounterType.MAC_TX_UNICAST_SUCCESS:
                status.tx_packets += 0x10000; break;
            case EmberCounterType.MAC_TX_UNICAST_FAILED:
                status.tx_dropped += 0x10000; break;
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
