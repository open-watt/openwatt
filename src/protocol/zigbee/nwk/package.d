module protocol.zigbee.nwk;

version (zigbee_nwk):

import urt.mem;

import manager;
import manager.base;
import manager.collection;

import protocol.zigbee;
import protocol.zigbee.aps;
import protocol.zigbee.client;
import protocol.zigbee.coordinator;
import protocol.zigbee.iface;
import protocol.zigbee.nwk.aps;
import protocol.zigbee.nwk.layer;
import protocol.zigbee.nwk.mac;

import router.iface;
import router.iface.mac;
import router.iface.packet;
import router.iface.wpan;

nothrow @nogc:


final class NwkBackend : ZigbeeBackend
{
nothrow @nogc:

    this(ZigbeeInterface iface, WpanInterface wpan)
    {
        super(iface);
        _wpan = wpan;
        _aps = alloc!ApsLayer;
    }

    ~this()
    {
        free(_aps);
    }

    override void release()
    {
        free(this);
    }

    override bool forms_anew() const pure
        => true;

    override inout(BaseObject) foundation() inout pure
        => _wpan.get;

    override CompletionStatus startup()
    {
        WpanInterface wpan = _wpan.get;
        if (!wpan)
            return CompletionStatus.continue_;

        if (!_subscribed)
        {
            foreach (ZigbeeInterface other; Collection!ZigbeeInterface().values)
            {
                if (other !is iface && other.holds(wpan))
                {
                    iface.log.error("the wpan interface already carries another network");
                    return CompletionStatus.error;
                }
            }
            // a radio with no channel of its own runs only once it is given one
            ZigbeeCoordinator coordinator = iface.coordinator;
            if (coordinator && coordinator.configured_channel != 0xFF)
                wpan.channel = coordinator.configured_channel;
            if (!wpan.running)
                return CompletionStatus.continue_;
            wpan.subscribe(&wpan_state_change);
            _subscribed = true;
            NwkRole role = coordinator ? NwkRole.coordinator : iface.is_router ? NwkRole.router : NwkRole.end_device;
            _aps.start(wpan, coordinator ? coordinator.pan_eui : iface.extended_pan_id, coordinator ? coordinator.pan_id : wpan_broadcast_pan, role,
                       &receive, &sent, &state_change, &child);
        }

        if (_aps.nwk.state == NwkState.failed)
        {
            stop(true);
            return CompletionStatus.error;
        }
        if (_aps.nwk.state != NwkState.up)
            return CompletionStatus.continue_;

        if (ZigbeeCoordinator coordinator = iface.coordinator)
        {
            if (!coordinator.network_formed(eui, node_id, _aps.nwk.extended_pan_id, pan_id, channel, 0))
            {
                stop(true);
                return CompletionStatus.error;
            }
        }
        else
            iface.network_state_changed();
        iface.set_network_up(true);
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        stop(true);
        return CompletionStatus.complete;
    }

    override void detach()
    {
        stop(true);
    }

    override ZigbeeResult send(ubyte tag, ref const APSFrame hdr, const(ubyte)[] data, ubyte)
        => _aps.send(tag, hdr, data);

    override void cancel(ubyte tag)
    {
        _aps.cancel(tag);
    }

    // there is no address map to ask; the controller's probe resolves it over the air
    override void resolve_sender(ushort pan_id, ushort sender)
    {
        ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
        foreach (ref unk; mod_zb.unknown_nodes)
            if (unk.pan_id == pan_id && unk.id == sender)
                return;
        mod_zb.unknown_nodes.pushBack(ZigbeeProtocolModule.UnknownNode(iface, pan_id, sender));
        mod_zb.note_work();
    }

    override ushort pan_id() const pure
        => _aps.nwk.pan_id;

    override ushort node_id() const pure
        => _aps.nwk.address;

    override EUI64 eui() const pure
        => _aps.nwk.eui;

    override ubyte channel() const pure
        => _aps.nwk.channel;

    override ubyte mac_capabilities() const pure
        => _aps.nwk.capabilities;

    override ushort power_descriptor() const pure
        => 0xC110; // receiver on when idle, mains available and in use, level full

    override bool holds(const BaseObject foundation) const pure
        => _subscribed && _wpan.get is foundation;

private:

    ObjectRef!WpanInterface _wpan;
    bool _subscribed;
    ApsLayer* _aps;     // apart, since a class keeps an image of all its fields in flash

    void stop(bool radio)
    {
        if (!_subscribed)
            return;
        _wpan.unsubscribe(&wpan_state_change);
        _subscribed = false;
        _aps.stop(iface.network_up, radio);
    }

    void wpan_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.link_up || signal == StateSignal.online)
            return;
        stop(false);
        iface.restart();
    }

    void state_change(NwkState state)
    {
        if (state == NwkState.failed && iface.running)
            iface.restart_deferred();
    }

    void child(ushort address, EUI64 eui, ubyte capability, bool joined)
    {
        ZigbeeCoordinator coordinator = iface.coordinator;
        if (!coordinator)
            return;
        if (!joined)
            return coordinator.device_left(address, eui);

        NodeType type = capability & MacCapability.full_function ? NodeType.router
                      : capability & MacCapability.rx_on_when_idle ? NodeType.end_device : NodeType.sleepy_end_device;
        NodeMap* n = coordinator.device_joined(address, eui, node_id);
        coordinator.child_changed(address, eui, type, true);
        coordinator.request_node_desc(*n);
    }

    void sent(ubyte tag, MessageState state, ubyte counter)
    {
        if (state == MessageState.in_flight)
            return iface.tx_accepted(tag, counter);
        if (state == MessageState.complete)
            ++iface.if_status.tx_packets;
        else
            iface.tx_dropped();
        iface.tx_complete(tag, state);
    }

    void receive(ref const APSFrame aps, const(ubyte)[] payload, EUI64 src_eui)
    {
        StackPacket p;
        p.init!APSFrame(payload) = aps;
        iface.receive(p, src_eui);
    }
}


unittest
{
    static final class TestRadio : WpanInterface
    {
        enum type_name = "zigbee-backend-test-radio";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none) { super(collection_type_info!TestRadio, id, flags); }

        void start()
        {
            adopt_extended_address(EUI64(0x00, 0x12, 0x4B, 0x00, 0x0E, 0x0E, 0x0E, 0x0E));
            set_state(State.running);
        }

        void stop() { set_state(State.disabled); }

        override CompletionStatus startup() => CompletionStatus.complete;
        override int transmit(Packet* packet, MessageCallback callback = null, const(QueuePolicy)* queue_policy = null)
        {
            packet_free(packet);
            if (callback)
                callback(1, MessageState.complete);
            return 1;
        }
    }

    TestRadio radio = Collection!TestRadio().alloc("zigbee-backend-test-radio");
    Collection!TestRadio().add(radio);
    scope(exit)
    {
        radio.stop();
        Collection!TestRadio().remove(radio);
        free(radio);
    }
    ZigbeeInterface zigbee = Collection!ZigbeeInterface().alloc("zigbee-backend-test");
    Collection!ZigbeeInterface().add(zigbee);
    scope(exit)
    {
        Collection!ZigbeeInterface().remove(zigbee);
        free(zigbee);
    }
    ZigbeeCoordinator coordinator = alloc!ZigbeeCoordinator(CID(7));
    scope(exit) free(coordinator);
    assert(coordinator.iface(zigbee).succeeded);
    assert(coordinator.channel(25).succeeded);
    zigbee.router(coordinator);
    scope(exit) zigbee.router(null);
    NwkBackend backend = alloc!NwkBackend(zigbee, radio);
    scope(exit) backend.release();

    // a radio with no channel cannot run, so the coordinator's reaches it first
    assert(radio.channel == 0 && !radio.running);
    assert(backend.startup() == CompletionStatus.continue_);
    assert(radio.channel == 25 && !backend.holds(radio));

    radio.start();
    assert(backend.startup() == CompletionStatus.complete);
    assert(backend.holds(radio) && backend.node_id == 0x0000 && backend.channel == 25 && coordinator.channel == 25);
    assert(radio.pan_id == backend.pan_id && radio.short_address == 0x0000);

    ZigbeeProtocolModule* mod_zb = get_module!ZigbeeProtocolModule;
    mod_zb.detach_node(backend.pan_id, backend.node_id);
    mod_zb.nodes_by_eui.remove(backend.eui);
    backend.detach();
    assert(!backend.holds(radio));
}
