module protocol.zigbee.nwk.aps;

version (zigbee_nwk):

import urt.log;
import urt.mem : memzero;
import urt.rand;

import protocol.zigbee : ZigbeeResult;
import protocol.zigbee.aps;
import protocol.zigbee.nwk.frame;
import protocol.zigbee.nwk.layer;
import protocol.zigbee.nwk.mac;
import protocol.zigbee.nwk.routing;
import protocol.zigbee.nwk.security;
import protocol.zigbee.zdo : ZDOCluster;

import router.iface : MessageState;
import router.iface.mac;
import router.iface.wpan;

nothrow @nogc:


enum APSCommand : ubyte
{
    transport_key = 0x05,
    update_device = 0x06,
    remove_device = 0x07,
    request_key = 0x08,
    switch_key = 0x09,
    tunnel = 0x0E,
    verify_key = 0x0F,
    confirm_key = 0x10,
}

enum APSKeyType : ubyte
{
    network = 0x01,
    application_link = 0x03,
    trust_center_link = 0x04,
}

// the APS data service over our own NWK: what an NCP otherwise does between an APS payload and the air
struct ApsLayer
{
nothrow @nogc:

    alias ReceiveHandler = void delegate(ref const APSFrame aps, const(ubyte)[] payload, EUI64 src_eui) nothrow @nogc;
    alias SentHandler = void delegate(ubyte tag, MessageState state, ubyte counter) nothrow @nogc;
    alias StateHandler = void delegate(NwkState state) nothrow @nogc;
    alias ChildHandler = void delegate(ushort address, EUI64 eui, ubyte capability, bool joined) nothrow @nogc;

    @disable this(this);

    ref inout(NwkLayer) nwk() inout return pure
        => _nwk;

    void start(WpanInterface wpan, EUI64 pan, ushort pan_id, NwkRole role, ReceiveHandler on_receive, SentHandler on_sent, StateHandler on_state, ChildHandler on_child)
    {
        _on_receive = on_receive;
        _on_sent = on_sent;
        _on_state = on_state;
        _on_child = on_child;
        _counter = cast(ubyte)rand();
        _link_key = default_link_key;
        _trust_center_known = false;
        nwk.start(&this, wpan, pan, pan_id, role);
    }

    void stop(bool leave, bool radio = true)
    {
        nwk.stop(leave, radio);
    }

    ZigbeeResult send(ubyte tag, ref const APSFrame hdr, const(ubyte)[] data)
    {
        if (nwk.state != NwkState.up)
            return ZigbeeResult.no_network;
        // TODO: fragmentation, and data secured with a link key
        if (hdr.type != APSFrameType.data || hdr.fragmentation != APSFragmentation.none || hdr.security)
            return ZigbeeResult.unsupported;

        APSFrame aps = hdr;
        aps.counter = _counter++;
        aps.ack_request = hdr.delivery_mode == APSDeliveryMode.unicast;
        ushort dst = hdr.delivery_mode == APSDeliveryMode.group ? nwk_broadcast_rx_on : hdr.dst;

        Frame* f = compose(dst, null, tag);
        if (!f)
            return ZigbeeResult.failed;
        ubyte[] body = f.data[NwkLayer.data_payload .. $ - mic_length];
        ptrdiff_t header = aps.format_aps_frame(body);
        if (header < 0 || header + data.length > body.length)
        {
            f.wait = Wait.none;
            return ZigbeeResult.insufficient_buffer;
        }
        put(&body[header], data.ptr, data.length);
        f.length += header + data.length;
        f.counter = aps.counter;

        // a frame to ourselves never reaches the radio; it is delivered from the timer so the sender has returned first
        if (dst == nwk.address)
            nwk.hold(f, Wait.self, 0);
        else
            nwk.dispatch(f);
        nwk.arm();
        return ZigbeeResult.success;
    }

    void cancel(ubyte tag)
    {
        nwk.cancel(tag);
    }

package:

