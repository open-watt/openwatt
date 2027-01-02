module protocol.zigbee.coordinator;

version (zigbee):

import urt.async;
import urt.crypto.random : crypto_random_bytes;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.result : StringResult;
import urt.string;
import urt.time;

import manager;
import manager.collection;

import router.iface;
import router.iface.packet;
import protocol.zigbee.iface;

import protocol.ezsp;
import protocol.ezsp.client;
import protocol.ezsp.commands;
import protocol.zigbee;
import protocol.zigbee.aps;
import protocol.zigbee.client;
import protocol.zigbee.router;
import protocol.zigbee.zdo;

nothrow @nogc:


final class ZigbeeCoordinator : ZigbeeRouter
{
    alias Properties = AliasSeq!(Prop!("channel", channel));
nothrow @nogc:

    ~this() {}

    enum type_name = "zb-coordinator";
    enum path = "/protocol/zigbee/coordinator";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ZigbeeCoordinator, id, flags);
    }

    // Properties...

    alias iface = typeof(super).iface; // merge the overload set
    final override StringResult iface(BaseInterface value)
    {
        if (!value)
            return StringResult("interface cannot be null");
        ZigbeeInterface zi = dyn_cast!ZigbeeInterface(value);
        if (!zi)
            return StringResult("must be a zigbee interface");
        if (_interface)
        {
            if (_interface is value)
                return StringResult.success;
            _interface.unsubscribe(&state_change);
            _interface.unsubscribe(&incoming_packet);
            zigbee_iface.attach_coordiantor(null);
            if (auto ezsp = get_ezsp())
                subscribe_client(ezsp, false);
        }
        if (zi.is_coordinator)
            return StringResult("interface is already a coordinator");
        _interface = zi;
        _interface.subscribe(&state_change);
        _interface.subscribe(&incoming_packet, PacketFilter(type: PacketType.zigbee_aps));
        zigbee_iface.attach_coordiantor(this);
        if (auto ezsp = get_ezsp())
            subscribe_client(ezsp, true);
        mark_set!(typeof(this), "interface")();
        return StringResult.success;
    }

    final ubyte channel() inout pure
        => _network_params.radio_channel ? _network_params.radio_channel : _channel;
    final StringResult channel(uint value)
    {
        if (value == 0)
            return StringResult("868 MHz not supported");
        if (value <= 10)
            return StringResult("915 MHz channels not supported");
        if (value > 26)
            return StringResult("invalid channel");
        _channel = cast(ubyte)value;
        mark_set!(typeof(this), "channel")();
        return StringResult.success;
    }
    final StringResult channel(const(char)[] value)
    {
        if (value[] == "auto")
            _channel = 0xFF;
        else
            return StringResult("invalid channel specification");
        mark_set!(typeof(this), "channel")();
        return StringResult.success;
    }

    final override bool is_coordinator() const pure
        => true;

    final bool ready() const pure
        => _ready;

    // API...

    void reboot()
    {
        // reboot the NCP
        if (auto ezsp = get_ezsp())
        {
            ezsp.reboot_ncp();
            _interface.restart(); // TODO: is rebooting another component good policy?
        }
        restart();
    }

    void destroy_network()
    {
        if (_destroying)
            return;

        if (_init_promise)
        {
            _init_promise.abort();
            free_promise(_init_promise);
        }
        _destroying = true;
        _init_promise = async(&do_destroy_network);
    }

    override bool validate() const
        => super.validate();

    override CompletionStatus startup()
    {
        auto zb = zigbee_iface();
        if (!zb || !zb.is_coordinator)
        {
            CompletionStatus s = super.startup();
            if (s != CompletionStatus.complete)
                return s;
        }
        else
        {
            auto ezsp = get_ezsp();
            assert(ezsp, "What happened here? I'm not sure what flow could lead to this case...");

            if (!ezsp.running)
            {
                if (_init_promise)
                {
                    // the client went down during initialisation...
                    return CompletionStatus.error;
                }
                return CompletionStatus.continue_;
            }
            else if (ezsp.protocol_version < 13)
            {
                // TODO: should we even attempt to support old firmware?
                //       major difference: only single pending message slot; must use `SendReply` when replying to a ZCL message.
                return CompletionStatus.error;
            }

            if (_destroying)
            {
                if (_init_promise.state != PromiseState.pending)
                {
                    free_promise(_init_promise);
                    return CompletionStatus.error;
                }
                return CompletionStatus.continue_;
            }

            if (!_ready)
            {
                if (!_init_promise)
                {
                    if (ezsp.stack_type != EZSPStackType.coordinator && !_already_complained)
                    {
                        log.error("EZSP client device is not running cordinator firmware. To use this device, flash with the proper coordinator firmware.");
                        _already_complained = true;
                        // TODO: maybe we should have a sort of non-recoverable error, where it won't automatically try and restart?
                        return CompletionStatus.error;
                    }

                    _init_promise = async(&init);
                }
                else if (_init_promise.state != PromiseState.pending)
                {
                    bool failed = _init_promise.state == PromiseState.failed ? true : !_init_promise.result;
                    free_promise(_init_promise);
                    if (failed)
                        return CompletionStatus.error;
                    _ready = true;
                }
            }

            if (_ready)
            {
                CompletionStatus s = super.startup();
                if (s != CompletionStatus.complete)
                    return s;
                return CompletionStatus.complete;
            }
        }

        return CompletionStatus.continue_;
    }

    override CompletionStatus shutdown()
    {
        if (_init_promise)
        {
            if (!_init_promise.finished)
            {
                if (_destroying)
                    return CompletionStatus.continue_;
                _init_promise.abort();
            }
            free_promise(_init_promise);
            _init_promise = null;
        }

        _previous_extended_pan_id = _network_params.extended_pan_id;
        _network_params = NetworkParams();
        set_node_id(0xFFFE);
        _already_complained = false;
        _ready = false;

        return super.shutdown();
    }

    override void update()
    {
        super.update();

        if (_destroying)
        {
            if (_init_promise.state != PromiseState.pending)
            {
                free_promise(_init_promise);
                restart();
            }
            return;
        }

        // TODO: any administrative activities for the coordinator?
        if (_pan_eui != EUI64.broadcast && _pan_eui != _network_params.extended_pan_id)
        {
            log.notice("PAN EUI changed - re-forming network");
            assert(false, "TODO");
            // TODO: we must re-form the network to change the EUI...
            //       we should also clear all records about device presence...
            restart();
        }
        if (_pan_id != 0xFFFF && _pan_id != _network_params.pan_id)
        {
            log.notice("PAN ID changed - updating network...");
            assert(false, "TODO");
            // TODO: we can change pan_id without re-forming the network...
            //       ZDO Mgmt_NWK_Update_req (cluster 0x0036) with ScanDuration=0xFE and a one-bit channel mask (new channel).
        }
        if (_channel != 0xFF && _channel != _network_params.radio_channel)
        {
            log.notice("CHANNEL changed - updating network...");
            assert(false, "TODO");
            // TODO: we can change channel without re-forming the network...
            //       ZDO Mgmt_NWK_Update_req with ScanDuration=0xFF (PAN ID update).
        }
    }

    override final void subscribe_client(EZSPClient client, bool subscribe)
    {
        super.subscribe_client(client, subscribe);

        client.set_callback_handler!EZSP_TrustCenterJoinHandler(subscribe ? &join_handler : null);
        client.set_callback_handler!EZSP_ChildJoinHandler(subscribe ? &child_join : null);
        client.set_callback_handler!EZSP_ZigbeeKeyEstablishmentHandler(subscribe ? &key_establishment : null);
        client.set_callback_handler!EZSP_RemoteSetBindingHandler(subscribe ? &remote_set_binding : null);
        client.set_callback_handler!EZSP_RemoteDeleteBindingHandler(subscribe ? &remote_delete_binding : null);
    }

