module protocol.zigbee.coordinator;

version (zigbee):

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
        return super.iface(value);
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

    final ubyte configured_channel() const pure
        => _channel;

    // API...

    // walks live endpoints in id order, so the list can change between calls
    final ZigbeeEndpoint next_endpoint(ubyte after)
    {
        ZigbeeEndpoint next;
        foreach (ref e; _endpoints)
        {
            ZigbeeEndpoint endpoint = e.endpoint;
            if (endpoint && endpoint.endpoint > after && (!next || endpoint.endpoint < next.endpoint))
                next = endpoint;
        }
        return next;
    }

    bool network_formed(EUI64 eui, ushort node_id, EUI64 extended_pan_id, ushort pan_id, ubyte channel, ubyte tx_power)
    {
        set_eui(eui);
        _network_params.extended_pan_id = extended_pan_id;
        _network_params.pan_id = pan_id;
        _network_params.radio_channel = channel;
        _network_params.radio_tx_power = tx_power;

        set_node_id(node_id);
        mark_set!(typeof(this), [ "pan-eui", "pan-id", "node-id", "channel" ])();
        zigbee_iface().network_state_changed();

        log.noticef("NETWORK UP: node-id={0} pan-id={1} ({2, 04x}) channel={3}", _node_id, _network_params.extended_pan_id, _network_params.pan_id, _network_params.radio_channel);

        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;

        // the devices outlive the network, and take their nodes up again if they join the new one
        if (_previous_extended_pan_id != EUI64() && _previous_extended_pan_id != _network_params.extended_pan_id)
        {
            log.notice("network identity changed, detaching the nodes of the old one");
            mod_zb.detach_all_nodes(_interface);
        }

        // create or reuse the node for this coordinator...
        NodeMap* nm = mod_zb.find_node(this.pan_id, _node_id);
        if (nm && nm.eui != _eui)
        {
            log.errorf("node id {0, 04x} already exists with different EUI - something went wrong?", _node_id);
            return false;
        }
        if (!nm)
            nm = mod_zb.attach_node(_eui, this.pan_id, _node_id);
        nm.name = name;
        nm.desc.type = NodeType.coordinator;
        nm.node = this;
//        nm.via = _interface; // TODO: should we set `via` for a local node?

        // populate the node
        foreach (ref e; _endpoints)
        {
            ZigbeeEndpoint endpoint = e.endpoint;
            if (!endpoint)
                continue;
            ref ep = nm.get_endpoint(e.id);
            ep.dynamic = false;
            ep.profile_id = endpoint.profile_id;
            ep.device_id = endpoint.device;
            ep.device_version = 0; // TODO: add version property to endpoint?
            foreach (c; endpoint.in_clusters)
            {
                ref cluster = ep.get_cluster(c);
                cluster.dynamic = false;
                // ...attributes?
            }
        }

        // mark all non-coordinator nodes as offline; short addresses may be stale after a restart
        // the backend re-attaches the nodes it can confirm; the rest recover when they next communicate
        foreach (ref n; mod_zb.nodes_by_eui)
        {
            if (n.value.pan_id == this.pan_id && n.value.id != _node_id)
            {
                mod_zb.detach_node(n.value.pan_id, n.value.id);
                n.value.scan_in_progress = false;
            }
        }
        return true;
    }

    NodeMap* device_joined(ushort id, EUI64 eui, ushort parent)
    {
        NodeMap* n = get_module!ZigbeeProtocolModule.attach_node(eui, pan_id, id);
        n.parent_id = parent; // TODO: should we be concerned if we don't know who the parent is?
        n.seen();
        n.via = _interface;
        return n;
    }

    void device_left(ushort id, EUI64 eui)
    {
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        NodeMap* left = mod_zb.find_node(pan_id, id);
        // A leave can precede the lookup reply for an unmapped address.
        if (!left || left.eui == eui)
            mod_zb.detach_node(pan_id, id);
    }

    void child_changed(ushort id, EUI64 eui, NodeType type, bool joined)
    {
        if (!running)
            return;
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        if (!joined)
        {
            // Losing a parent does not imply leaving the network.
            NodeMap* child = mod_zb.find_node(pan_id, id);
            if (child && child.eui == eui && child.parent_id == _node_id)
                child.parent_id = 0xFFFE;
            return;
        }
        NodeMap* n = mod_zb.attach_node(eui, pan_id, id);
        n.desc.type = type;
        n.seen();
        n.via = _interface;
        n.parent_id = _node_id;
        arm_extended_timeout(*n);
    }

    // TODO: consider; maybe we shouldn't fetch this eagerly?
    void request_node_desc(ref NodeMap n)
    {
        if (n.initialised & 0x01)
            return;
        ubyte[3] req_buffer = void;
        req_buffer[0] = 0;
        req_buffer[1..3] = n.id.nativeToLittleEndian;
        send_zdo_message(n.id, ZDOCluster.node_desc_req, req_buffer[], PCP.ee, &get_node_desc, cast(void*)size_t(n.id));
    }

    override CompletionStatus shutdown()
    {
        forget_network();
        set_node_id(0xFFFE);
        return super.shutdown();
    }

    override void update()
    {
        super.update();

        // TODO: any administrative activities for the coordinator?
        bool new_identity = (_pan_eui != EUI64.broadcast && _pan_eui != _network_params.extended_pan_id) || (_pan_id != 0xFFFF && _pan_id != _network_params.pan_id) ||
                            (_channel != 0xFF && _channel != _network_params.radio_channel);
        if (new_identity && zigbee_iface().forms_anew)
        {
            log.notice("network settings changed - forming a new network");
            zigbee_iface().restart();
            return;
        }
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

private:

    EUI64 _previous_extended_pan_id;
    ubyte _channel = 0xFF;

    void get_node_desc(ZigbeeResult result, ZDOStatus status, const(ubyte)[] message, void* user_data)
    {
        if (result != ZigbeeResult.success)
            return;

        ushort node_id = cast(ushort)cast(size_t)user_data;
        auto n = get_module!ZigbeeProtocolModule.find_node(pan_id, node_id);
        if (n)
            message.parse_node_desc(n);
    }

package:
    void forget_network()
    {
        if (_network_params.extended_pan_id != EUI64())
            _previous_extended_pan_id = _network_params.extended_pan_id;
        _network_params = NetworkParams();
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

    version (zigbee_ezsp) unittest
    {
        import urt.mem : alloc, free;
        import protocol.ezsp.client;
        import protocol.ezsp.commands;

        auto clients = Collection!EZSPClient();
        auto client = clients.create("child-lookup", ObjectFlags.disabled);
        scope(exit) free(client);
        scope(exit) clients.remove(client);
        client.hold_commands_for_test(true);
        scope(exit) client.hold_commands_for_test(false);
        auto radios = Collection!ZigbeeInterface();
        auto radio = radios.create("child-lookup", ObjectFlags.disabled);
        scope(exit) free(radio);
        scope(exit) radios.remove(radio);
        assert(radio.ezsp_client(client).succeeded && radio.ezsp_client is client);
        auto coord = alloc!ZigbeeCoordinator(CID(3));
        scope(exit) free(coord);
        coord._interface = radio;
        radio.router(coord);
        scope(exit) radio.router(null);
        coord._network_params.pan_id = 0x1234;
        coord._node_id = 0;
        scope(exit) coord._state = State.disabled;

        auto zb = get_module!ZigbeeProtocolModule;
        auto eui = EUI64([1, 2, 3, 4, 5, 6, 7, 8]);
        coord._state = State.disabled;
        coord.child_changed(42, eui, NodeType.sleepy_end_device, true);
        assert(!zb.find_node(eui) && !zb.find_node(coord.pan_id, 42));
        assert(client.queued_count == 0);

        coord._state = State.running;
        coord.child_changed(42, eui, NodeType.sleepy_end_device, true);
        scope(exit) zb.remove_node(eui);
        auto node = zb.find_node(eui);
        assert(node && node is zb.find_node(coord.pan_id, 42));
        assert(node.parent_id == 0 && node.desc.type == NodeType.sleepy_end_device);
        assert(client.queued_count == 1 && client.first_queued_command == EZSP_SetExtendedTimeout.Command);
        client.cancel_request(null);

        // a device that joins again after the network was replaced is not created twice
        auto other_radio = radios.create("child-lookup-other", ObjectFlags.disabled);
        scope(exit) free(other_radio);
        scope(exit) radios.remove(other_radio);
        auto other_eui = EUI64([1, 2, 3, 4, 5, 6, 7, 9]);
        auto other = zb.attach_node(other_eui, 0x5678, 42);
        scope(exit) zb.remove_node(other_eui);
        other.via = other_radio;
        node.device_created = true;
        zb.unknown_nodes ~= ZigbeeProtocolModule.UnknownNode(radio, 0x1234, 44);
        zb.unknown_nodes ~= ZigbeeProtocolModule.UnknownNode(other_radio, 0x5678, 44);
        scope(exit) zb.forget_pending(0x5678, 44);
        auto self = EUI64([8, 7, 6, 5, 4, 3, 2, 1]);
        coord._previous_extended_pan_id = EUI64([1, 1, 1, 1, 1, 1, 1, 1]);
        assert(coord.network_formed(self, 0, EUI64([2, 2, 2, 2, 2, 2, 2, 2]), 0x4321, 15, 0));
        scope(exit) zb.remove_node(self);
        assert(zb.find_node(eui) is node && !node.available && !zb.find_node(0x1234, 42));
        assert(zb.find_node(0x5678, 42) is other && other.available);
        assert(zb.unknown_nodes.length == 1 && zb.unknown_nodes[0].via is other_radio);
        assert(coord.device_joined(43, eui, 0) is node);
        assert(node.available && node.device_created && zb.find_node(0x4321, 43) is node);
    }

}