    enum ack_retries = 3;
    enum uint ack_wait = 1_600; // milliseconds

    void become_trust_center(ref const EUI64 eui, uint counter)
    {
        _trust_center = eui;
        _trust_center_known = true;
        _trust_center_counter = counter;
    }

    void state_changed(NwkState state)
    {
        if (state == NwkState.up && nwk.address != 0x0000)
            announce();
        _on_state(state);
    }

    void child(ref const Node n, bool joined)
    {
        _on_child(n.address, n.eui, n.capability, joined);
    }

    // the coordinator is the trust center: a device that has just associated is handed the network key before anyone is
    // told of it, in the one frame that travels without network security
    void send_network_key(ref Node n, ubyte index)
    {
        // an exhausted counter refuses the child rather than repeat a nonce
        Frame* f = _trust_center_counter == uint.max ? null
                 : nwk.compose(NwkControl.version_ | NwkControl.discover_route, n.address, nwk_max_radius, null, TxKind.key, index);
        if (!f)
            return nwk.key_sent(n, false);

        enum aux = 2, text = aux + 13, length = text + 35 + mic_length;
        ubyte* p = &f.data[mac_data_header + NwkField.end];
        ubyte[] frame = p[0 .. length];
        f.length += length;
        p[0] = 0x21;
        p[1] = _counter++;
        p[2] = aux_key_transport;
        p = put(put32(p + 3, _trust_center_counter++), nwk._eui.b.ptr, 8);
        p[0] = APSCommand.transport_key;
        p[1] = APSKeyType.network;
        p = put(p + 2, nwk.network_key.key.ptr, 16);
        *p = nwk.network_key.sequence;
        put(put(p + 1, n.eui.b.ptr, 8), nwk._eui.b.ptr, 8);

        ubyte[16] key = void;
        derive_key(key, _link_key, SecurityKeyId.key_transport);
        crypt(key, frame, aux, text, nwk._eui.b.ptr, false);
        nwk.dispatch(f);
    }

    // the network layer has done what it can with a frame of ours
    void sent(Frame* f, bool delivered)
    {
        if (delivered && f.retries == 0 && !accepted(f))
            return;
        if (!f.tag)
            f.wait = Wait.none;
        else if (f.acked || !(f.data[NwkLayer.data_payload] & 0x40))
            complete(f, f.acked || delivered ? MessageState.complete : MessageState.failed);
        else
            nwk.hold(f, Wait.ack, ack_wait);
    }

    void retry(Frame* f)
    {
        if (f.retries++ >= ack_retries || nwk.state != NwkState.up)
            return complete(f, MessageState.delivery_failed);
        nwk.renew(f);
        nwk.dispatch(f);
    }

    void loop_back(Frame* f)
    {
        ubyte session = nwk._sessions;
        f.wait = Wait.building;
        if (!accepted(f))
            return;
        // the sender may cancel it from any of these calls
        if (!f.tag)
        {
            f.wait = Wait.none;
            return;
        }
        Received r;
        r.dst = r.src = nwk.address;
        r.lqi = 255;
        const(ubyte)[] payload = f.data[NwkLayer.data_payload .. f.length - mic_length];
        APSFrame aps;
        deliver(aps, payload[parse_aps_frame(payload, aps) .. $], r, nwk._eui.b.ptr);
        if (nwk._sessions != session)
            return;
        if (f.tag)
            complete(f, MessageState.complete);
        else
            f.wait = Wait.none;
    }