private:
    enum ubyte[16] _tc_link_key = cast(ubyte[16])"ZigBeeAlliance09";

    ubyte[16] _network_key;
    ubyte _channel = 0xFF;

    EUI64 _previous_extended_pan_id;
    MonoTime _last_action;
    bool _already_complained; // suppress repeat complaining about the same errors
    bool _ready;
    bool _destroying;

    Promise!bool* _init_promise;

    version (unittest)
        typeof(&crypto_random_bytes) _random_bytes = &crypto_random_bytes;
    else
        alias _random_bytes = crypto_random_bytes;

    bool init()
    {
        auto ezsp = get_ezsp();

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
                    // ASH RST resets the NCP, so this shouldn't happen.
                    // if it does, the stack is already running - just sync bookkeeping!
                    log.warning("unexpected JOINED_NETWORK at init - syncing state");
                    return sync_network_state(ezsp);

                case NO_NETWORK:
                    return init_network(ezsp);

                case JOINED_NETWORK_NO_PARENT:
                    log.error("Zigbee NCP is joined without a parent; restarting coordinator initialisation");
                    return false;

                case JOINING_NETWORK:
                case LEAVING_NETWORK:
                    log.debug_("JOINING/LEAVING NETWORK");
                    if (sleep(1.seconds) == YieldResult.aborted)
                        return false;
                    break;

                default:
                    log.error("invalid network state: ", cast(ubyte)network_status);
                    ezsp.restart();
                    return false;
            }
        }

        return true;
    }

    bool init_network(EZSPClient ezsp)
    {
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
            log.warning("MAC_PASSTHROUGH_FLAGS failed: ", passthrough.value);

        // update the EUI for this interface; since it's determined by the NCP...
        auto eui = ezsp.request!EZSP_GetEui64();
        if (!eui.ok)
            return false;
        _eui.b = eui.value;

        auto security_state = ezsp.request!EZSP_GetCurrentSecurityState();
        if (!security_state.ok)
            return false;
        if (security_state.value.status != EmberStatus.SUCCESS)
            log.warning("GetCurrentSecurityState failed: ", security_state.value.status);
        else
            log.debugf("GetCurrentSecurityState bitmask = {0,04x}", security_state.value.state.bitmask);

        // register local endpoints
        foreach (ref e; _endpoints)
        {
            auto ep = ezsp.request!EZSP_AddEndpoint(e.id, e.endpoint.profile_id, e.endpoint.device, ubyte(0), e.endpoint.in_clusters[], e.endpoint.out_clusters[]);
            if (!ep.ok)
                return false;
            if (ep.value != EzspStatus.SUCCESS)
                log.warning("AddEndpoint failed: ", ep.value);
        }

        // try and raise the network...
        auto init_result = ezsp.request!EZSP_NetworkInit(EmberNetworkInitStruct(bitmask: EmberNetworkInitBitmask.NO_OPTIONS));
        if (!init_result.ok)
            return false;

        EmberStatus status = init_result.value;
        if (status == EmberStatus.NOT_JOINED)
        {
            log.info("network init failed: ", status);

            // TODO: allow user to supply one
            auto drawn = _random_bytes(_network_key[]);
            if (drawn.failed)
            {
                log.error("can't form a network: generating a secure key failed: error=", drawn.system_code);
                return false;
            }

            // configure the security state...
            EmberInitialSecurityState sec;
            sec.bitmask = cast(EmberInitialSecurityBitmask)(EmberInitialSecurityBitmask.HAVE_PRECONFIGURED_KEY |
                                                            EmberInitialSecurityBitmask.HAVE_NETWORK_KEY |
                                                            EmberInitialSecurityBitmask.TRUST_CENTER_GLOBAL_LINK_KEY
//                                                            EmberInitialSecurityBitmask.TRUST_CENTER_USES_HASHED_LINK_KEY
                                                            // Depending on your stack/version you may also need flags such as:
                                                            // - REQUIRE_ENCRYPTED_KEY
                                                            // Add only if your headers define them and you know you need them.
                                                            );
            sec.preconfiguredKey.contents = _tc_link_key; // == "ZigBeeAlliance09"
            sec.networkKey.contents = _network_key;
            sec.networkKeySequenceNumber = 0;

            // If your SDK expects you to explicitly set the NWK key here, do it like this
            // (ONLY if you have the correct bitmask flag, e.g. HAVE_NETWORK_KEY):
            //
            // sec.networkKey.contents[] = _network_key[];
            // sec.bitmask |= EmberInitialSecurityBitmask.HAVE_NETWORK_KEY;

            auto sec_status = ezsp.request!EZSP_SetInitialSecurityState(sec);
            if (!sec_status.ok)
                return false;
            if (sec_status.value != EmberStatus.SUCCESS)
            {
                log.error("SetInitialSecurityState failed: ", sec_status.value);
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

            log.infof("form network - pan-id={0} ({1, 04x}) channel={2}...", EUI64(params.extendedPanId), params.panId, params.radioChannel);
            auto formed = ezsp.request!EZSP_FormNetwork(params);
            if (!formed.ok)
                return false;
            if (formed.value != EmberStatus.SUCCESS)
            {
                log.error("form network FAILED: ", formed.value);
                return false;
            }
        }

        while (zigbee_iface._network_status != EmberStatus.NETWORK_UP)
        {
            if (sleep(100.msecs) == YieldResult.aborted)
                return false;
        }

        return sync_network_state(ezsp);
    }

    bool sync_network_state(EZSPClient ezsp)
    {
        auto reply = ezsp.request!EZSP_GetNetworkParameters();
        if (!reply.ok)
            return false;
        if (reply.value.status != EmberStatus.SUCCESS)
        {
            log.error("GetNetworkParameters failed: ", reply.value.status);
            return false;
        }
        ref nwk_params = reply.value;

        auto node_id = ezsp.request!EZSP_GetNodeId();
        if (!node_id.ok)
            return false;

        _network_params.extended_pan_id.b = nwk_params.parameters.extendedPanId;
        _network_params.pan_id = nwk_params.parameters.panId;
        _network_params.radio_channel = nwk_params.parameters.radioChannel;
        _network_params.radio_tx_power = nwk_params.parameters.radioTxPower;

        set_node_id(node_id.value);
        mark_set!(typeof(this), [ "pan-eui", "pan-id", "node-id", "channel" ])();
        zigbee_iface().network_state_changed();
        if (_node_id != nwk_params.parameters.nwkManagerId || _node_id != 0x0000)
        {
            log.errorf("Zigbee NCP reported invalid coordinator node IDs: local={0,04x}, manager={1,04x}", _node_id, nwk_params.parameters.nwkManagerId);
            return false;
        }

        log.noticef("NETWORK UP: node-id={0} type={1} pan-id={2} ({3, 04x}) channel={4}", _node_id, nwk_params.nodeType, _network_params.extended_pan_id, _network_params.pan_id, _network_params.radio_channel);

        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;

        // if the network identity changed, purge old node data
        if (_previous_extended_pan_id != EUI64() && _previous_extended_pan_id != _network_params.extended_pan_id)
        {
            log.notice("network identity changed, clearing old node data");
            mod_zb.remove_all_nodes(_interface);
        }

        // create or reuse the node for this coordinator...
        NodeMap* nm = mod_zb.find_node(pan_id, _node_id);
        if (nm && nm.eui != _eui)
        {
            log.errorf("node id {0, 04x} already exists with different EUI - something went wrong?", _node_id);
            return false;
        }
        if (!nm)
            nm = mod_zb.attach_node(_eui, pan_id, _node_id);
        nm.name = name;
        nm.desc.type = NodeType.coordinator;
        nm.node = this;
//        nm.via = _interface; // TODO: should we set `via` for a local node?

        // populate the node
        foreach (ref e; _endpoints)
        {
            ref ep = nm.get_endpoint(e.id);
            ep.dynamic = false;
            ep.profile_id = e.endpoint.profile_id;
            ep.device_id = e.endpoint.device;
            ep.device_version = 0; // TODO: add version property to endpoint?
            foreach (c; e.endpoint.in_clusters)
            {
                ref cluster = ep.get_cluster(c);
                cluster.dynamic = false;
                // ...attributes?
            }
        }

        // mark all non-coordinator nodes as offline; short addresses may be stale after NCP restart
        // pre-population below will re-attach nodes the NCP confirms; remaining nodes recover when they next communicate
        foreach (ref n; mod_zb.nodes_by_eui)
        {
            if (n.value.pan_id == pan_id && n.value.id != _node_id)
            {
                mod_zb.detach_node(n.value.pan_id, n.value.id);
                n.value.scan_in_progress = false;
            }
        }

        // TODO: are we supposed to permit joining for a little while after network-up?
        //       is this for all the clients to re-sync, or will they all join anyway?
        //       if this is for new clients to join, then we don't need to do this here...
        auto permit = ezsp.request!EZSP_PermitJoining(0xFF);
        if (!permit.ok)
            return false;
        if (permit.value != EmberStatus.SUCCESS)
            log.warning("PermitJoining failed - ", permit.value);

        // pre-populate the node table as best we can...
        auto conf = ezsp.request!EZSP_GetConfigurationValue(EzspConfigId.MAX_END_DEVICE_CHILDREN);
        if (!conf.ok)
            return false;
        if (conf.value.status != EzspStatus.SUCCESS)
            log.warning("GetConfigurationValue failed - ", conf.value.status);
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
                    nm.via = _interface;
                }
            }
        }

        conf = ezsp.request!EZSP_GetConfigurationValue(EzspConfigId.ADDRESS_TABLE_SIZE);
        if (!conf.ok)
            return false;
        if (conf.value.status != EzspStatus.SUCCESS)
            log.warning("GetConfigurationValue failed - ", conf.value.status);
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
            log.warning("SetConfigurationValue(", id, ", ", value, ") failed: ", r.value);
        return true;
    }

    bool set_policy(EZSPClient ezsp, EzspPolicyId id, EzspDecisionId decision)
    {
        auto r = ezsp.request!EZSP_SetPolicy(id, decision);
        if (!r.ok)
            return false;
        if (r.value != EzspStatus.SUCCESS)
            log.warning("SetPolicy(", id, ", ", decision, ") failed: ", r.value);
        return true;
    }

    bool do_destroy_network()
    {
        auto ezsp = get_ezsp();

        auto left = ezsp.request!EZSP_LeaveNetwork();
        if (!left.ok)
            return false;
        log.debug_("leave network - status: ", left.value);

        auto cleared = ezsp.request!EZSP_ClearKeyTable();
        if (!cleared.ok)
            return false;
        log.debug_("clear key table - status: ", cleared.value);

        if (!ezsp.request!EZSP_ClearTransientLinkKeys().ok)
            return false;
        if (!ezsp.request!EZSP_TokenFactoryReset(false, true).ok)
            return false;

        // the NCP reboots on reset, so this one never answers
        ezsp.request!EZSP_ResetNode();

        return true;
    }

    void join_handler(EmberNodeId new_node_id, EmberEUI64 new_node_eui64, EmberDeviceUpdate status, EmberJoinDecision policy_decision, EmberNodeId parent_of_new_node_id)
    {
        if (!running)
            return; // we are not handling events yet

        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        auto eui = EUI64(new_node_eui64);

        if (policy_decision == EmberJoinDecision.DENY_JOIN)
        {
            log.noticef("join denied - {0, 04x} {1}", new_node_id, eui);
            return;
        }
        if (status == EmberDeviceUpdate.DEVICE_LEFT)
        {
            log.debugf("TC left - {0, 04x} {1}", new_node_id, eui);
            auto left = mod_zb.find_node(pan_id, new_node_id);
            // A leave can precede the lookup reply for an unmapped address.
            if (!left || left.eui == eui)
                mod_zb.detach_node(pan_id, new_node_id);
            return;
        }

        auto n = mod_zb.attach_node(eui, pan_id, new_node_id);
        n.parent_id = parent_of_new_node_id; // TODO: should we be concerned if we don't know who the parent is?
        n.seen();
//        n.via = _interface; // TODO: should we set `via` for a local node?

        log.debugf("TC join - {0,04x} [{1}] (parent: {2,04x}) {3}", new_node_id, eui, parent_of_new_node_id, status);

        if (status == EmberDeviceUpdate.STANDARD_SECURITY_UNSECURED_JOIN)
        {
            get_ezsp.send_command!EZSP_UnicastCurrentNetworkKey(&unicast_network_key_result, new_node_id, new_node_eui64, parent_of_new_node_id);
        }

        if (n.desc.type == NodeType.unknown)
        {
            // TODO: should probably only do this if `parent_of_new_node_id == _node_id`, because if we're not the parent; not our child?
            get_ezsp.send_command!EZSP_Id(&get_child_index, new_node_id);
        }

        // TODO: consider; maybe we shouldn't fetch this eagerly?
        //       maybe only if the type can't be fetched from EZSP?
        if (!(n.initialised & 0x01))
        {
            ubyte[3] req_buffer = void;
            req_buffer[0] = 0;
            req_buffer[1..3] = new_node_id.nativeToLittleEndian;
            send_zdo_message(new_node_id, ZDOCluster.node_desc_req, req_buffer[], PCP.ee, &get_node_desc, cast(void*)size_t(new_node_id));
        }
    }

    void unicast_network_key_result(EmberStatus status)
    {
        if (status != EmberStatus.SUCCESS)
            log.warning("UnicastCurrentNetworkKey FAILED");
    }

    void get_child_index(ubyte childIndex)
    {
        if (childIndex == 0xFF)
        {
            log.debugf("not my child...");
            return;
        }
        get_ezsp.send_command!EZSP_GetChildData(&get_child_date, childIndex);
    }

    void get_child_date(EmberStatus status, EmberChildData childData)
    {
        if (status != EmberStatus.SUCCESS || !running)
            return;
        log.debugf("child {0, 04x} [{1}] {2}", childData.id, EUI64(childData.eui64), childData.type);

        auto n = get_module!ZigbeeProtocolModule.attach_node(EUI64(childData.eui64), pan_id, childData.id);
        n.parent_id = _node_id;
        n.desc.type = cast(NodeType)childData.type;
        arm_extended_timeout(*n);
//        n.via = _interface; // TODO: should we set `via` for a local node?

        // TODO: do we want to record phy/power/timeout/remaining?
    }

    void get_node_desc(ZigbeeResult result, ZDOStatus status, const(ubyte)[] message, void* user_data)
    {
        if (result != ZigbeeResult.success)
            return;

        ushort node_id = cast(ushort)cast(size_t)user_data;
        auto n = get_module!ZigbeeProtocolModule.find_node(pan_id, node_id);
        if (n)
            message.parse_node_desc(n);
    }

    void child_join(ubyte index, bool joining, EmberNodeId child_id, EmberEUI64 child_eui64, EmberNodeType child_type)
    {
        if (!running)
            return; // we are not handling events yet

        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        auto eui = EUI64(child_eui64);

        if (!joining)
        {
            // Losing a parent does not imply leaving the network.
            auto child = mod_zb.find_node(pan_id, child_id);
            if (child && child.eui == eui && child.parent_id == _node_id)
                child.parent_id = 0xFFFE;
            log.debugf("child left - {0, 04x} [{1}]", child_id, eui);
            return;
        }

        auto n = mod_zb.attach_node(eui, pan_id, child_id);
        n.desc.type = cast(NodeType)child_type;
        n.seen();
        n.parent_id = _node_id;
        arm_extended_timeout(*n);
        log.debugf("child join - {0, 04x} [{1}] {2}", child_id, eui, child_type);
    }

    void key_establishment(EmberEUI64 partner, EmberKeyStatus status)
    {
        const eui = EUI64(partner[]);
        log.debugf("key establishment - partner: {0}, status: {1}", eui, status);
    }

    void remote_set_binding(EmberBindingTableEntry entry, ubyte index, EmberStatus policy_decision)
    {
        log.warningf("TODO: Zigbee remote binding change was not applied: index={0}, policy={1}", index, policy_decision);
    }

    void remote_delete_binding(ubyte index, EmberStatus policy_decision)
    {
        log.warningf("TODO: Zigbee remote binding deletion was not applied: index={0}, policy={1}", index, policy_decision);
    }

    void state_change(ActiveObject object, StateSignal signal)
    {
        // if the interface goes offline, we should restart the coordinator...
        if (object is _interface && signal == StateSignal.offline)
            restart();
    }

