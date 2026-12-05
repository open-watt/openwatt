module protocol.zigbee.coordinator;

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
        if (_interface)
        {
            if (_interface is value)
                return StringResult.success;
            _interface.unsubscribe(&state_change);
            _interface.unsubscribe(&incoming_packet);
            zigbee_iface.attach_coordiantor(null);
        }
        if (zi.is_coordinator)
            return StringResult("interface is already a coordinator");
        _interface = zi;
        _interface.subscribe(&state_change);
        _interface.subscribe(&incoming_packet, PacketFilter(type: PacketType.zigbee_aps));
        zigbee_iface.attach_coordiantor(this);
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

    // the channel to form on; 0xFF leaves the choice to the backend
    final ubyte configured_channel() const pure
        => _channel;

    // API...

    void reboot()
    {
        zigbee_iface.reboot_network();
        restart();
    }

    void destroy_network()
    {
        zigbee_iface.destroy_network();
    }

    // null past the last endpoint
    final ZigbeeEndpoint endpoint_at(size_t index, out ubyte id)
    {
        if (index >= _endpoints.length)
            return null;
        id = _endpoints[index].id;
        return _endpoints[index].endpoint;
    }

    // the backend has a network up with this node as its coordinator; every other node is unconfirmed until heard from again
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

        // if the network identity changed, purge old node data
        if (_previous_extended_pan_id != EUI64() && _previous_extended_pan_id != _network_params.extended_pan_id)
        {
            log.notice("network identity changed, clearing old node data");
            mod_zb.remove_all_nodes(_interface);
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

    // the trust center admitted a device, or learned where an existing one now sits
    NodeMap* device_joined(ushort id, EUI64 eui, ushort parent)
    {
        NodeMap* n = get_module!ZigbeeProtocolModule.attach_node(eui, pan_id, id);
        n.parent_id = parent; // TODO: should we be concerned if we don't know who the parent is?
        n.seen();
//        n.via = _interface; // TODO: should we set `via` for a local node?
        return n;
    }

    void device_left(ushort id, EUI64 eui)
    {
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        if (NodeMap* left = mod_zb.find_node(eui))
            if (left.device)
                left.device.set_online(cast(void*)mod_zb, false);
        mod_zb.detach_node(pan_id, id);
    }

    // a device became, or stopped being, a child of this node
    void child_changed(ushort id, EUI64 eui, NodeType type, bool joined)
    {
        NodeMap* n = get_module!ZigbeeProtocolModule.attach_node(eui, pan_id, id);
        n.desc.type = type;
        n.seen();
//        n.via = _interface; // TODO: should we set `via` for a local node?
        if (joined)
        {
            n.parent_id = _node_id;
            arm_extended_timeout(*n);
        }
        else
            n.parent_id = 0xFFFE; // TODO: who is its parent now?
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
        _previous_extended_pan_id = _network_params.extended_pan_id;
        _network_params = NetworkParams();
        set_node_id(0xFFFE);

        return super.shutdown();
    }

    override void update()
    {
        super.update();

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

private:

    ubyte _channel = 0xFF;
    EUI64 _previous_extended_pan_id;

    void get_node_desc(ZigbeeResult result, ZDOStatus status, const(ubyte)[] message, void* user_data)
    {
        if (result != ZigbeeResult.success)
            return;

        ushort node_id = cast(ushort)cast(size_t)user_data;
        auto n = get_module!ZigbeeProtocolModule.find_node(pan_id, node_id);
        if (n)
            message.parse_node_desc(n);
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
}