    void receive(ref Received r)
    {
        APSFrame aps;
        ptrdiff_t header = parse_aps_frame(r.payload, aps);
        if (header < 0)
            return;
        ubyte[] content = r.payload[header .. $];
        if (aps.security)
        {
            content = unsecure(r.payload, header);
            if (!content.ptr)
                return;
        }
        bool unicast = aps.delivery_mode == APSDeliveryMode.unicast;
        ubyte session = nwk._sessions;

        if (aps.type == APSFrameType.command)
        {
            on_command(content, r.sender !is null, aps.security);
            // after the command, so a transport key we were waiting on can secure its own acknowledgement
            if (unicast && aps.ack_request && (r.sender || aps.security) && nwk._sessions == session)
                acknowledge(r);
        }
        else if (!r.sender)
            return;
        else if (aps.type == APSFrameType.ack)
            on_ack(r);
        else if (aps.fragmentation != APSFragmentation.none)
            report(Severity.warning, "TODO: fragmented APS frame from {0,04x} dropped", r.src);
        else
        {
            if (unicast && aps.ack_request)
                acknowledge(r);
            if (unicast && !nwk.fresh((2 << 24) | (r.src << 8) | aps.counter))
                return;
            uint control = get16(r.nwk.ptr);
            deliver(aps, content, r, control & NwkControl.src_eui ? &r.nwk[control & NwkControl.dst_eui ? NwkField.end + 8 : NwkField.end] : null);
        }
    }

private:

    ReceiveHandler _on_receive;
    SentHandler _on_sent;
    StateHandler _on_state;
    ChildHandler _on_child;

    EUI64 _trust_center;            // on-air order
    uint _trust_center_counter;
    ubyte[16] _link_key;
    ubyte _counter;
    bool _trust_center_known;

    NwkLayer _nwk;                  // last, so that what comes before it stays in reach of a short offset

    static assert(__traits(isZeroInit, ApsLayer));

    Frame* compose(ushort dst, const(ubyte)[] payload, ubyte tag)
        => nwk.compose(is_nwk_broadcast(dst) ? NwkLayer.data_control : NwkLayer.data_control | NwkControl.discover_route, dst, nwk_max_radius, payload, TxKind.frame, tag);

    // reports a frame as accepted; false if whoever heard of it ended the session, and the frame with it
    bool accepted(const(Frame)* f)
    {
        ubyte session = nwk._sessions;
        _on_sent(f.tag, MessageState.in_flight, f.counter);
        return nwk._sessions == session;
    }

    void complete(Frame* f, MessageState state)
    {
        f.wait = Wait.none;
        _on_sent(f.tag, state, f.counter);
    }

    void deliver(ref APSFrame aps, const(ubyte)[] content, ref const Received r, const(ubyte)* src_eui)
    {
        aps.pan_id = nwk.pan_id;
        aps.src = r.src;
        if (aps.delivery_mode != APSDeliveryMode.group)
            aps.dst = r.dst;
        aps.last_hop_lqi = r.lqi;
        aps.last_hop_rssi = r.rssi;
        // nothing below us answers ZDO, so every request is ours to answer
        if (aps.dst_endpoint == 0 && !(aps.cluster_id & 0x8000))
            aps.flags |= APSFlags.zdo_response_required;
        EUI64 eui;
        if (src_eui)
            put(eui.b.ptr, src_eui, 8);
        _on_receive(aps, content, eui);
    }

    void announce()
    {
        ubyte[20] frame = 0;
        frame[0] = APSDeliveryMode.broadcast << 2;
        frame[2] = ZDOCluster.device_annce;
        frame[7] = _counter++;
        frame[8] = cast(ubyte)rand();
        *put(put16(&frame[9], nwk.address), nwk._eui.b.ptr, 8) = nwk.capabilities;
        send_plain(nwk_broadcast_rx_on, frame[]);
    }

    void send_plain(ushort dst, const(ubyte)[] payload)
    {
        if (Frame* f = compose(dst, payload, 0))
            nwk.dispatch(f);
    }