protected:
    final override ZDOReply handle_zdo_frame(ref const APSFrame aps, const(Packet)* p)
        => super.handle_zdo_frame(aps, p);

    version (unittest)
    package void set_test_pan(ushort pan)
    {
        _network_params.pan_id = pan;
        _node_id = 0;
        _state = pan == 0xFFFF ? State.disabled : State.running;
    }

    unittest
    {
        import urt.mem : alloc, free;

        auto clients = Collection!EZSPClient();
        auto client = clients.create("child-lookup", ObjectFlags.disabled);
        scope(exit) free(client);
        scope(exit) clients.remove(client);
        client.hold_commands_for_test(true);
        scope(exit) client.hold_commands_for_test(false);
        auto radio = alloc!ZigbeeInterface(CID(2));
        scope(exit) free(radio);
        auto result = radio.ezsp_client(client);
        assert(result.succeeded && radio.ezsp_client is client);
        auto coord = alloc!ZigbeeCoordinator(CID(3));
        scope(exit) free(coord);
        coord._interface = radio;
        coord._network_params.pan_id = 0x1234;
        coord._node_id = 0;
        scope(exit) coord._state = State.disabled;

        auto zb = get_module!ZigbeeProtocolModule;
        EmberChildData child = { eui64: [1, 2, 3, 4, 5, 6, 7, 8], type: EmberNodeType.SLEEPY_END_DEVICE, id: 42 };
        auto eui = EUI64(child.eui64);
        auto reply = &coord.get_child_date;
        coord._state = State.running;
        reply(EmberStatus.NOT_JOINED, child);
        assert(!zb.find_node(eui) && !zb.find_node(coord.pan_id, child.id));
        assert(client.queued_count == 0);

        coord._state = State.disabled;
        reply(EmberStatus.SUCCESS, child);
        assert(!zb.find_node(eui) && !zb.find_node(coord.pan_id, child.id));
        assert(client.queued_count == 0);

        coord._state = State.running;
        reply(EmberStatus.SUCCESS, child);
        scope(exit) zb.remove_node(eui);
        auto node = zb.find_node(eui);
        assert(node && node is zb.find_node(coord.pan_id, child.id));
        assert(node.parent_id == 0 && node.desc.type == NodeType.sleepy_end_device);
        assert(client.queued_count == 1 && client.first_queued_command == EZSP_SetExtendedTimeout.Command);
        client.cancel_request(null);
    }

    unittest
    {
        import urt.mem : alloc, free;
        import urt.result : InternalResult, Result;

        auto clients = Collection!EZSPClient();
        auto client = clients.create("network-key", ObjectFlags.disabled);
        scope(exit) free(client);
        scope(exit) clients.remove(client);
        client.hold_commands_for_test(true);
        scope(exit) client.hold_commands_for_test(false);
        auto radio = alloc!ZigbeeInterface(CID(2));
        scope(exit) free(radio);
        assert(radio.ezsp_client(client).succeeded);
        auto coord = alloc!ZigbeeCoordinator(CID(3));
        scope(exit) free(coord);
        coord._interface = radio;

        EmberStatus stored = EmberStatus.NOT_JOINED, secured = EmberStatus.SUCCESS;
        ubyte[16] key;
        size_t keys_set, forms;
        const ncp_eui = EUI64(1, 2, 3, 4, 5, 6, 7, 8), stored_pan_eui = EUI64(8, 7, 6, 5, 4, 3, 2, 1);
        static size_t draws;
        static bool has_random;
        has_random = true;
        static Result draw(ubyte[] dst)
        {
            ++draws;
            if (!has_random)
                return InternalResult.failed;
            dst[] = 0xA5;
            return Result.success;
        }
        coord._random_bytes = &draw;

        // the NCP holds a stored network or none, and always refuses to form one
        bool bring_up()
        {
            keys_set = forms = draws = 0;
            auto promise = async(&coord.init);
            while (client.queued_count)
            {
                ubyte[22] reply;
                size_t length = 1;
                switch (client.first_queued_command)
                {
                    case EZSP_NetworkState.Command:
                        reply[0] = EmberNetworkStatus.NO_NETWORK;
                        break;
                    case EZSP_GetEui64.Command:
                        reply[0 .. 8] = ncp_eui.b[];
                        length = 8;
                        break;
                    case EZSP_GetCurrentSecurityState.Command:
                        length = 11;
                        break;
                    case EZSP_NetworkInit.Command:
                        reply[0] = stored;
                        break;
                    case EZSP_SetInitialSecurityState.Command:
                        ++keys_set;
                        key[] = client.first_queued_data[18 .. 34];
                        reply[0] = secured;
                        break;
                    case EZSP_FormNetwork.Command:
                        ++forms;
                        reply[0] = EmberStatus.INVALID_CALL;
                        break;
                    case EZSP_GetNetworkParameters.Command:
                        reply[1] = EmberNodeType.COORDINATOR;
                        reply[2 .. 10] = stored_pan_eui.b[];
                        reply[10] = 0x62;
                        reply[11] = 0x03;
                        reply[13] = 15;
                        length = 22;
                        break;
                    case EZSP_GetNodeId.Command:
                        length = 2;
                        break;
                    case EZSP_GetConfigurationValue.Command:
                        length = 3;
                        break;
                    default:
                        break;
                }
                client.answer_for_test(reply[0 .. length]);
                async_update();
            }
            assert(promise.finished);
            bool up = promise.result;
            free_promise(promise);
            return up;
        }

        // a new network gets the key that was drawn
        assert(!bring_up());
        assert(draws == 1 && keys_set == 1 && forms == 1);
        foreach (b; key)
            assert(b == 0xA5);

        // it isn't formed if the NCP didn't take the key, or there is none
        secured = EmberStatus.INVALID_CALL;
        assert(!bring_up());
        assert(keys_set == 1 && forms == 0);
        secured = EmberStatus.SUCCESS;
        has_random = false;
        assert(!bring_up());
        assert(draws == 1 && keys_set == 0 && forms == 0);

        // a stored network comes up without a new key, even with no random source
        stored = EmberStatus.SUCCESS;
        radio._network_status = EmberStatus.NETWORK_UP;
        scope(exit) radio._network_status = EmberStatus.NETWORK_DOWN;
        scope(exit) get_module!ZigbeeProtocolModule.remove_node(ncp_eui);
        assert(bring_up());
        assert(draws == 0 && keys_set == 0 && forms == 0);
        assert(coord._network_params.extended_pan_id == stored_pan_eui);
        assert(coord.pan_id == 0x0362 && coord._node_id == 0 && coord._network_params.radio_channel == 15);
    }
}
