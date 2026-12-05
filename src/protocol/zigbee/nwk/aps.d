module protocol.zigbee.nwk.aps;

version (zigbee_nwk):

import urt.array;
import urt.endian;
import urt.log;
import urt.rand;
import urt.time;

import manager;

import protocol.zigbee : ZigbeeResult;
import protocol.zigbee.aps;
import protocol.zigbee.nwk.frame;
import protocol.zigbee.nwk.layer;
import protocol.zigbee.nwk.mac;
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
    alias StateHandler = NwkLayer.StateHandler;
    alias ChildHandler = void delegate(ushort address, EUI64 eui, ubyte capability, bool joined) nothrow @nogc;

    enum size_t max_frame = mac_max_frame - mac_data_header - NwkLayer.data_overhead;

    @disable this(this);

    NwkLayer nwk;

    void start(WpanInterface wpan, EUI64 pan, ushort pan_id, NwkRole role, ReceiveHandler on_receive, SentHandler on_sent, StateHandler on_state, ChildHandler on_child)
    {
        _on_receive = on_receive;
        _on_sent = on_sent;
        _on_state = on_state;
        _on_child = on_child;
        _counter = cast(ubyte)rand();
        _link_key = default_link_key;
        _coordinator = role == NwkRole.coordinator;
        nwk.start(wpan, pan, pan_id, role, &on_nwk_data, &on_nwk_sent, &on_nwk_state, &on_nwk_child);
    }

    void stop(bool leave, bool radio = true)
    {
        nwk.stop(leave, radio);
        if (_timer_armed)
        {
            g_app.cancel(&on_timer);
            _timer_armed = false;
        }
        _pending.clear();
        _seen[] = Seen();
        _trust_center = EUI64();
        _trust_center_counter = 0;
        _trust_center_known = false;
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

        Pending* p = find_pending(0);
        if (!p)
        {
            _pending.pushBack(Pending());
            p = &_pending[$ - 1];
        }
        ptrdiff_t header = aps.format_aps_frame(p.frame[]);
        if (header < 0 || header + data.length > max_frame)
            return ZigbeeResult.insufficient_buffer;
        p.frame[header .. header + data.length] = data[];
        p.length = cast(ubyte)(header + data.length);
        p.dst = aps.delivery_mode == APSDeliveryMode.group ? nwk_broadcast_rx_on : aps.dst;
        p.counter = aps.counter;
        p.retries = 0;
        p.acked = false;
        p.wait_ack = aps.ack_request;
        p.deadline = MonoTime();

        p.tag = tag;
        if (p.dst == nwk.address)
        {
            p.deadline = getTime();
            arm();
            return ZigbeeResult.success;
        }
        if (!nwk.send(p.dst, NwkFrameType.data, p.frame[0 .. p.length], tag))
        {
            p.tag = 0;
            return ZigbeeResult.failed;
        }
        return ZigbeeResult.success;
    }

    void cancel(ubyte tag)
    {
        if (Pending* p = find_pending(tag))
            p.tag = 0;
    }

