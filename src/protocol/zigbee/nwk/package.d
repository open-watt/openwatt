module protocol.zigbee.nwk;

version (zigbee_nwk):

import urt.mem;

import manager;
import manager.base;
import manager.collection;

import protocol.zigbee;
import protocol.zigbee.aps;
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
                    iface.log.error("the wpan interface already carries another network");
                    return CompletionStatus.error;
                }
            }
            wpan.subscribe(&wpan_state_change);
            _subscribed = true;
            _aps.start(wpan, iface.extended_pan_id, iface.is_router ? NwkRole.router : NwkRole.end_device, &receive, &sent, &state_change);
        }

        if (_aps.nwk.state == NwkState.failed)
        {
            stop(true);
            return CompletionStatus.error;
        }
        if (_aps.nwk.state != NwkState.up)
            return CompletionStatus.continue_;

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
