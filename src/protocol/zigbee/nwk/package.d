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
    }

    override void release()
    {
        free(this);
    }

    override inout(BaseObject) foundation() inout pure
        => _wpan.get;

    override CompletionStatus startup()
    {
        WpanInterface wpan = _wpan.get;
        if (!wpan || !wpan.running)
            return CompletionStatus.continue_;

        if (!_subscribed)
        {
            foreach (ZigbeeInterface other; Collection!ZigbeeInterface().values)
            {
                if (other !is iface && other.holds(wpan))
                {
                    iface.log.error("wpan ", wpan.name, " already carries the network of ", other.name);
                    return CompletionStatus.error;
                }
            }
            wpan.subscribe(&wpan_state_change);
            _subscribed = true;
            ZigbeeCoordinator coordinator = iface.coordinator;
            if (!coordinator)
                _aps.start(wpan, iface.extended_pan_id, wpan_broadcast_pan, iface.is_router ? NwkRole.router : NwkRole.end_device, &receive, &sent, &state_change, &child);
            else
            {
                if (coordinator.configured_channel != 0xFF)
                    wpan.channel = coordinator.configured_channel;
                _aps.start(wpan, coordinator.pan_eui, coordinator.pan_id, NwkRole.coordinator, &receive, &sent, &state_change, &child);
            }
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
        get_module!ZigbeeProtocolModule.discover_node(iface, pan_id, sender);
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

    override bool holds(const BaseObject foundation) const pure
        => _subscribed && _wpan.get is foundation;

private:

    ObjectRef!WpanInterface _wpan;
    bool _subscribed;
    ApsLayer _aps;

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
