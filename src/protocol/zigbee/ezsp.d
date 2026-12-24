module protocol.zigbee.ezsp;

version (zigbee_ezsp):

import urt.async;
import urt.crypto.random;
import urt.endian;
import urt.hash : fnv1_initial, fnv1a;
import urt.log;
import urt.mem;
import urt.time;

import manager;
import manager.base;

import protocol.ezsp;
import protocol.ezsp.client;
import protocol.ezsp.commands;
import protocol.zigbee;
import protocol.zigbee.aps;
import protocol.zigbee.client;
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
        if (!_client || !_client.running)
            return _init_promise ? CompletionStatus.error : CompletionStatus.continue_;

        if (!iface.coordinator)
        {
            if (_client.stack_type == EZSPStackType.coordinator)
            {
                writeError("EZSP device must run router firmware be used as an interface");
                return CompletionStatus.error;
            }
            writeError("Zigbee router mode is not implemented");
            return CompletionStatus.error;
        }

        // TODO: should we even attempt to support old firmware?
        //       major difference: only single pending message slot; must use `SendReply` when replying to a ZCL message.
        if (_client.protocol_version < 13)
            return CompletionStatus.error;

        if (!_init_promise)
        {
            if (_client.stack_type != EZSPStackType.coordinator)
            {
                // TODO: maybe we should have a sort of non-recoverable error, where it won't automatically try and restart?
                iface.log.error("EZSP client device is not running cordinator firmware. To use this device, flash with the proper coordinator firmware.");
                return CompletionStatus.error;
            }
            set_ezsp_callbacks(true);
            _client.subscribe(&ezsp_state_change);
            _hooked = true;
            _init_promise = async(&init);
            return CompletionStatus.continue_;
        }
        if (_init_promise.state == PromiseState.pending)
            return CompletionStatus.continue_;

        bool failed = _init_promise.state == PromiseState.failed || !_init_promise.result;
        free_promise(_init_promise);
        if (failed)
            return CompletionStatus.error;

        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        detach();
        return CompletionStatus.complete;
    }

    override void detach()
    {
        if (_init_promise)
        {
            if (!_init_promise.finished)
                _init_promise.abort();
            free_promise(_init_promise);
        }
        _counter_pending = false;
        _last_ping = MonoTime();
        release_client();
    }

    override bool form_network()
    {
        // drawn while the old network still stands, which it goes on doing if this fails
        if (_replace_network || !draw_keys())
            return false;
        _replace_network = true;
        iface.restart();
        return true;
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

        // the NCP forgets the key devices join with, and joining is always open
        if (_derived_keys && _joining_opened && now >= _join_key_due)
            give_join_key(_client);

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

    override void extend_timeout(EUI64 eui)
    {
        if (EZSPClient ezsp = _client)
            ezsp.send_command!EZSP_SetExtendedTimeout(null, eui.b, true);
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

    // the sender EUI64 the NCP announces ahead of the next incoming message
    EUI64 _sender_eui;

    Promise!bool* _init_promise;
    EUI64 _ncp_eui;
    uint _endpoint_digest;

    bool _hooked;
    bool _counter_pending;
    bool _joining_opened;
    bool _derived_keys;
    bool _replace_network;
    bool _keys_drawn;
    MonoTime _join_key_due;

    // for the next network: the secret that link keys derive from, then the network key
    ubyte[32] _new_keys;

    // what a device joins with, until it is given its own
    enum ubyte[16] _default_link_key = cast(ubyte[16])"ZigBeeAlliance09";
    enum EmberEUI64 _any_device = [ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF ];
    enum ushort _join_key_lifetime = 300; // seconds
    enum Duration _join_key_retry = 30.seconds; // outlasts the wait for a reply

    version (unittest)
        Duration _leave_timeout = 5.seconds;
    else
        enum Duration _leave_timeout = 5.seconds;

    bool init()
    {
        EZSPClient ezsp = _client;

        auto eui = ezsp.request!EZSP_GetEui64();
        if (!eui.ok)
            return false;
        _ncp_eui.b = eui.value;

        bool done = false;
        while (!done)
        {
            auto state = ezsp.request!EZSP_NetworkState();
            if (!state.ok)
                return false;

            EmberNetworkStatus network_status = state.value;
            switch (network_status) with(EmberNetworkStatus)
            {
                case JOINED_NETWORK:
                    ZigbeeCoordinator coordinator = iface.coordinator;
                    if (!coordinator)
                        return false;
                    if (_replace_network)
                        return leave_network(ezsp);
                    // the NCP keeps registered endpoints until it resets, and takes none while joined
                    if (endpoint_digest(coordinator) != _endpoint_digest)
                    {
                        iface.log.notice("local endpoints changed; resetting the NCP");
                        reset_ncp(ezsp);
                        return false;
                    }
                    iface.set_network_up(true);
                    return sync_network_state(ezsp);

                case NO_NETWORK:
                    return init_network(ezsp);

                case JOINED_NETWORK_NO_PARENT:
                    iface.log.error("Zigbee NCP is joined without a parent; restarting coordinator initialisation");
                    return false;

                case JOINING_NETWORK:
                case LEAVING_NETWORK:
                    iface.log.debug_("JOINING/LEAVING NETWORK");
                    if (sleep(1.seconds) == YieldResult.aborted)
                        return false;
                    break;

                default:
                    iface.log.error("invalid network state: ", cast(ubyte)network_status);
                    reset_ncp(ezsp);
                    return false;
            }
        }

        return true;
    }

    void reset_ncp(EZSPClient ezsp)
    {
        // unhooked first, so the reset cannot restart us from inside init
        release_client();
        ezsp.reboot_ncp();
    }

    bool init_network(EZSPClient ezsp)
    {
        _joining_opened = false;

        // TODO: do we want to know how many physical interfaces there are?
        //       we should probably have one interface for each one... and are they all coordinators, or some routers? what's the deal?
        //       what hardware even is this? we should get one to test...
//        EZSP_GetPhyInterfaceCount

//        ezsp.request!EZSP_SetManufacturerCode(0xFFFF); // "not specified"

        bool configured = set_configuration(ezsp, EzspConfigId.SUPPORTED_NETWORKS, 1)
                       && set_configuration(ezsp, EzspConfigId.STACK_PROFILE, 2)
                       && set_configuration(ezsp, EzspConfigId.SECURITY_LEVEL, 5)
                       && set_configuration(ezsp, EzspConfigId.TRUST_CENTER_ADDRESS_CACHE_SIZE, 2)

        // Enable MAC passthrough for beacons and join requests
        // TODO: do we want to handle APP_HANDLES_ZDO_ENDPOINT_REQUESTS and APP_HANDLES_ZDO_BINDING_REQUESTS ourself? add them here...
                       && set_configuration(ezsp, EzspConfigId.APPLICATION_ZDO_FLAGS, cast(EmberZdoConfigurationFlags)(EmberZdoConfigurationFlags.APP_HANDLES_UNSUPPORTED_ZDO_REQUESTS | EmberZdoConfigurationFlags.APP_RECEIVES_SUPPORTED_ZDO_REQUESTS))

        // TODO: do we need/want any of these?
        // Hold indirect messages long enough for a sleepy child's next poll.
                       && set_configuration(ezsp, EzspConfigId.INDIRECT_TRANSMISSION_TIMEOUT, 7680)
                       && set_configuration(ezsp, EzspConfigId.MAX_END_DEVICE_CHILDREN, 32) // >= 16
                       && set_configuration(ezsp, EzspConfigId.KEY_TABLE_SIZE, 8)
                       && set_configuration(ezsp, EzspConfigId.TRANSIENT_KEY_TIMEOUT_S, _join_key_lifetime)
                       && set_configuration(ezsp, EzspConfigId.ADDRESS_TABLE_SIZE, 16)
                       && set_configuration(ezsp, EzspConfigId.SOURCE_ROUTE_TABLE_SIZE, 32)
//                     && set_configuration(ezsp, EzspConfigId.APS_ACK_TIMEOUT, 0x2000)

                       && set_policy(ezsp, EzspPolicyId.TRUST_CENTER, cast(EzspDecisionId)(EzspDecisionBitmask.ALLOW_JOINS | EzspDecisionBitmask.ALLOW_UNSECURED_REJOINS))
//                     && set_policy(ezsp, EzspPolicyId.TC_KEY_REQUEST, EzspDecisionId.DENY_TC_KEY_REQUESTS)
                       && set_policy(ezsp, EzspPolicyId.TC_KEY_REQUEST, EzspDecisionId.ALLOW_TC_KEY_REQUESTS_AND_SEND_CURRENT_KEY)
                       && set_policy(ezsp, EzspPolicyId.APP_KEY_REQUEST, EzspDecisionId.DENY_APP_KEY_REQUESTS)
//                     && set_policy(ezsp, EzspPolicyId.APP_KEY_REQUEST, EzspDecisionId.ALLOW_APP_KEY_REQUESTS)
                       && set_policy(ezsp, EzspPolicyId.BINDING_MODIFICATION, EzspDecisionId.ALLOW_BINDING_MODIFICATION)
                       && set_policy(ezsp, EzspPolicyId.MESSAGE_CONTENTS_IN_CALLBACK, EzspDecisionId.MESSAGE_TAG_AND_CONTENTS_IN_CALLBACK)
                       && set_policy(ezsp, EzspPolicyId.POLL_HANDLER, EzspDecisionId.POLL_HANDLER_CALLBACK)
//                     && set_policy(ezsp, EzspPolicyId.UNICAST_REPLIES, EzspDecisionId.HOST_WILL_SUPPLY_REPLY)
                       && set_policy(ezsp, EzspPolicyId.UNICAST_REPLIES, EzspDecisionId.HOST_WILL_NOT_SUPPLY_REPLY);
        if (!configured)
            return false;

        // Set MAC passthrough flags for beacon requests
        ubyte flags = 0xF;
        auto passthrough = ezsp.request!EZSP_SetValue(EzspValueId.MAC_PASSTHROUGH_FLAGS, (&flags)[0..1]);//EzspValueId.MAC_PASSTHROUGH_FLAGS, EmberMacPassthroughType.EMBER_MAC_PASSTHROUGH_BEACON | EmberMacPassthroughType.EMBERMGMT | EmberMacPassthroughType.EMBER_MAC_PASSTHROUGH_MAC_COMMAND);
        if (!passthrough.ok)
            return false;
        if (passthrough.value != EzspStatus.SUCCESS)
            iface.log.warning("MAC_PASSTHROUGH_FLAGS failed: ", passthrough.value);

        // register local endpoints
        _endpoint_digest = 0;
        uint digest = fnv1_initial!uint;
        ubyte endpoint_id;
        while (true)
        {
            // the router can let the interface go at any yield
            ZigbeeCoordinator coordinator = iface.coordinator;
            if (!coordinator)
                return false;
            ZigbeeEndpoint endpoint = coordinator.next_endpoint(endpoint_id);
            if (!endpoint)
            {
                if (endpoint_digest(coordinator) == digest)
                    break;
                iface.log.notice("local endpoints changed while registering; resetting the NCP");
                reset_ncp(ezsp);
                return false;
            }
            endpoint_id = endpoint.endpoint;
            digest = fold_endpoint(digest, endpoint);
            auto ep = ezsp.request!EZSP_AddEndpoint(endpoint_id, endpoint.profile_id, endpoint.device, ubyte(0), endpoint.in_clusters[], endpoint.out_clusters[]);
            if (!ep.ok)
                return false;
            if (ep.value != EzspStatus.SUCCESS)
            {
                iface.log.error("AddEndpoint ", endpoint_id, " failed: ", ep.value);
                // only a reset clears the endpoints registered before it
                reset_ncp(ezsp);
                return false;
            }
        }
        _endpoint_digest = digest;

        // try and raise the network...
        auto init_result = ezsp.request!EZSP_NetworkInit(EmberNetworkInitStruct(bitmask: EmberNetworkInitBitmask.NO_OPTIONS));
        if (!init_result.ok)
            return false;

        EmberStatus status = init_result.value;
        if (status == EmberStatus.NOT_JOINED)
        {
            iface.log.info("network init failed: ", status);

            if (!_keys_drawn && !draw_keys())
                return false;

            // the preconfigured key is a secret of ours: the NCP derives each device's link key from it and the device's EUI
            // TODO: let the user supply or back up the keys
            EmberInitialSecurityState sec;
            sec.bitmask = cast(EmberInitialSecurityBitmask)(EmberInitialSecurityBitmask.HAVE_PRECONFIGURED_KEY |
                                                            EmberInitialSecurityBitmask.HAVE_NETWORK_KEY |
                                                            EmberInitialSecurityBitmask.REQUIRE_ENCRYPTED_KEY |
                                                            EmberInitialSecurityBitmask.TRUST_CENTER_USES_HASHED_LINK_KEY);
            sec.preconfiguredKey.contents = _new_keys[0 .. 16];
            sec.networkKey.contents = _new_keys[16 .. 32];
            sec.networkKeySequenceNumber = 0;

            auto sec_status = ezsp.request!EZSP_SetInitialSecurityState(sec);
            if (!sec_status.ok)
                return false;
            if (sec_status.value != EmberStatus.SUCCESS)
            {
                iface.log.error("SetInitialSecurityState failed: ", sec_status.value);
                return false;
            }

            // we should form a network here...
            import urt.rand;
            uint[2] id = [ rand(), rand() ];
            while (id[1] == 0xFFFFFFFF)
                id[1] = rand();
            ref ubyte[8] id_b = *cast(ubyte[8]*)&id;

            EmberNetworkParameters params;
            params.extendedPanId = id_b;
            params.panId = id_b[6..8].bigEndianToNative!ushort;
            params.radioTxPower = 20;
            params.radioChannel = 15; //_channel; TODO: if _channel == 0xFF, do an energy scan...
            params.joinMethod = EmberJoinMethod.USE_MAC_ASSOCIATION;
            params.nwkManagerId = 0x0000;
            params.nwkUpdateId = 0x00;
            params.channels = 1 << params.radioChannel;

            iface.log.infof("form network - pan-id={0} ({1, 04x}) channel={2}...", EUI64(params.extendedPanId), params.panId, params.radioChannel);
            auto formed = ezsp.request!EZSP_FormNetwork(params);
            if (!formed.ok)
                return false;
            if (formed.value != EmberStatus.SUCCESS)
            {
                iface.log.error("form network FAILED: ", formed.value);
                return false;
            }
            _replace_network = false;
            _keys_drawn = false;
            _new_keys[] = 0;
        }

        while (!iface.network_up)
        {
            if (sleep(100.msecs) == YieldResult.aborted)
                return false;
        }

        // the NCP leaves only a network it has resumed
        if (_replace_network)
            return leave_network(ezsp);
        return sync_network_state(ezsp);
    }

    void give_join_key(EZSPClient ezsp)
    {
        _join_key_due = getTime() + _join_key_retry;
        ezsp.send_command!EZSP_ImportTransientKey(&join_key_imported, _any_device, sl_zb_sec_man_key(_default_link_key), sl_zigbee_sec_man_flags.NONE);
    }

    bool draw_keys()
    {
        _keys_drawn = crypto_random_bytes(_new_keys[]).succeeded;
        if (!_keys_drawn)
            iface.log.error("no cryptographic random source for the network and link keys");
        return _keys_drawn;
    }

    // always fails the bring-up: the next one finds an NCP with no network, and forms one.
    // Leaving is tried once, so if the NCP will not, the next one resumes the old network.
    bool leave_network(EZSPClient ezsp)
    {
        _replace_network = false;
        iface.log.notice("leaving the network to form a new one");
        auto left = ezsp.request!EZSP_LeaveNetwork();
        if (!left.ok || left.value != EmberStatus.SUCCESS)
        {
            iface.log.error("the NCP did not leave its network, so no new one is formed: ", left.ok ? left.value : EmberStatus.ERR_FATAL);
            return false;
        }
        auto cleared = ezsp.request!EZSP_ClearKeyTable();
        if (!cleared.ok)
            return false;
        if (cleared.value != EmberStatus.SUCCESS)
            iface.log.warning("ClearKeyTable failed: ", cleared.value);
        MonoTime deadline = getTime() + _leave_timeout;
        while (true)
        {
            auto state = ezsp.request!EZSP_NetworkState();
            if (!state.ok)
                return false;
            if (state.value == EmberNetworkStatus.NO_NETWORK)
                break;
            if (getTime() >= deadline)
            {
                iface.log.error("the NCP has not finished leaving its network; resetting it");
                break;
            }
            if (sleep(100.msecs) == YieldResult.aborted)
                return false;
        }
        reset_ncp(ezsp);
        return false;
    }

    static uint endpoint_digest(ZigbeeCoordinator coordinator)
    {
        uint digest = fnv1_initial!uint;
        ZigbeeEndpoint endpoint = coordinator.next_endpoint(0);
        for (; endpoint; endpoint = coordinator.next_endpoint(endpoint.endpoint))
            digest = fold_endpoint(digest, endpoint);
        return digest;
    }

    static uint fold_endpoint(uint digest, ZigbeeEndpoint endpoint)
    {
        ushort[5] head = [ endpoint.endpoint, endpoint.profile_id, endpoint.device, cast(ushort)endpoint.in_clusters.length, cast(ushort)endpoint.out_clusters.length ];
        digest = fnv1a(cast(const ubyte[])head[], digest);
        digest = fnv1a(cast(const ubyte[])endpoint.in_clusters, digest);
        return fnv1a(cast(const ubyte[])endpoint.out_clusters, digest);
    }

    bool sync_network_state(EZSPClient ezsp)
    {
        auto reply = ezsp.request!EZSP_GetNetworkParameters();
        if (!reply.ok)
            return false;
        if (reply.value.status != EmberStatus.SUCCESS)
        {
            iface.log.error("GetNetworkParameters failed: ", reply.value.status);
            return false;
        }
        ref nwk_params = reply.value;

        auto node_id = ezsp.request!EZSP_GetNodeId();
        if (!node_id.ok)
            return false;

        if (node_id.value != nwk_params.parameters.nwkManagerId || node_id.value != 0x0000)
        {
            iface.log.errorf("Zigbee NCP reported invalid coordinator node IDs: local={0,04x}, manager={1,04x}", node_id.value, nwk_params.parameters.nwkManagerId);
            return false;
        }

        ZigbeeCoordinator coordinator = iface.coordinator;
        if (!coordinator || !coordinator.network_formed(_ncp_eui, node_id.value, EUI64(nwk_params.parameters.extendedPanId), nwk_params.parameters.panId,
                                        nwk_params.parameters.radioChannel, nwk_params.parameters.radioTxPower))
            return false;
        ushort pan_id = nwk_params.parameters.panId;
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        NodeMap* nm;

        // TODO: are we supposed to permit joining for a little while after network-up?
        //       is this for all the clients to re-sync, or will they all join anyway?
        //       if this is for new clients to join, then we don't need to do this here...
        if (!_joining_opened)
        {
            auto security = ezsp.request!EZSP_GetCurrentSecurityState();
            if (!security.ok)
                return false;
            enum derived = EmberCurrentSecurityBitmask.TRUST_CENTER_USES_HASHED_LINK_KEY;
            _derived_keys = security.value.status == EmberStatus.SUCCESS && (security.value.state.bitmask & derived) == derived;
            if (_derived_keys)
                give_join_key(ezsp);
            else
                iface.log.warning("this network gives every device the same link key; '/protocol/zigbee/form' replaces it with one that does not");

            auto permit = ezsp.request!EZSP_PermitJoining(0xFF);
            if (!permit.ok)
                return false;
            _joining_opened = permit.value == EmberStatus.SUCCESS;
            if (!_joining_opened)
                iface.log.warning("PermitJoining failed - ", permit.value);
        }

        // pre-populate the node table as best we can...
        auto conf = ezsp.request!EZSP_GetConfigurationValue(EzspConfigId.MAX_END_DEVICE_CHILDREN);
        if (!conf.ok)
            return false;
        if (conf.value.status != EzspStatus.SUCCESS)
            iface.log.warning("GetConfigurationValue failed - ", conf.value.status);
        else
        {
            foreach (ubyte i; 0 .. cast(ubyte)conf.value.value)
            {
                auto child = ezsp.request!EZSP_GetChildData(i);
                if (!child.ok)
                    return false;
                if (child.value.status == EmberStatus.SUCCESS)
                {
                    if (child.value.childData.id == 0xFFFF)
                        continue;
                    nm = mod_zb.attach_node(EUI64(child.value.childData.eui64), pan_id, child.value.childData.id);
//                    nm.parent_id = _node_id; // TODO: is the coordinator the parent, or it's preferred router?
                    nm.desc.type = cast(NodeType)child.value.childData.type;
                    nm.via = iface;
                }
            }
        }

        conf = ezsp.request!EZSP_GetConfigurationValue(EzspConfigId.ADDRESS_TABLE_SIZE);
        if (!conf.ok)
            return false;
        if (conf.value.status != EzspStatus.SUCCESS)
            iface.log.warning("GetConfigurationValue failed - ", conf.value.status);
        else
        {
            foreach (ubyte i; 0 .. cast(ubyte)conf.value.value)
            {
                auto node = ezsp.request!EZSP_GetAddressTableRemoteNodeId(i);
                if (!node.ok)
                    return false;
                if (node.value == 0xFFFF)
                    continue;
                auto eui = ezsp.request!EZSP_GetAddressTableRemoteEui64(i);
                if (!eui.ok)
                    return false;
                nm = mod_zb.attach_node(EUI64(eui.value), pan_id, node.value);
                nm.via = iface;
//                nm.parent_id = _node_id; // TODO: is the coordinator the parent, or it's preferred router?
            }
        }

        // This NCP-local state must be restored synchronously after reset.
        foreach (ref n; mod_zb.nodes_by_eui)
        {
            if (!n.value.available || n.value.pan_id != pan_id || n.value.desc.type != NodeType.sleepy_end_device)
                continue;
            if (!ezsp.request!EZSP_SetExtendedTimeout(n.value.eui.b, true).ok)
                return false;
        }

        return true;
    }

    bool set_configuration(EZSPClient ezsp, EzspConfigId id, ushort value)
    {
        auto r = ezsp.request!EZSP_SetConfigurationValue(id, value);
        if (!r.ok)
            return false;
        if (r.value != EzspStatus.SUCCESS)
            iface.log.warning("SetConfigurationValue(", id, ", ", value, ") failed: ", r.value);
        return true;
    }

    bool set_policy(EZSPClient ezsp, EzspPolicyId id, EzspDecisionId decision)
    {
        auto r = ezsp.request!EZSP_SetPolicy(id, decision);
        if (!r.ok)
            return false;
        if (r.value != EzspStatus.SUCCESS)
            iface.log.warning("SetPolicy(", id, ", ", decision, ") failed: ", r.value);
        return true;
    }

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
        _client.set_callback_handler!EZSP_IdConflictHandler(enable ? &id_conflict_handler : null);
        _client.set_callback_handler!EZSP_IncomingRouteErrorHandler(enable ? &incoming_route_error_handler : null);
        _client.set_callback_handler!EZSP_PollHandler(enable ? &poll_handler : null);
        _client.set_callback_handler!EZSP_TrustCenterJoinHandler(enable ? &join_handler : null);
        _client.set_callback_handler!EZSP_ChildJoinHandler(enable ? &child_join : null);
        _client.set_callback_handler!EZSP_ZigbeeKeyEstablishmentHandler(enable ? &key_establishment : null);
        _client.set_callback_handler!EZSP_RemoteSetBindingHandler(enable ? &remote_set_binding : null);
        _client.set_callback_handler!EZSP_RemoteDeleteBindingHandler(enable ? &remote_delete_binding : null);
    }

    // also runs on the client's offline signal, while the client can still be unhooked
    void release_client()
    {
        if (_hooked)
        {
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
        iface.restart();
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
        if (!coordinator || !iface.running || sender >= 0xFFF8)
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
        if (!coordinator || !iface.running || unk.pan_id != coordinator.pan_id)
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

    void id_conflict_handler(EmberNodeId id)
    {
        if (!iface.running)
            return;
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

        if (!iface.running)
            return;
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

    void join_handler(EmberNodeId new_node_id, EmberEUI64 new_node_eui64, EmberDeviceUpdate status, EmberJoinDecision policy_decision, EmberNodeId parent_of_new_node_id)
    {
        ZigbeeCoordinator coordinator = iface.coordinator;
        if (!coordinator || !coordinator.running)
            return; // we are not handling events yet

        auto eui = EUI64(new_node_eui64);

        if (policy_decision == EmberJoinDecision.DENY_JOIN)
        {
            iface.log.noticef("join denied - {0, 04x} {1}", new_node_id, eui);
            return;
        }
        if (status == EmberDeviceUpdate.DEVICE_LEFT)
        {
            iface.log.debugf("TC left - {0, 04x} {1}", new_node_id, eui);
            coordinator.device_left(new_node_id, eui);
            return;
        }

        NodeMap* n = coordinator.device_joined(new_node_id, eui, parent_of_new_node_id);

        iface.log.debugf("TC join - {0,04x} [{1}] (parent: {2,04x}) {3}", new_node_id, eui, parent_of_new_node_id, status);

        if (status == EmberDeviceUpdate.STANDARD_SECURITY_UNSECURED_JOIN)
            _client.send_command!EZSP_UnicastCurrentNetworkKey(&unicast_network_key_result, new_node_id, new_node_eui64, parent_of_new_node_id);

        // TODO: should probably only do this if `parent_of_new_node_id == _node_id`, because if we're not the parent; not our child?
        if (n.desc.type == NodeType.unknown)
            _client.send_command!EZSP_Id(&get_child_index, new_node_id);

        coordinator.request_node_desc(*n);
    }

    void unicast_network_key_result(EmberStatus status)
    {
        if (status != EmberStatus.SUCCESS)
            iface.log.warning("UnicastCurrentNetworkKey FAILED");
    }

    void get_child_index(ubyte childIndex)
    {
        if (childIndex == 0xFF)
        {
            iface.log.debugf("not my child...");
            return;
        }
        _client.send_command!EZSP_GetChildData(&get_child_data, childIndex);
    }

    void get_child_data(EmberStatus status, EmberChildData childData)
    {
        ZigbeeCoordinator coordinator = iface.coordinator;
        if (status != EmberStatus.SUCCESS || !coordinator)
            return;
        iface.log.debugf("child {0, 04x} [{1}] {2}", childData.id, EUI64(childData.eui64), childData.type);
        coordinator.child_changed(childData.id, EUI64(childData.eui64), cast(NodeType)childData.type, true);

        // TODO: do we want to record phy/power/timeout/remaining?
    }

    void child_join(ubyte index, bool joining, EmberNodeId child_id, EmberEUI64 child_eui64, EmberNodeType child_type)
    {
        ZigbeeCoordinator coordinator = iface.coordinator;
        if (!coordinator)
            return;

        auto eui = EUI64(child_eui64);
        iface.log.debugf("child {0} - {1, 04x} [{2}] {3}", joining ? "join" : "left", child_id, eui, child_type);
        coordinator.child_changed(child_id, eui, cast(NodeType)child_type, joining);
    }

    void key_establishment(EmberEUI64 partner, EmberKeyStatus status)
    {
        const eui = EUI64(partner[]);
        iface.log.debugf("key establishment - partner: {0}, status: {1}", eui, status);
    }

    void remote_set_binding(EmberBindingTableEntry entry, ubyte index, EmberStatus policy_decision)
    {
        iface.log.warningf("TODO: Zigbee remote binding change was not applied: index={0}, policy={1}", index, policy_decision);
    }

    void remote_delete_binding(ubyte index, EmberStatus policy_decision)
    {
        iface.log.warningf("TODO: Zigbee remote binding deletion was not applied: index={0}, policy={1}", index, policy_decision);
    }

    void mac_passthrough_handler(EmberMacPassthroughType message_type, ubyte last_hop_lqi, int8s last_hop_rssi, const(ubyte)[] message) nothrow
    {
        writeWarningf("TODO: Zigbee MAC passthrough frame ignored: type={0}, length={1}", message_type, message.length);
    }

    void join_key_imported(sl_status status) nothrow
    {
        if (status == sl_status.OK)
            _join_key_due = getTime() + seconds(_join_key_lifetime / 2);
        else
            iface.log.warning("ImportTransientKey failed, so no new device can join until it is tried again: ", status);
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
    coord.set_test_pan(pan);
    scope(exit) coord.set_test_pan(0xFFFF);
    radio.router(coord);
    auto backend = alloc!EzspBackend(radio, client);
    radio.set_backend(backend);
    radio.set_test_running(true);
    scope(exit) radio.set_test_running(false);
    backend.set_ezsp_callbacks(true);
    scope(exit) backend.set_ezsp_callbacks(false);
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

// the client is replaced, then lost, while the network is still coming up
unittest
{
    import urt.mem : alloc, free;

    auto clients = Collection!EZSPClient();
    auto first = clients.create("startup-first", ObjectFlags.disabled);
    scope(exit) free(first);
    scope(exit) clients.remove(first);
    auto second = clients.create("startup-second", ObjectFlags.disabled);
    scope(exit) free(second);
    scope(exit) clients.remove(second);
    first.hold_commands_for_test(true);
    scope(exit) first.hold_commands_for_test(false);
    second.hold_commands_for_test(true);
    scope(exit) second.hold_commands_for_test(false);
    auto radio = alloc!ZigbeeInterface(CID(2));
    scope(exit) free(radio);
    auto coord = alloc!ZigbeeCoordinator(CID(3));
    scope(exit) free(coord);
    enum ushort pan = 0x1234;
    coord.set_test_pan(pan);
    scope(exit) coord.set_test_pan(0xFFFF);
    radio.router(coord);
    scope(exit) radio.router(null);

    auto zb = get_module!ZigbeeProtocolModule;
    auto eui = EUI64(2, 1, 2, 3, 4, 5, 6, 9);

    bool reaches_coordinator(EZSPClient client)
    {
        ubyte[13] child;
        child[1] = 1;
        child[2..4] = ushort(42).nativeToLittleEndian;
        child[4..12] = eui.b[];
        child[12] = EmberNodeType.SLEEPY_END_DEVICE;
        client.inject_callback_for_test(EZSP_ChildJoinHandler.Command, child[]);
        bool reached = zb.find_node(eui) !is null;
        zb.remove_node(eui);
        return reached;
    }

    auto backend = alloc!EzspBackend(radio, first);
    radio.set_backend(backend);
    assert(!reaches_coordinator(first));
    assert(backend.startup() == CompletionStatus.continue_);
    assert(reaches_coordinator(first));
    backend.resolve_sender(pan, 42);
    scope(exit) zb.forget_pending(pan, 42);
    assert(first.queued_count >= 2);

    backend = alloc!EzspBackend(radio, second);
    radio.set_backend(backend);
    assert(first.queued_count == 0 && !reaches_coordinator(first));
    assert(backend.startup() == CompletionStatus.continue_);
    assert(!reaches_coordinator(first) && reaches_coordinator(second));

    second.restart();
    assert(second.queued_count == 0 && !reaches_coordinator(second));
    backend.detach();
}

// bring-up against a scripted NCP: endpoints change under registration, and a resync leaves joining alone
unittest
{
    import urt.async : async, async_update, free_promise;
    import urt.mem : alloc, free;

    auto clients = Collection!EZSPClient();
    auto client = clients.create("bringup", ObjectFlags.disabled);
    scope(exit) free(client);
    scope(exit) clients.remove(client);
    client.hold_commands_for_test(true);
    scope(exit) client.hold_commands_for_test(false);
    auto radios = Collection!ZigbeeInterface();
    auto radio = radios.create("bringup-radio", ObjectFlags.disabled);
    scope(exit) free(radio);
    scope(exit) radios.remove(radio);
    auto coord = alloc!ZigbeeCoordinator(CID(3));
    scope(exit) free(coord);
    assert(coord.iface(radio).succeeded);
    scope(exit) coord.set_test_pan(0xFFFF);
    radio.router(coord);
    scope(exit) radio.router(null);
    auto backend = alloc!EzspBackend(radio, client);
    radio.set_backend(backend);

    auto eui = EUI64(2, 1, 2, 3, 4, 5, 6, 10);
    scope(exit) get_module!ZigbeeProtocolModule.remove_node(eui);

    auto endpoints = Collection!ZigbeeEndpoint();
    ZigbeeEndpoint[4] eps;
    scope(exit)
    {
        foreach (ep; eps)
        {
            if (!ep)
                continue;
            endpoints.remove(ep);
            free(ep);
        }
    }
    void add(ubyte id)
    {
        static immutable string[4] names = [ "bringup-0", "bringup-1", "bringup-2", "bringup-3" ];
        eps[id] = endpoints.create(names[id], ObjectFlags.disabled);
        eps[id].endpoint = id;
        eps[id].node = coord;
    }

    ubyte[8] registered;
    size_t num_registered, permits, imports, leaves, clears, forms;
    bool joined, remove_on_register, refuse_leave, stall_leave;
    bool stored = true;
    ushort security_bitmask;
    ubyte[34] formed_with;
    ubyte[24] imported;

    bool bring_up()
    {
        num_registered = permits = imports = leaves = clears = forms = 0;
        auto promise = async(&backend.init);
        foreach (step; 0 .. 200)
        {
            if (!client.queued_count)
                break;
            ubyte[22] reply;
            size_t length = 1;
            switch (client.first_queued_command)
            {
                case EZSP_GetEui64.Command:
                    reply[0 .. 8] = eui.b[];
                    length = 8;
                    break;
                case EZSP_NetworkState.Command:
                    reply[0] = joined ? EmberNetworkStatus.JOINED_NETWORK : EmberNetworkStatus.NO_NETWORK;
                    break;
                case EZSP_AddEndpoint.Command:
                    registered[num_registered++] = client.first_queued_data[0];
                    if (remove_on_register)
                    {
                        remove_on_register = false;
                        endpoints.remove(eps[2]);
                        free(eps[2]);
                        eps[2] = null;
                    }
                    break;
                case EZSP_NetworkInit.Command:
                    if (!stored)
                    {
                        reply[0] = EmberStatus.NOT_JOINED;
                        break;
                    }
                    joined = true;
                    radio.set_network_up(true);
                    break;
                case EZSP_SetInitialSecurityState.Command:
                    formed_with[] = client.first_queued_data[0 .. 34];
                    security_bitmask = 0x0084;
                    break;
                case EZSP_FormNetwork.Command:
                    ++forms;
                    joined = stored = true;
                    radio.set_network_up(true);
                    break;
                case EZSP_LeaveNetwork.Command:
                    ++leaves;
                    if (refuse_leave)
                    {
                        reply[0] = EmberStatus.INVALID_CALL;
                        break;
                    }
                    if (stall_leave)
                        break;
                    joined = stored = false;
                    radio.set_network_up(false);
                    break;
                case EZSP_ClearKeyTable.Command:
                    ++clears;
                    break;
                case EZSP_ImportTransientKey.Command:
                    ++imports;
                    imported[] = client.first_queued_data[0 .. 24];
                    length = 4;
                    break;
                case EZSP_PermitJoining.Command:
                    ++permits;
                    break;
                case EZSP_GetNetworkParameters.Command:
                    reply[2 .. 10] = 7;
                    reply[10 .. 12] = ushort(0x4321).nativeToLittleEndian;
                    length = 22;
                    break;
                case EZSP_GetCurrentSecurityState.Command:
                    reply[1 .. 3] = security_bitmask.nativeToLittleEndian;
                    length = 11;
                    break;
                case EZSP_GetConfigurationValue.Command:
                    length = 3;
                    break;
                case EZSP_GetNodeId.Command:
                    length = 2;
                    break;
                default:
                    break;
            }
            client.answer_for_test(reply[0 .. length]);
            async_update();
        }
        assert(promise.finished);
        bool ok = promise.result;
        free_promise(promise);
        return ok;
    }

    // a destroyed endpoint ahead of live ones hides none of them
    add(1);
    add(3);
    add(2);
    endpoints.remove(eps[1]);
    assert(bring_up());
    assert(registered[0 .. num_registered] == [ ubyte(2), ubyte(3) ] && permits == 1);
    free(eps[1]);
    eps[1] = null;

    // the NCP is still joined: nothing is registered again, and joining stays as it was
    assert(bring_up());
    assert(num_registered == 0 && permits == 0);

    // a changed list resets the NCP
    eps[3].device = 5;
    assert(!bring_up() && !client.running);

    // and so does one that changes while it is being registered
    client.hold_commands_for_test(true);
    joined = false;
    radio.set_network_up(false);
    remove_on_register = true;
    assert(!bring_up() && !client.running);
    assert(registered[0 .. num_registered] == [ ubyte(2), ubyte(3) ] && !joined);

    client.hold_commands_for_test(true);
    assert(bring_up());
    assert(registered[0 .. num_registered] == [ ubyte(3) ] && permits == 1);

    // a second definition of an id is refused, and the endpoint keeps the id it had
    eps[0] = endpoints.create("bringup-0", ObjectFlags.disabled);
    assert(!eps[0].endpoint(ubyte(3)));
    assert(eps[0].node(coord) && !eps[0].node);
    assert(!eps[0].endpoint(ubyte(4)) && !eps[0].node(coord));
    assert(eps[0].endpoint(ubyte(3)) && eps[0].endpoint == 4);
    assert(coord.next_endpoint(0) is eps[3] && coord.next_endpoint(3) is eps[0]);
    assert(!bring_up() && !client.running);
    client.hold_commands_for_test(true);
    joined = false;
    radio.set_network_up(false);
    assert(bring_up());
    assert(registered[0 .. num_registered] == [ ubyte(3), ubyte(4) ]);
    assert(permits == 1 && imports == 0);

    // asked for a new network, the NCP leaves the one it is on, or the one it resumes, before it forms another
    foreach (resumed; 0 .. 2)
    {
        assert(backend.form_network() && !backend.form_network());
        if (resumed)
        {
            joined = false;
            radio.set_network_up(false);
        }
        client.hold_commands_for_test(true);
        assert(!bring_up() && !client.running);
        assert(leaves == 1 && clears == 1 && forms == 0 && !stored);

        client.hold_commands_for_test(true);
        assert(bring_up());
        assert(leaves == 0 && forms == 1 && permits == 1 && imports == 1);
    }

    // an NCP that will not leave, or never finishes, is asked once and stays on its network
    foreach (stall; 0 .. 2)
    {
        refuse_leave = !stall;
        stall_leave = stall != 0;
        backend._leave_timeout = Duration();
        assert(backend.form_network());
        client.hold_commands_for_test(true);
        assert(!bring_up() && leaves == 1 && clears == stall && client.running == !stall);
        client.hold_commands_for_test(true);
        assert(bring_up() && leaves == 0 && forms == 0);
    }

    // each device's link key is derived from a secret, and the default key only lets it in
    static immutable ubyte[8] anyone = 0xFF;
    assert(formed_with[0 .. 2] == ushort(0x0B84).nativeToLittleEndian);
    assert(formed_with[2 .. 18] != EzspBackend._default_link_key && formed_with[2 .. 18] != formed_with[18 .. 34]);
    assert(imported[0 .. 8] == anyone && imported[8 .. 24] == EzspBackend._default_link_key);

    // the NCP forgets the default key, so it is given again while joining is open
    backend._last_ping = getTime();
    backend.update();
    assert(client.queued_count == 0);
    void refresh_due()
    {
        backend._last_ping = getTime();
        backend._join_key_due = getTime();
        backend.update();
    }
    refresh_due();
    assert(client.queued_count == 1 && client.first_queued_command == EZSP_ImportTransientKey.Command);
    backend.update();
    assert(client.queued_count == 1);

    // refused by the NCP, dropped by the client or never queued, it is tried again before the key expires
    ubyte[4] result = [ sl_status.FAIL, 0, 0, 0 ];
    client.answer_for_test(result[]);
    assert(backend._join_key_due - getTime() <= EzspBackend._join_key_retry);
    refresh_due();
    client.cancel_request(null);
    assert(client.queued_count == 0 && backend._join_key_due - getTime() <= EzspBackend._join_key_retry);
    client.hold_commands_for_test(false);
    refresh_due();
    assert(client.queued_count == 0 && backend._join_key_due - getTime() <= EzspBackend._join_key_retry);
    client.hold_commands_for_test(true);
    refresh_due();
    result[] = 0;
    client.answer_for_test(result[]);
    assert(backend._join_key_due - getTime() > EzspBackend._join_key_retry);
    backend.detach();
}