private:

    enum ack_retries = 3;
    enum Duration ack_wait = 1600.msecs;
    enum Duration duplicate_window = 8.seconds;

    struct Pending
    {
        MonoTime deadline;
        ushort dst;
        ubyte tag;          // 0 marks a free slot; the interface never issues it
        ubyte counter;
        ubyte length;
        ubyte retries;
        bool acked;
        bool wait_ack;
        ubyte[max_frame] frame;
    }

    struct Seen
    {
        MonoTime expiry;
        ushort src;
        ubyte counter;
    }

    ReceiveHandler _on_receive;
    SentHandler _on_sent;
    StateHandler _on_state;
    ChildHandler _on_child;

    MonoTime _timer_at;
    EUI64 _trust_center;
    uint _trust_center_counter;
    ubyte[16] _link_key;
    ubyte _counter;
    bool _trust_center_known;
    bool _timer_armed;
    bool _coordinator;

    Seen[16] _seen;
    Array!Pending _pending;

    Pending* find_pending(ubyte tag)
    {
        foreach (ref p; _pending[])
        {
            if (p.tag == tag)
                return &p;
        }
        return null;
    }

    void complete(Pending* p, MessageState state)
    {
        ubyte tag = p.tag;
        p.tag = 0;
        p.deadline = MonoTime();
        _on_sent(tag, state, p.counter);
    }

    void arm()
    {
        // a unittest has no loop: it steps the deadlines by hand
        version (unittest)
            if (!g_app)
                return;
        MonoTime next;
        foreach (ref p; _pending[])
        {
            if (p.tag != 0 && p.deadline != MonoTime() && (next == MonoTime() || p.deadline < next))
                next = p.deadline;
        }
        if (_timer_armed)
        {
            if (_timer_at == next)
                return;
            g_app.cancel(&on_timer);
            _timer_armed = false;
        }
        if (next != MonoTime())
        {
            g_app.schedule(next, &on_timer);
            _timer_at = next;
            _timer_armed = true;
        }
    }

    void on_timer(MonoTime)
    {
        _timer_armed = false;
        MonoTime now = getTime();
        foreach (i; 0 .. _pending.length)
        {
            Pending* p = &_pending[i];
            if (p.tag == 0 || p.deadline == MonoTime() || now < p.deadline)
                continue;
            p.deadline = MonoTime();
            if (p.dst == nwk.address)
            {
                loop_back(*p);
                continue;
            }
            if (p.retries++ >= ack_retries || !nwk.send(p.dst, NwkFrameType.data, p.frame[0 .. p.length], p.tag))
                complete(p, MessageState.delivery_failed);
        }
        arm();
    }

    // a frame to ourselves never reaches the radio; it is delivered from the timer so the sender has returned first
    void loop_back(ref Pending p)
    {
        Pending own = p;
        p.tag = 0;
        _on_sent(own.tag, MessageState.in_flight, own.counter);
        APSFrame aps;
        ptrdiff_t header = parse_aps_frame(own.frame[0 .. own.length], aps);
        aps.pan_id = nwk.pan_id;
        aps.src = aps.dst = nwk.address;
        aps.last_hop_lqi = 255;
        deliver(aps, own.frame[header .. own.length], nwk.eui);
        _on_sent(own.tag, MessageState.complete, own.counter);
    }

    void deliver(ref APSFrame aps, const(ubyte)[] content, EUI64 src_eui)
    {
        // nothing below us answers ZDO, so every request is ours to answer
        if (aps.dst_endpoint == 0 && !(aps.cluster_id & 0x8000))
            aps.flags |= APSFlags.zdo_response_required;
        _on_receive(aps, content, src_eui);
    }

    void on_nwk_state(NwkState state)
    {
        if (state == NwkState.up)
        {
            if (_coordinator)
            {
                _trust_center = nwk.eui;
                _trust_center_known = true;
                _trust_center_counter = nwk.key_transport_start;
            }
            else
                announce();
        }
        _on_state(state);
    }

    // the coordinator is the trust center: a device that has just associated is handed the network key before anyone is told of it
    void on_nwk_child(ushort address, EUI64 eui, ubyte capability, NwkLayer.ChildEvent event)
    {
        if (event == NwkLayer.ChildEvent.keying)
            return transport_network_key(address, eui);
        _on_child(address, eui, capability, event == NwkLayer.ChildEvent.joined);
    }

    void transport_network_key(ushort address, ref const EUI64 eui)
    {
        // an exhausted counter refuses the child rather than repeat a nonce
        if (_trust_center_counter == uint.max)
            return nwk.send_key(address, null);
        ubyte[54] command = void;
        command[0] = 0x21;
        command[1] = _counter++;
        AuxHeader aux;
        aux.control = 0x20 | (SecurityKeyId.key_transport << 3);
        aux.frame_counter = _trust_center_counter++;
        aux.source = nwk.eui.b;
        size_t security = aux.format(command[2 .. $]);
        size_t body = 2 + security;
        command[body] = APSCommand.transport_key;
        command[body + 1] = APSKeyType.network;
        command[body + 2 .. body + 18] = nwk.network_key(command[body + 18]);
        command[body + 19 .. body + 27] = eui.b;
        command[body + 27 .. body + 35] = nwk.eui.b;
        ubyte[16] key = derive_key(_link_key, SecurityKeyId.key_transport);
        size_t length = secure_frame(key, command[0 .. body + 35 + mic_length], 2, body, 35, aux);
        nwk.send_key(address, command[0 .. length]);
    }

    void announce()
    {
        APSFrame aps;
        aps.type = APSFrameType.data;
        aps.delivery_mode = APSDeliveryMode.broadcast;
        aps.cluster_id = ZDOCluster.device_annce;
        aps.counter = _counter++;

        ubyte[8 + 12] frame = void;
        ptrdiff_t header = aps.format_aps_frame(frame[]);
        frame[header] = cast(ubyte)rand();
        frame[header + 1 .. header + 3] = nwk.address.nativeToLittleEndian;
        frame[header + 3 .. header + 11] = nwk.eui.b;
        frame[header + 11] = nwk.capabilities;
        nwk.send(nwk_broadcast_rx_on, NwkFrameType.data, frame[0 .. header + 12], 0);
    }

    void on_nwk_sent(ubyte tag, bool delivered)
    {
        Pending* p = find_pending(tag);
        if (!p)
            return;
        if (delivered && p.retries == 0)
        {
            _on_sent(tag, MessageState.in_flight, p.counter);
            p = find_pending(tag);
            if (!p)
                return;
        }
        if (p.acked || !p.wait_ack)
            complete(p, p.acked || delivered ? MessageState.complete : MessageState.failed);
        else
        {
            p.deadline = getTime() + ack_wait;
            arm();
        }
    }

    void on_nwk_data(ref const NwkHeader hdr, const(ubyte)[] payload, bool secured, ubyte lqi, byte rssi)
    {
        APSFrame aps;
        ptrdiff_t header = parse_aps_frame(payload, aps);
        if (header < 0)
            return;
        aps.pan_id = nwk.pan_id;
        aps.src = hdr.src;
        if (aps.delivery_mode != APSDeliveryMode.group)
            aps.dst = hdr.dst;
        aps.last_hop_lqi = lqi;
        aps.last_hop_rssi = rssi;

        ubyte[max_frame + 32] plain = void;
        const(ubyte)[] content = payload[header .. $];
        if (aps.security)
        {
            if (payload.length > plain.length)
                return;
            plain[0 .. payload.length] = payload[];
            ptrdiff_t length = unsecure(plain[0 .. payload.length], header, content);
            if (length < 0)
                return;
        }

        final switch (aps.type)
        {
            case APSFrameType.command:
                on_command(content, secured, aps.security);
                // after the command, so a transport key we were waiting on can secure its own acknowledgement
                if (aps.delivery_mode == APSDeliveryMode.unicast && aps.ack_request && (secured || aps.security))
                    acknowledge(aps);
                break;

            case APSFrameType.ack:
                if (!secured)
                    break;
                foreach (ref p; _pending[])
                {
                    if (p.tag == 0 || !p.wait_ack || p.dst != aps.src || p.counter != aps.counter || !acknowledges(aps, p))
                        continue;
                    // the acknowledgement can overtake the radio's own completion
                    if (p.deadline == MonoTime())
                        p.acked = true;
                    else
                    {
                        complete(&p, MessageState.complete);
                        arm();
                    }
                    break;
                }
                break;

            case APSFrameType.data:
            {
                if (!secured)
                    break;
                bool unicast = aps.delivery_mode == APSDeliveryMode.unicast;
                if (aps.fragmentation != APSFragmentation.none)
                {
                    log_warningf("zigbee.aps", "TODO: fragmented APS frame from {0,04x} dropped", aps.src);
                    break;
                }
                if (unicast && aps.ack_request)
                    acknowledge(aps);
                if (unicast && !note_fresh(aps.src, aps.counter))
                    break;
                deliver(aps, content, hdr.has_src_eui ? hdr.src_eui : EUI64());
                break;
            }

            case APSFrameType.inter_pan:
                break;
        }
    }

    // frame is [APS header | aux | payload | MIC]; on success content is the decrypted payload inside it
    ptrdiff_t unsecure(ubyte[] frame, size_t header, out const(ubyte)[] content)
    {
        AuxHeader aux;
        size_t security = aux.parse(frame[header .. $]);
        if (security == 0 || aux.key_id == SecurityKeyId.network)
            return -1;
        // without a source in the frame, the nonce is built from the trust center we already know
        if (!aux.extended_nonce)
        {
            if (!_trust_center_known)
                return -1;
            aux.source = _trust_center.b;
        }
        if (aux.frame_counter == uint.max || (_trust_center_known && aux.source == _trust_center.b && aux.frame_counter < _trust_center_counter))
            return -1;

        ubyte[16] key = derive_key(_link_key, aux.key_id);
        ptrdiff_t length = unsecure_frame(key, frame, header, header + security, aux);
        if (length < 0)
            return -1;
        if (_trust_center_known && aux.source == _trust_center.b)
            _trust_center_counter = aux.frame_counter + 1;
        content = frame[header + security .. header + security + length];
        return length;
    }

    void on_command(const(ubyte)[] payload, bool nwk_secured, bool aps_secured)
    {
        if (payload.length < 1)
            return;
        switch (payload[0])
        {
            case APSCommand.transport_key:
                // the only frame accepted without network security, and then only under the link key
                if (_coordinator || !aps_secured || payload.length < 2)
                    break;
                if (payload[1] == APSKeyType.network && payload.length >= 35)
                {
                    EUI64 dst = EUI64(payload[19 .. 27][0 .. 8]);
                    if (dst != nwk.eui && dst != EUI64())
                        break;
                    if (_trust_center_known && payload[27 .. 35] != _trust_center.b[])
                        break;
                    _trust_center.b = payload[27 .. 35];
                    _trust_center_known = true;
                    ubyte[16] key = payload[2 .. 18];
                    nwk.set_network_key(key, payload[18]);
                }
                else if (payload[1] == APSKeyType.trust_center_link && payload.length >= 34 && nwk_secured)
                    _link_key = payload[2 .. 18];
                break;

            case APSCommand.switch_key:
                if (!_coordinator && nwk_secured && payload.length >= 2)
                    nwk.switch_key(payload[1]);
                break;

            default:
                if (nwk_secured)
                    log_debugf("zigbee.aps", "TODO: APS command {0,02x} is not handled", payload[0]);
                break;
        }
    }

    void acknowledge(ref const APSFrame aps)
    {
        APSFrame ack;
        ack.type = APSFrameType.ack;
        ack.counter = aps.counter;
        if (aps.type == APSFrameType.command)
            ack.flags = APSFlags.command_ack;
        else
        {
            ack.dst_endpoint = aps.src_endpoint;
            ack.src_endpoint = aps.dst_endpoint;
            ack.cluster_id = aps.cluster_id;
            ack.profile_id = aps.profile_id;
            if (aps.flags & APSFlags.extended_header)
                ack.flags = APSFlags.extended_header;
        }

        ubyte[9] frame = void;
        ptrdiff_t length = ack.format_aps_frame(frame[]);
        nwk.send(aps.src, NwkFrameType.data, frame[0 .. length], 0);
    }

    static bool acknowledges(ref const APSFrame ack, ref const Pending p)
    {
        APSFrame sent;
        if (parse_aps_frame(p.frame[0 .. p.length], sent) < 0)
            return false;
        return !(ack.flags & APSFlags.command_ack) && ack.cluster_id == sent.cluster_id && ack.profile_id == sent.profile_id
            && ack.src_endpoint == sent.dst_endpoint && ack.dst_endpoint == sent.src_endpoint;
    }

    bool note_fresh(ushort src, ubyte counter)
    {
        MonoTime now = getTime();
        Seen* slot = &_seen[0];
        foreach (ref s; _seen)
        {
            if (s.expiry > now && s.src == src && s.counter == counter)
                return false;
            if (s.expiry < slot.expiry)
                slot = &s;
        }
        *slot = Seen(now + duplicate_window, src, counter);
        return true;
    }
}