    // a data frame's acknowledgement is its own header with the endpoints exchanged
    void acknowledge(ref const Received r)
    {
        ubyte[9] ack = void;
        const(ubyte)* p = r.payload.ptr;
        size_t length = 2;
        if ((p[0] & 3) == APSFrameType.command)
        {
            ack[0] = 0x12;
            ack[1] = p[1];
        }
        else
        {
            put(ack.ptr, p, 8);
            ack[0] = (p[0] & 0x80) | APSFrameType.ack;
            ack[1] = p[6];
            ack[6] = p[1];
            ack[8] = 0;
            length = p[0] & 0x80 ? 9 : 8;
        }
        send_plain(r.src, ack[0 .. length]);
    }

    void on_ack(ref const Received r)
    {
        const(ubyte)* ack = r.payload.ptr;
        if (ack[0] & 0x10)
            return;
        foreach (ref f; nwk._frames)
        {
            const(ubyte)* p = &f.data[NwkLayer.data_payload];
            if (f.wait < Wait.turn || f.kind != TxKind.frame || !f.tag || !(*p & 0x40) || f.dst != r.src || p[7] != ack[7])
                continue;
            if (p[1] != ack[6] || p[6] != ack[1] || get32(p + 2) != get32(ack + 2))
                continue;
            // the acknowledgement can overtake the radio's own completion
            if (&f is nwk._sending)
                f.acked = true;
            else
                complete(&f, MessageState.complete);
            return;
        }
    }

    // frame is [APS header | aux | payload | MIC]; returns the payload decrypted in place, or null
    ubyte[] unsecure(ubyte[] frame, size_t aux)
    {
        ubyte* p = frame.ptr + aux;
        size_t text = aux + AuxField.source;
        if (frame.length < text + mic_length)
            return null;
        // without a source in the frame, the nonce is built from the trust center we already know
        const(ubyte)* source = _trust_center.b.ptr;
        bool known = _trust_center_known;
        if (*p & aux_has_source)
        {
            source = p + AuxField.source;
            text += 8;
            if (frame.length < text + mic_length)
                return null;
            known = known && same(source, _trust_center.b.ptr);
        }
        else if (!known)
            return null;
        uint counter = get32(p + AuxField.counter);
        SecurityKeyId id = cast(SecurityKeyId)((*p >> 3) & 3);
        if (id == SecurityKeyId.network || counter == uint.max || (known && counter < _trust_center_counter))
            return null;

        ubyte[16] key = void;
        derive_key(key, _link_key, id);
        if (!crypt(key, frame, aux, text, source, true))
            return null;
        if (known)
            _trust_center_counter = counter + 1;
        return frame[text .. $ - mic_length];
    }

    void on_command(const(ubyte)[] payload, bool nwk_secured, bool aps_secured)
    {
        if (payload.length < 2)
            return;
        bool coordinator = nwk.address == 0x0000;
        if (payload[0] == APSCommand.transport_key)
        {
            // the only frame accepted without network security, and then only under the link key
            if (coordinator || !aps_secured)
                return;
            if (payload[1] == APSKeyType.network && payload.length >= 35)
            {
                static immutable ubyte[8] anyone;
                const(ubyte)* dst = &payload[19], center = &payload[27];
                if (!same(dst, nwk._eui.b.ptr) && !same(dst, anyone.ptr))
                    return;
                if (_trust_center_known && !same(center, _trust_center.b.ptr))
                    return;
                if (!_trust_center_known)
                {
                    put(_trust_center.b.ptr, center, 8);
                    _trust_center_known = true;
                    _trust_center_counter = 0;
                }
                nwk.set_network_key(&payload[2], payload[18]);
            }
            else if (payload[1] == APSKeyType.trust_center_link && payload.length >= 34 && nwk_secured)
                put(_link_key.ptr, &payload[2], 16);
        }
        else if (!nwk_secured)
            return;
        else if (payload[0] == APSCommand.switch_key)
        {
            if (!coordinator)
                nwk.switch_key(payload[1]);
        }
        else
            report(Severity.debug_, "TODO: APS command {0,02x} is not handled", payload[0]);
    }
}
