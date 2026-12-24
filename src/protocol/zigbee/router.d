module protocol.zigbee.router;

version (zigbee):

import urt.array;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.result;
import urt.string;

import manager;
import manager.collection;

import protocol.zigbee;
import protocol.zigbee.client;
import protocol.zigbee.aps;
import protocol.zigbee.iface;
import protocol.zigbee.zdo;

import router.iface;
import router.iface.packet;

version = DebugZigbee;

nothrow @nogc:


class ZigbeeRouter : ZigbeeNode
{
    alias Properties = AliasSeq!(Prop!("pan-eui", pan_eui),
                                 Prop!("pan-id", pan_id));
nothrow @nogc:

    ~this() {}

    enum type_name = "zb-router";
    enum path = "/protocol/zigbee/router";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ZigbeeRouter, id, flags);
    }

    // Properties...

    final EUI64 pan_eui() const pure
        => _network_params.pan_id == 0xFFFF ? _pan_eui : _network_params.extended_pan_id;
    final void pan_eui(EUI64 value)
    {
        _pan_eui = value == EUI64() ? EUI64.broadcast : value;
        mark_set!(typeof(this), "pan-eui")();
    }

    final ushort pan_id() const pure
        => _network_params.pan_id == 0xFFFF ? _pan_id : _network_params.pan_id;
    final void pan_id(ushort value)
    {
        _pan_id = value;
        mark_set!(typeof(this), "pan-id")();
    }

    alias iface = typeof(super).iface; // merge the overload set
    override StringResult iface(BaseInterface value)
    {
        ZigbeeInterface previous = zigbee_iface();
        ZigbeeInterface current = dyn_cast!ZigbeeInterface(value);
        if (current is previous)
            return super.iface(value);
        if (current && current.router && current.router !is this)
            return StringResult("interface already has a router");
        StringResult result = super.iface(value);
        if (result && previous)
            release_role(previous);
        return result;
    }

    final override bool is_router() const pure
        => true;

    // API...

protected:

    struct NetworkParams
    {
        EUI64 extended_pan_id;
        ushort pan_id = 0xFFFF;
        ubyte radio_tx_power;
        ubyte radio_channel;
//        EmberJoinMethod join_method; // The method used to initially join the network.
//        EmberNodeId nwk_manager_id;
//        ubyte nwk_update_id;
//        uint channels;
    }

    NetworkParams _network_params;
    EUI64 _pan_eui = EUI64.broadcast;
    ushort _pan_id = 0xFFFF;

    this(const(CollectionTypeInfo)* type_info, CID id, ObjectFlags flags)
    {
        super(type_info, id, flags);
    }

    override bool validate() const pure
        => super.validate() && zigbee_iface() !is null;

    override CompletionStatus startup()
    {
        if (ZigbeeInterface i = zigbee_iface())
        {
            if (!i.router)
            {
                i.router = this;
                i.restart();
            }
            else if (i.router !is this)
            {
                log.error("interface ", i.name, " already has a router");
                return CompletionStatus.error;
            }
        }
        return super.startup();
    }

    override CompletionStatus shutdown()
    {
        CompletionStatus s = super.shutdown();
        release_role(zigbee_iface());
        return s;
    }

    override ZDOReply handle_zdo_frame(ref const APSFrame aps, const(Packet)* p)
    {
        bool response_required = (aps.flags & APSFlags.zdo_response_required) != 0;

        const(ubyte)[] req_data = cast(const(ubyte)[])p.data[];
        ubyte[256] buffer = void;

        switch (aps.cluster_id) with (ZDOCluster)
        {
            case nwk_addr_req:
                if (!response_required)
                    return super.handle_zdo_frame(aps, p);
                if (req_data.length == 0)
                    return ZDOReply.impossible;
                if (req_data.length < 11)
                    return send_zdo_status(aps, req_data[0], ZDOStatus.inv_requesttype);

                auto addr = EUI64(req_data[1..9]);
                NodeMap* n = get_module!ZigbeeProtocolModule.find_node(addr);
                if (!n)
                    return ZDOReply.intentionally_none;

                if (req_data[9] != 0)
                    return send_zdo_status(aps, req_data[0], ZDOStatus.not_supported);

                buffer[0] = req_data[0]; // sequence
                buffer[1] = ZDOStatus.success;
                buffer[2..10] = n.eui.b[]; // is this meant to be little-endian?
                buffer[10..12] = n.id.nativeToLittleEndian!ushort;
                return send_zdo_payload(aps, buffer[0..12]);

            case device_annce:
                if (req_data.length < 12)
                {
                    log.warningf("malformed device announce from {0,04x}: {1} bytes", aps.src, req_data.length);
                    return ZDOReply.intentionally_none;
                }

                ushort id = req_data[1..3].littleEndianToNative!ushort;
                EUI64 eui = EUI64(req_data[3..11]);
                ubyte caps = req_data[11];

                if (!is_node_address(eui, id))
                {
                    log.warningf("device announce from {0,04x} names no node: {1} {2,04x}", aps.src, eui, id);
                    return ZDOReply.intentionally_none;
                }

                ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;

                auto n = mod_zb.attach_node(eui, _network_params.pan_id, id);
                n.via = _interface;

                n.desc.mac_capabilities = caps;
                NodeType type;
                if (caps & 0x02) // fully-functional device
                    type = (caps & 0x01) ? NodeType.coordinator : NodeType.router;
                else // reduced-functionality device
                    type = (caps & 0x08) ? NodeType.end_device : NodeType.sleepy_end_device;

                // TODO: save the power source (0x04) and security caps (0x40) somewhere?

                if (n.desc.type != NodeType.unknown && n.desc.type != type)
                {
                    version (DebugZigbee)
                        log.debugf("device announce: {0, 04x} [{1}] - type changed: old={2}, new={3} ({4,02x})", id, eui, n.desc.type, type, caps);
                }
                else version (DebugZigbee)
                    log.debugf("device announce: {0, 04x} [{1}] - type={2}", id, eui, type);
                n.desc.type = type;
                arm_extended_timeout(*n);
                n.prime_attempts = 0;
                foreach (ref ep; n.endpoints.values)
                    ep.reset_ias_enrollment();

                // Tuya multi-endpoint devices need a basic cluster read on every
                // rejoin to activate per-endpoint command routing. If the device
                // is already fully interviewed and has attribute 0xFFFE on the
                // basic cluster, clear the basic-info bits so the interview loop
                // re-sends the batch read.
                if (n.initialised == 0xFF)
                {
                    if (auto ep = 1 in n.endpoints)
                        if (auto basic = 0 in ep.clusters)
                            if (0xFFFE in basic.attributes)
                                n.initialised &= ~0xC0;
                }
                mod_zb.note_awake(n);
                return ZDOReply.intentionally_none;

            default:
                return super.handle_zdo_frame(aps, p);
        }
    }

private:

    // the interface cannot hear of this from a signal it may itself be delivering, so it is told once we have let go
    void release_role(ZigbeeInterface i)
    {
        if (!i || i.router !is this)
            return;
        i.router = null;
        if (!i.disabled)
            i.restart();
    }
}
