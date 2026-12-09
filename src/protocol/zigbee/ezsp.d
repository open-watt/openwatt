module protocol.zigbee.ezsp;

version (zigbee_ezsp):

import urt.log;
import urt.mem;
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


final class EzspBackend : ZigbeeBackend
{
nothrow @nogc:

    this(ZigbeeInterface iface, EZSPClient client)
    {
        super(iface);
        _client = client;
    }

    override void release()
    {
        free(this);
    }

    override inout(BaseObject) foundation() inout pure
        => _client.get;

    override CompletionStatus startup()
    {
        if (!_client.running)
            return CompletionStatus.continue_;

        if (!_hooked)
        {
            set_ezsp_callbacks(true);
            _client.subscribe(&ezsp_state_change);
            _hooked = true;
            coordinator_changed();
        }

        if (ZigbeeCoordinator coordinator = iface.coordinator)
        {
            if (coordinator.ready)
                return CompletionStatus.complete;
        }
        else
        {
            if (_client.stack_type == EZSPStackType.coordinator)
            {
                writeError("EZSP device must run router firmware be used as an interface");
                return CompletionStatus.error;
            }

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
        release_client();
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

    override void coordinator_changed()
    {
        if (_hooked)
            hook_coordinator(iface.coordinator);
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
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        foreach (ref unk; mod_zb.unknown_nodes)
        {
            if (unk.pan_id != pan_id || unk.id != sender)
                continue;
            if (!unk.request)
                mod_zb.note_work();
            else if (!unk.probing && unk.via is iface && !_client.lookup_pending(unk.request))
            {
                // A malformed reply can drain the EZSP queue without a callback.
                unk.request = 0;
                mod_zb.note_work();
            }
            return;
        }

        auto pending = ZigbeeProtocolModule.UnknownNode(iface, pan_id, sender);
        uint request = mod_zb.begin_request(pending, false);
        mod_zb.unknown_nodes.pushBack(pending);
        auto token = cast(void*)cast(size_t)request;
        if (!_client.send_command!EZSP_LookupEui64ByNodeId(&lookup_eui_response, sender, token))
            lookup_eui_response(token, EmberStatus.ERR_FATAL, EmberEUI64.init);
    }

    override ushort pan_id() const pure
        => iface.coordinator ? iface.coordinator.pan_id : 0;

    override ushort node_id() const pure
        => iface.coordinator ? iface.coordinator.node_id : 0xFFFE;

    override EUI64 eui() const pure
        => iface.coordinator ? iface.coordinator.eui : EUI64.broadcast;

    override ubyte channel() const pure
        => iface.coordinator ? iface.coordinator.channel : 0;

private:

    MonoTime _last_ping;
    ObjectRef!EZSPClient _client;
    ZigbeeCoordinator _coordinator; // holds the client's coordinator callbacks

    // the sender EUI64 the NCP announces ahead of the next incoming message
    EUI64 _sender_eui;

    bool _leave_sent;
    bool _hooked;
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
        iface.tx_complete(message_tag, status == EmberStatus.SUCCESS ? MessageState.complete : MessageState.delivery_failed);
    }

    void set_ezsp_callbacks(bool enable) nothrow
    {
        _sender_eui = EUI64();
        _client.set_message_handler(enable ? &ezsp_message : null);
        _client.set_callback_handler!EZSP_StackStatusHandler(enable ? &status_handler : null);
        _client.set_callback_handler!EZSP_MessageSentHandler(enable ? &message_sent_handler : null);
        _client.set_callback_handler!EZSP_MacPassthroughMessageHandler(enable ? &mac_passthrough_handler : null);
        _client.set_callback_handler!EZSP_CustomFrameHandler(enable ? &custom_frame_handler : null);
        _client.set_callback_handler!EZSP_CounterRolloverHandler(enable ? &counter_rollover_handler : null);
    }

    void hook_coordinator(ZigbeeCoordinator coordinator)
    {
        if (_coordinator is coordinator)
            return;
        if (_coordinator)
        {
            _coordinator.subscribe_client(_client, false);
            _client.cancel_requests_for(cast(void*)_coordinator);
        }
        _coordinator = coordinator;
        if (_coordinator)
            _coordinator.subscribe_client(_client, true);
    }

    // also runs on the client's offline signal, while the client can still be unhooked
    void release_client()
    {
        if (_hooked)
        {
            hook_coordinator(null);
            set_ezsp_callbacks(false);
            _client.unsubscribe(&ezsp_state_change);
            _hooked = false;
        }
        if (_client)
            _client.cancel_requests_for(cast(void*)this);
    }

    void ezsp_state_change(ActiveObject, StateSignal signal) nothrow
    {
        // an ASH reconnect resets the NCP, so the network never survives the client going down
        if (signal != StateSignal.offline)
            return;
        release_client();
        iface.restart_network();
    }

    void status_handler(EmberStatus status)
    {
        writeInfo("Zigbee: EZSP NETWORK STATUS CHANGE: ", status);

        if (status == EmberStatus.NETWORK_UP || status == EmberStatus.NETWORK_DOWN)
        {
            _sender_eui = EUI64();
            iface.set_network_up(status == EmberStatus.NETWORK_UP);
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
        ZigbeeCoordinator coordinator = iface.coordinator;
        if (!coordinator || coordinator.node_id == 0xFFFE || sender >= 0xFFF8)
            return;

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

        iface.receive(p, identity);
    }

    void lookup_eui_response(void* user_data, EmberStatus status, EmberEUI64 eui64)
    {
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        auto unk = mod_zb.pending_request(user_data);
        if (!unk)
            return;
        ZigbeeCoordinator coordinator = iface.coordinator;
        if (!coordinator || coordinator.node_id == 0xFFFE || unk.pan_id != coordinator.pan_id)
        {
            mod_zb.forget_pending(unk.pan_id, unk.id);
            return;
        }
        auto identity = EUI64(eui64[]);
        if (status == EmberStatus.SUCCESS && identity != EUI64() && !identity.is_zigbee_broadcast)
            mod_zb.complete_request(*unk, identity);
        else
        {
            unk.request = 0;
            mod_zb.note_work();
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
}

unittest
{
    import urt.endian;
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
    auto backend = alloc!EzspBackend(radio, client);
    radio.set_backend(backend);
    radio.attach_coordiantor(coord);
    backend.startup();
    scope(exit) backend.detach();
    coord.set_test_pan(pan);
    scope(exit) coord.set_test_pan(0xFFFF);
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
