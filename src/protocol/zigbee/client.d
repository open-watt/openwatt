module protocol.zigbee.client;

version (zigbee):

import urt.array;
import urt.async;
import urt.endian;
import urt.fibre;
import urt.lifetime;
import urt.log;
import urt.mem.freelist;
import urt.mem.temp : tstring, tconcat;
import urt.result;
import urt.time;
import urt.string;
import urt.util : InPlace, Default;

import manager;
import manager.collection;

import protocol.zigbee;
import protocol.zigbee.aps;
import protocol.zigbee.zcl;
import protocol.zigbee.zdo;

import router.iface;
import router.iface.packet;
import protocol.zigbee.iface;

version = DebugZigbee;

nothrow @nogc:

enum Duration zigbee_response_timeout = 2.seconds;
// A parent's indirect queue may deliver after the NCP reports delivery failure.
enum Duration zigbee_indirect_grace = 4.seconds;
// Activity bounds an existing request to one final round trip.
enum Duration zigbee_awake_grace = 300.msecs;
enum Duration zigbee_delivery_deadline = 200.msecs;


alias ZigbeeMessageHandler = void delegate(ref const APSFrame header, const(void)[] message, MonoTime timestamp) nothrow @nogc;
alias ZDOResponseHandler = void delegate(ZigbeeResult result, ZDOStatus status, const(ubyte)[] message, void* user_data) nothrow @nogc;
alias ZCLResponseHandler = void delegate(ZigbeeResult result, const ZCLHeader* hdr, const(ubyte)[] message, void* user_data) nothrow @nogc;

enum ZDOReply : ubyte
{
    ncp,
    sent,
    intentionally_none,
    impossible,
}

struct ZDOResponse
{
    ZDOStatus status;
    Array!ubyte message;
}

struct ZCLResponse
{
    ZCLHeader hdr;
    Array!ubyte message;
}


class ZigbeeNode : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("interface", iface),
                                 Prop!("is-router", is_router),
                                 Prop!("is-coordinator", is_coordinator),
                                 Prop!("eui", eui),
                                 Prop!("node-id", node_id));
nothrow @nogc:

    ~this() {}

    enum type_name = "zb-node";
    enum path = "/protocol/zigbee/node";
    enum collection_id = CollectionType.zigbee;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        this(collection_type_info!ZigbeeNode, id, flags);
    }

    // Properties...

    final inout(BaseInterface) iface() inout pure // TODO: should return zigbee interface?
        => _interface.get;
    StringResult iface(BaseInterface value)
    {
        if (!value)
            return StringResult("interface cannot be null");
        if (_interface.get is value)
            return StringResult.success;
        release_interface();
        _interface = value;
        mark_set!(typeof(this), "interface")();
        restart();
        return StringResult.success;
    }

    final EUI64 eui() const pure
        => _eui;

    final ushort node_id() const pure
        => _node_id;

    bool is_router() const pure
        => false;

    bool is_coordinator() const pure
        => false;

    // API...

    final int send_message(ushort dst, ubyte dst_endpoint, ubyte src_endpoint, ushort profile_id, ushort cluster_id, const(void)[] message, PCP pcp = PCP.be, bool group = false)
        => send_message(dst, dst_endpoint, src_endpoint, profile_id, cluster_id, message, null, pcp, group);

    final int send_message(EUI64 eui, ubyte dst_endpoint, ubyte src_endpoint, ushort profile_id, ushort cluster, const(void)[] message, PCP pcp = PCP.be)
    {
        if (!running)
            return -1;
        if (eui.is_zigbee_broadcast)
            return send_message(0xFF00 | eui.b[7], dst_endpoint, src_endpoint, profile_id, cluster, message, pcp);
        else if (eui.is_zigbee_multicast)
            return send_message(cast(ushort)((eui.b[6] << 8) | eui.b[7]), dst_endpoint, src_endpoint, profile_id, cluster, message, pcp, true);

        NodeMap* n = get_module!ZigbeeProtocolModule.find_node(eui);
        if (!n)
        {
            log.warningf("Zigbee: cannot send to unknown EUI {0}", eui);
            return -1;
        }
        return send_message(n.id, dst_endpoint, src_endpoint, profile_id, cluster, message, pcp);
    }

    final int send_message(ushort dst, ubyte dst_endpoint, ubyte src_endpoint, ushort profile_id,
        ushort cluster_id, const(void)[] message, MessageCallback progress_callback,
        PCP pcp = PCP.be, bool group = false, Duration deadline = Duration.zero,
        PCP urgent_pcp = PCP.ic)
    {
        if (!running)
            return -1;

        if (message.length > 256)
            return -1;

        StackPacket p;
        ref aps = p.init!APSFrame(message);

        aps.type = APSFrameType.data;
        aps.dst = dst;
        if (dst >= 0xFFFB)
            aps.delivery_mode = APSDeliveryMode.broadcast;
        else
            aps.delivery_mode = group ? APSDeliveryMode.group : APSDeliveryMode.unicast;
        aps.pan_id = zigbee_iface.pan_id;
        aps.src = _node_id;
        aps.src_endpoint = src_endpoint;
        aps.dst_endpoint = dst_endpoint;
        aps.profile_id = profile_id;
        aps.cluster_id = cluster_id;

        p.pcp = pcp;
        p.dei = pcp == PCP.bk;
        QueuePolicy queue_policy;
        const(QueuePolicy)* queue_policy_ptr;
        if (deadline != Duration.zero)
        {
            queue_policy.set_deadline(deadline, urgent_pcp);
            queue_policy_ptr = &queue_policy;
        }

        return _interface.forward(&p.packet, progress_callback, queue_policy_ptr);
    }

    final ZigbeeResult send_message_async(ushort dst, ubyte dst_endpoint, ubyte src_endpoint, ushort profile_id, ushort cluster_id, const(void)[] message, PCP pcp = PCP.be, bool group = false)
    {
        debug assert(is_in_fibre(), "send_message_async() must be called from a fibre context");

        if (aborting())
            return ZigbeeResult.aborted;

        // yield until sent...
        struct AsyncData
        {
            YieldZB e;
            ZigbeeResult r;

            void progress(int, MessageState state) nothrow @nogc
            {
                if (state <= MessageState.in_flight)
                    return; // intermediate; keep waiting
                r = state == MessageState.complete ? ZigbeeResult.success :
                    state == MessageState.timeout ? ZigbeeResult.timeout :
                    ZigbeeResult.failed;
                e.finished = true;
            }
        }

        AsyncData data;
        auto ev = InPlace!YieldZB(Default);
        data.e = ev;
        ev.timeout = Timer(4.seconds);

        int tag = send_message(dst, dst_endpoint, src_endpoint, profile_id, cluster_id, message, &data.progress, pcp, group);
        if (tag < 0)
            return ZigbeeResult.failed;

        if (yield(ev) == YieldResult.aborted)
        {
            _interface.abort(tag);
            return ZigbeeResult.aborted;
        }

        if (!ev.finished)
        {
            _interface.abort(tag);
            return ZigbeeResult.timeout;
        }
        return data.r;
    }

    final ZigbeeResult send_message_async(EUI64 eui, ubyte dst_endpoint, ubyte src_endpoint, ushort profile_id, ushort cluster, const(void)[] message, PCP pcp = PCP.be)
    {
        debug assert(is_in_fibre(), "send_message_async() must be called from a fibre context");

        if (!running)
            return ZigbeeResult.no_network;
        if (eui.is_zigbee_broadcast)
            return send_message_async(0xFF00 | eui.b[7], dst_endpoint, src_endpoint, profile_id, cluster, message, pcp);
        else if (eui.is_zigbee_multicast)
            return send_message_async(cast(ushort)((eui.b[6] << 8) | eui.b[7]), dst_endpoint, src_endpoint, profile_id, cluster, message, pcp, true);

        NodeMap* n = get_module!ZigbeeProtocolModule.find_node(eui);
        if (!n)
        {
            log.warningf("Zigbee: cannot send to unknown EUI {0}", eui);
            return ZigbeeResult.failed;
        }
        return send_message_async(n.id, dst_endpoint, src_endpoint, profile_id, cluster, message, pcp);
    }

    final int send_zdo_message(ushort dst, ushort cluster, void[] message, PCP pcp = PCP.be, ZDOResponseHandler response_handler = null, void* user_data = null)
    {
        ubyte[] msg = cast(ubyte[])message;
        bool request = (cluster & 0x8000) == 0;

        if (msg.length == 0)
            return -1;
        if (request && msg[0] == 0)
        {
            msg[0] = allocate_sequence();
            if (msg[0] == 0)
                return -1;
        }
        else if (request && sequence_active(msg[0]))
            return -1;

        ZDORequest* req = null;
        MessageCallback progress = null;
        if (response_handler && request)
        {
            req = _zdo_request_pool.alloc();
            *req = ZDORequest(RequestState(MonoTime(), _interface, -1, dst, cluster, msg[0], 0, ZigbeeResult.pending), response_handler, user_data);
            _zdo_requests.pushBack(req);
            progress = &req.state.progress_callback;
        }

        Duration deadline = request ? Duration.zero : zigbee_delivery_deadline;
        int handle = msg[0];
        int message_handle = send_message(dst, 0, 0, 0, cluster, message, progress, pcp, false, deadline, PCP.ic);
        if (!req)
            return message_handle;
        if (message_handle < 0)
        {
            discard_request(req);
            return -1;
        }
        req.message_handle = message_handle;
        return handle;
    }

    final int send_zdo_response(ushort dst, ushort cluster, ubyte tsn, ZDOStatus status, void[] message, PCP pcp = PCP.ca)
    {
        if (message.length > 254)
            return -1;

        align(size_t.sizeof) ubyte[256] buffer = void;
        buffer[0] = tsn;
        buffer[1] = status;
        buffer[2 .. 2 + message.length] = cast(ubyte[])message[];
        return send_message(dst, 0, 0, 0, cluster, buffer[0 .. 2 + message.length], null,
            pcp, false, zigbee_delivery_deadline, PCP.ic);
    }

    final void abort_zdo_request(int handle, ZigbeeResult reason = ZigbeeResult.aborted)
    {
        for (size_t i = 0; i < _zdo_requests.length; ++i)
        {
            if (_zdo_requests[i].seq == handle)
            {
                abort_zdo_request_at(i, reason);
                return;
            }
        }
    }

    final ZigbeeResult zdo_request(ushort dst, ushort cluster, void[] message, out ZDOResponse response, PCP pcp = PCP.be)
    {
        debug assert(is_in_fibre(), "send_message_async() must be called from a fibre context");

        if (aborting())
            return ZigbeeResult.aborted;

        struct ResponseData
        {
            YieldZB e;
            ZigbeeResult result;
            ZDOResponse* r;

            void response(ZigbeeResult result, ZDOStatus status, const(ubyte)[] message, void*) nothrow @nogc
            {
                this.result = result;
                if (result == ZigbeeResult.success)
                {
                    r.status = status;
                    r.message = message;
                }
                e.finished = true;
            }
        }
        auto ev = InPlace!YieldZB(Default);
        auto data = ResponseData(ev, ZigbeeResult.success, &response);

        ev.timeout = Timer(10.seconds);

        int handle = send_zdo_message(dst, cluster, message, pcp, &data.response, null);
        if (handle < 0)
            return ZigbeeResult.failed;

        if (yield(ev) == YieldResult.aborted)
        {
            abort_zdo_request(handle);
            return ZigbeeResult.aborted;
        }

        if (!ev.finished)
        {
            version (DebugZigbee)
                log.tracef("zdo TIMEOUT ->{0,04x} [zdo:{1,04x}] at {2}", dst, cluster, ev.timeout.elapsed);
            abort_zdo_request(handle, ZigbeeResult.timeout);
            return ZigbeeResult.timeout;
        }
        else if (data.result != ZigbeeResult.success)
        {
            version (DebugZigbee)
                log.tracef("zdo FAILED <-{0,04x} [zdo:{1,04x}] result {2}", dst, cluster, data.result);
        }
        else version (DebugZigbee)
            log.tracef("zdo response <-{0,04x} [zdo:{1,04x}] after {2}", dst, cluster, ev.timeout.elapsed);
        return data.result;
    }

    final int send_zcl_message(EUI64 eui, ubyte dst_endpoint, ubyte src_endpoint, ushort profile, ushort cluster, ZCLCommand command, ubyte flags, const(void)[] payload, PCP pcp = PCP.be, ZCLResponseHandler response_handler = null, void* user_data = null)
    {
        if (eui.is_zigbee_broadcast)
            return send_zcl_message(0xFF00 | eui.b[7], dst_endpoint, src_endpoint, profile, cluster, command, flags, payload, pcp, response_handler, user_data);
        else if (eui.is_zigbee_multicast)
            return send_zcl_message(cast(ushort)((eui.b[6] << 8) | eui.b[7]), dst_endpoint, src_endpoint, profile, cluster, command, flags, payload, pcp, response_handler, user_data);

        NodeMap* n = get_module!ZigbeeProtocolModule.find_node(eui);
        if (!n)
        {
            log.warningf("Zigbee: cannot send ZCL command to unknown EUI {0}", eui);
            return -1;
        }
        return send_zcl_message(n.id, dst_endpoint, src_endpoint, profile, cluster, command, flags, payload, pcp, response_handler, user_data);
    }

    final int send_zcl_message(ushort dst, ubyte dst_endpoint, ubyte src_endpoint, ushort profile, ushort cluster, ZCLCommand command, ubyte flags, const(void)[] payload, PCP pcp = PCP.be, ZCLResponseHandler response_handler = null, void* user_data = null)
    {
        ZCLHeader hdr;
        hdr.control = flags;
        if (command >= 0x8000)
            return -1;
        else
            hdr.command = command & 0xFF;
        hdr.cluster_local = (command & 0x4000) != 0;
        hdr.seq = allocate_sequence();
        if (hdr.seq == 0)
            return -1;

        align(size_t.sizeof) void[256] buffer = void;
        ptrdiff_t offset = hdr.format_zcl_header(buffer);
        if (offset < 0)
            return -1;

        if (offset + payload.length > buffer.length)
            return -1;
        buffer[offset .. offset + payload.length] = payload[];

        ZCLRequest* req = null;
        MessageCallback progress = null;
        if (response_handler && (hdr.control & ZCLControlFlags.response) == 0)
        {
            req = _zcl_request_pool.alloc();
            *req = ZCLRequest(RequestState(MonoTime(), _interface, -1, dst, cluster, hdr.seq, dst_endpoint, ZigbeeResult.pending), response_handler, user_data);
            _zcl_requests.pushBack(req);
            progress = &req.state.progress_callback;
        }

        int handle = hdr.seq;
        int message_handle = send_message(dst, dst_endpoint, src_endpoint, profile, cluster, buffer[0 .. offset + payload.length], progress, pcp);
        if (!req)
            return message_handle;
        if (message_handle < 0)
        {
            discard_request(req);
            return -1;
        }
        req.message_handle = message_handle;
        return handle;
    }

    final int send_zcl_response(ushort dst, ubyte dst_endpoint, ubyte src_endpoint, ushort profile, ushort cluster, ZCLCommand command, ref const ZCLHeader req, const(void)[] payload, PCP pcp = PCP.ca)
    {
        ZCLHeader hdr = make_zcl_response_header(command, req);

        align(size_t.sizeof) void[256] buffer = void;
        ptrdiff_t offset = hdr.format_zcl_header(buffer);
        if (offset < 0)
            return -1;

        if (offset + payload.length > buffer.length)
            return -1;
        buffer[offset .. offset + payload.length] = payload[];

        return send_message(dst, dst_endpoint, src_endpoint, profile, cluster,
            buffer[0 .. offset + payload.length], null, pcp, false,
            zigbee_delivery_deadline, PCP.ic);
    }

    final void abort_zcl_request(int handle, ZigbeeResult reason = ZigbeeResult.aborted)
    {
        for (size_t i = 0; i < _zcl_requests.length; ++i)
        {
            if (_zcl_requests[i].seq == handle)
            {
                abort_zcl_request_at(i, reason);
                return;
            }
        }
    }

    final ZigbeeResult zcl_request(ushort dst, ubyte dst_endpoint, ubyte src_endpoint, ushort profile, ushort cluster, ZCLCommand command, ubyte flags, const(void)[] payload, out ZCLResponse response, PCP pcp = PCP.be)
    {
        debug assert(is_in_fibre(), "send_message_async() must be called from a fibre context");

        if (aborting())
            return ZigbeeResult.aborted;

        struct ResponseData
        {
            YieldZB e;
            ZigbeeResult result;
            ZCLResponse* r;

            void response(ZigbeeResult status, const ZCLHeader* hdr, const(ubyte)[] message, void*) nothrow @nogc
            {
                this.result = status;
                if (status == ZigbeeResult.success)
                {
                    r.hdr = *hdr;
                    r.message = message;
                }
                e.finished = true;
            }
        }
        auto ev = InPlace!YieldZB(Default);
        auto data = ResponseData(ev, ZigbeeResult.success, &response);

        ev.timeout = Timer(10.seconds);

        int handle = send_zcl_message(dst, dst_endpoint, src_endpoint, profile, cluster, command, flags, payload, pcp, &data.response, null);
        if (handle < 0)
            return ZigbeeResult.failed;

        if (yield(ev) == YieldResult.aborted)
        {
            abort_zcl_request(handle);
            return ZigbeeResult.aborted;
        }

        if (!ev.finished)
        {
            version (DebugZigbee)
                log.tracef("zcl TIMEOUT ->{0,04x}:{1} [:{2,04x}] after {3}", dst, dst_endpoint, cluster, ev.timeout.elapsed);
            abort_zcl_request(handle, ZigbeeResult.timeout);
            return ZigbeeResult.timeout;
        }
        else if (data.result != ZigbeeResult.success)
        {
            version (DebugZigbee)
                log.tracef("zcl FAILED ->{0,04x}:{1} [:{2,04x}] result {3}", dst, dst_endpoint, cluster, data.result);
            return data.result;
        }

        version (DebugZigbee)
            log.tracef("zcl response <-{0,04x}:{1} [:{2,04x}] after {3}", dst, dst_endpoint, cluster, ev.timeout.elapsed);

        // let's centralise some basic response validation
        if (response.hdr.command == ZCLCommand.default_response)
        {
            if (response.message.length < 2)
                return ZigbeeResult.truncated;
            if (response.message[0] != command)
                return ZigbeeResult.unexpected;
        }
        else
        {
            // validate expected response for common commands
            switch (command) with (ZCLCommand)
            {
                case read_attributes,
                     configure_reporting,
                     read_reporting_configuration,
                     discover_attributes,
                     write_attributes_structured,
                     discover_commands_received,
                     discover_commands_generated,
                     discover_attributes_extended:
                    if (response.hdr.command != command + 1) // these commands responses are just the next command id
                        return ZigbeeResult.unexpected;
                    break;
//                case write_attributes: // TODO: is this right? what is `write_attributes_undivided`?
//                    if (response.hdr.command != ZCLCommand.write_attributes_response)
//                        return ZigbeeResult.unexpected;
//                    break;
                default:
                    break;
            }
        }

        // TODO: should we centralise validation of any other common messages?

        return ZigbeeResult.success;
    }

    final bool is_network_up() const pure
        => zigbee_iface().network_up;

    final void arm_extended_timeout(ref NodeMap node)
    {
        if (node.desc.type != NodeType.sleepy_end_device)
            return;
        if (ZigbeeInterface i = zigbee_iface())
            i.extend_timeout(node.eui);
    }

protected:

    final void set_eui(EUI64 value)
    {
        _eui = value;
        mark_set!(typeof(this), "eui")();
    }

    final void set_node_id(ushort value)
    {
        _node_id = value;
        mark_set!(typeof(this), "node-id")();
    }

    version (unittest)
    final void set_test_running(bool up)
    {
        _state = up ? State.running : State.disabled;
    }

    // one node answers at the interface's address; any other is a guest with none of its own
    final void adopt_identity()
    {
        ZigbeeInterface i = zigbee_iface();
        bool owner = i && i.claim_identity(this);
        set_eui(owner ? i.eui : EUI64.broadcast);
        set_node_id(owner ? i.node_id : 0xFFFE);
    }

    final void interface_state_change(ActiveObject, StateSignal signal)
    {
        if (signal == StateSignal.offline)
            restart();
    }

    enum active_ep_capacity = 76;

    struct Endpoint
    {
        ubyte id;
        ObjectRef!ZigbeeEndpoint endpoint;
    }

    ObjectRef!BaseInterface _interface;
    Array!Endpoint _endpoints;

    EUI64 _eui = EUI64.broadcast;
    ushort _node_id = 0xFFFE;
    ubyte _seq = 8;
    bool _subscribed;

    this(const(CollectionTypeInfo)* type_info, CID id, ObjectFlags flags)
    {
        super(type_info, id, flags);
    }

    final inout(ZigbeeInterface) zigbee_iface() inout pure
        => dyn_cast!ZigbeeInterface(_interface.get);

    override bool validate() const pure
        => _interface.get !is null;

    override CompletionStatus startup()
    {
        BaseInterface i = _interface;
        if (!i || !i.running)
            return CompletionStatus.continue_;

        if (!is_coordinator)
            adopt_identity();
        i.subscribe(&incoming_packet, PacketFilter(type: PacketType.zigbee_aps));
        i.subscribe(&interface_state_change);
        _subscribed = true;
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        release_interface();

        while (!_zdo_requests.empty)
            abort_zdo_request_at(_zdo_requests.length - 1, ZigbeeResult.aborted);
        while (!_zcl_requests.empty)
            abort_zcl_request_at(_zcl_requests.length - 1, ZigbeeResult.aborted);

        return CompletionStatus.complete;
    }

    override void update()
    {
        MonoTime now = getTime();

        for (size_t i = 0; i < _zdo_requests.length; )
        {
            ZDORequest* req = _zdo_requests[i];
            if (req.expiry_result != ZigbeeResult.pending && now >= req.deadline)
            {
                version (DebugZigbee)
                    log.warningf("ZDO request {0, 04x} with seq {1} expired: {2}", req.cluster, req.seq, req.expiry_result);

                abort_zdo_request_at(i, req.expiry_result);
            }
            else
                ++i;
        }

        for (size_t i = 0; i < _zcl_requests.length; )
        {
            ZCLRequest* req = _zcl_requests[i];
            if (req.expiry_result != ZigbeeResult.pending && now >= req.deadline)
            {
                version (DebugZigbee)
                    log.warningf("ZCL request {0, 04x} with seq {1} expired: {2}", req.cluster, req.seq, req.expiry_result);

                abort_zcl_request_at(i, req.expiry_result);
            }
            else
                ++i;
        }
    }

    final void note_node_activity(ushort src)
    {
        MonoTime cut = getTime() + zigbee_awake_grace;
        foreach (req; _zdo_requests[])
        {
            if (req.dst == src && req.expiry_result != ZigbeeResult.pending)
                constrain_deadline(req.deadline, cut);
        }
        foreach (req; _zcl_requests[])
        {
            if (req.dst == src && req.expiry_result != ZigbeeResult.pending)
                constrain_deadline(req.deadline, cut);
        }
    }

    final void incoming_packet(const(Packet)* p, BaseInterface iface, PacketDirection dir, void*)
    {
        // TODO: we should enhance the PACKET FILTER to do this work!
        ref aps = p.hdr!APSFrame;

        note_node_activity(aps.src);

        const(ubyte)[] data = cast(ubyte[])p.data;

        if (aps.dst_endpoint == 0)
        {
            if (aps.src_endpoint != 0 || aps.profile_id != 0)
                return;

            if (aps.cluster_id & 0x8000) // ZDO response
            {
                if (data.length < 2)
                    return; // malformed
                ubyte seq = data[0];

                for (size_t i = 0; i < _zdo_requests.length; ++i)
                {
                    if (response_source_matches(_zdo_requests[i].dst, aps.src) && _zdo_requests[i].seq == seq && _zdo_requests[i].cluster == (aps.cluster_id & 0x7FFF))
                    {
                        ZDORequest* req = _zdo_requests[i];
                        _zdo_requests.remove(i);
                        record_recent(req.dst, req.cluster, req.seq);
                        ZDOResponseHandler handler = req.response_handler;
                        void* user_data = req.user_data;
                        req.response_handler = null;
                        if (req.iface && req.message_handle > 0)
                            req.iface.abort(req.message_handle);
                        _zdo_request_pool.free(req);
                        if (handler)
                            handler(ZigbeeResult.success, cast(ZDOStatus)data[1], data[2..$], user_data);
                        return;
                    }
                }
                foreach (ref recent; _recent_requests)
                {
                    if (recent.endpoint == 0 && response_source_matches(recent.dst, aps.src) && recent.seq == seq && recent.cluster == (aps.cluster_id & 0x7FFF))
                    {
                        log.debugf("late ZDO response {0, 04x} from {1, 04x} seq {2}", aps.cluster_id, aps.src, seq);
                        return;
                    }
                }

                version (DebugZigbee)
                    log.warningf("received unexpected ZDO response {0, 04x} from {1, 04x} with seq {2}", aps.cluster_id, aps.src, seq);
                return;
            }

            // the node that held the identity may have gone since this one started
            if (_node_id == 0xFFFE && !is_coordinator)
                adopt_identity();
            if (_node_id == 0xFFFE)
                return;

            ZDOReply reply = handle_zdo_frame(aps, p);

            if (aps.flags & APSFlags.zdo_response_required)
            {
                if (reply == ZDOReply.impossible)
                    log.warningf("ZDO request {0, 04x} from {1, 04x} requires a response but none was sent!", aps.cluster_id, aps.src);
                else if (reply == ZDOReply.ncp)
                    log.errorf("ZDO request {0, 04x} from {1, 04x} was incorrectly left to the NCP", aps.cluster_id, aps.src);
            }
            return;
        }
        else if (aps.src_endpoint == 0 || aps.profile_id == 0)
            return;

        // check if it's a response to a pending request
        if (data.length > 0 && (data[0] & ZCLControlFlags.response))
        {
            auto seq_offset = (data[0] & ZCLControlFlags.manufacturer_specific) ? 3 : 1;
            if (data.length > seq_offset)
            {
                ubyte seq = data[seq_offset];

                for (size_t i = 0; i < _zcl_requests.length; ++i)
                {
                    if (response_source_matches(_zcl_requests[i].dst, aps.src) && _zcl_requests[i].seq == seq && _zcl_requests[i].endpoint == aps.src_endpoint && _zcl_requests[i].cluster == aps.cluster_id)
                    {
                        ZCLHeader zcl;
                        ptrdiff_t hdr_len = decode_zcl_header(data, zcl);
                        if (hdr_len < 0)
                            return; // malformed

                        ZCLRequest* req = _zcl_requests[i];
                        _zcl_requests.remove(i);
                        record_recent(req.dst, req.cluster, req.seq, req.endpoint);
                        ZCLResponseHandler handler = req.response_handler;
                        void* user_data = req.user_data;
                        req.response_handler = null;
                        if (req.iface && req.message_handle > 0)
                            req.iface.abort(req.message_handle);
                        _zcl_request_pool.free(req);
                        if (handler)
                            handler(ZigbeeResult.success, &zcl, data[hdr_len .. $], user_data);
                        return;
                    }
                }

                foreach (ref recent; _recent_requests)
                {
                    if (recent.endpoint != 0 && response_source_matches(recent.dst, aps.src) && recent.seq == seq && recent.endpoint == aps.src_endpoint && recent.cluster == aps.cluster_id)
                    {
                        log.debugf("late ZCL response from {0, 04x}:{1} [:{2, 04x}] seq {3}", aps.src, aps.src_endpoint, aps.cluster_id, seq);
                        return;
                    }
                }
            }
        }

        // check if it's for an endpoint we own
        foreach (ref ep; _endpoints[])
        {
            if ((aps.dst_endpoint == 0xFF || aps.dst_endpoint == ep.id) && aps.profile_id == ep.endpoint._profile)
                ep.endpoint.incoming_packet(p, this, dir);
        }
    }

    ZDOReply handle_zdo_frame(ref const APSFrame aps, const(Packet)* p)
    {
        bool response_required = (aps.flags & APSFlags.zdo_response_required) != 0;

        const(ubyte)[] req_data = cast(const(ubyte)[])p.data[];
        align(size_t.sizeof) ubyte[256] buffer = void;

        if (!response_required)
            return ZDOReply.ncp;
        if (req_data.length == 0)
            return ZDOReply.impossible;

        switch (aps.cluster_id) with (ZDOCluster)
        {
            case nwk_addr_req:
                if (req_data.length < 11)
                    return send_zdo_status(aps, req_data[0], ZDOStatus.inv_requesttype);

                auto addr = EUI64(req_data[1..9]);
                if (addr != _eui)
                    return ZDOReply.intentionally_none;

                if (req_data[9] != 0)
                    return send_zdo_status(aps, req_data[0], ZDOStatus.not_supported);

                buffer[0] = req_data[0]; // sequence
                buffer[1] = ZDOStatus.success;
                buffer[2..10] = _eui.b[]; // is this meant to be little-endian?
                buffer[10..12] = _node_id.nativeToLittleEndian!ushort;
                return send_zdo_payload(aps, buffer[0..12]);

            case ieee_addr_req:
                if (req_data.length < 5)
                    return send_zdo_status(aps, req_data[0], ZDOStatus.inv_requesttype);

                ushort addr = req_data[1..3].littleEndianToNative!ushort;
                if (_node_id != addr)
                    return ZDOReply.intentionally_none;

                if (req_data[3] != 0)
                    return send_zdo_status(aps, req_data[0], ZDOStatus.not_supported);

                buffer[0] = req_data[0]; // sequence
                buffer[1] = ZDOStatus.success;
                buffer[2..10] = _eui.b[]; // is this meant to be little-endian?
                buffer[10..12] = _node_id.nativeToLittleEndian!ushort;
                return send_zdo_payload(aps, buffer[0..12]);

            case node_desc_req,
                 power_desc_req,
                 active_ep_req,
                 simple_desc_req:
                bool simple = aps.cluster_id == simple_desc_req;
                if (req_data.length < 3)
                    return ZDOReply.intentionally_none; // every reply must carry the address asked about

                ushort addr = req_data[1..3].littleEndianToNative!ushort;
                buffer[0] = req_data[0];
                buffer[2..4] = addr.nativeToLittleEndian;
                size_t len = 4;
                ZDOStatus status = ZDOStatus.success;
                if (addr != _node_id)
                    status = is_router ? ZDOStatus.device_not_found : ZDOStatus.inv_requesttype;
                else if (simple && req_data.length < 4)
                    status = ZDOStatus.inv_requesttype;
                else if (aps.cluster_id == node_desc_req)
                {
                    buffer[4] = is_coordinator ? 0 : is_router ? 1 : 2;
                    buffer[5] = 0x40; // 2.4GHz
                    buffer[6] = zigbee_iface().mac_capabilities;
                    buffer[7..9] = ushort(0xFFFF).nativeToLittleEndian; // manufacturer code: not specified
                    buffer[9] = 82; // maximum buffer size
                    buffer[10..12] = ushort(82).nativeToLittleEndian; // maximum incoming transfer
                    buffer[12..14] = ushort(22 << 9).nativeToLittleEndian; // server mask: stack compliance revision only
                    buffer[14..16] = ushort(82).nativeToLittleEndian; // maximum outgoing transfer
                    buffer[16] = 0;
                    len = 17;
                }
                else if (aps.cluster_id == power_desc_req)
                {
                    buffer[4..6] = zigbee_iface().power_descriptor.nativeToLittleEndian;
                    len = 6;
                }
                else if (aps.cluster_id == active_ep_req)
                {
                    ++len;
                    foreach (ref e; _endpoints[])
                    {
                        if (is_active(e))
                            buffer[len++] = e.id;
                    }
                    buffer[4] = cast(ubyte)(len - 5);
                }
                else
                {
                    ZigbeeEndpoint ep;
                    foreach (ref e; _endpoints[])
                    {
                        if (e.id == req_data[3] && is_active(e))
                            ep = e.endpoint;
                    }
                    if (!ep)
                        status = req_data[3] == 0 || req_data[3] > 0xF0 ? ZDOStatus.invalid_ep : ZDOStatus.not_active;
                    else
                    {
                        buffer[5] = req_data[3];
                        buffer[6..8] = ep.profile_id.nativeToLittleEndian;
                        buffer[8..10] = ep.device.nativeToLittleEndian;
                        buffer[10] = 0; // device version
                        len = 11;
                        const(ushort)[][2] lists = [ ep.in_clusters, ep.out_clusters ];
                        foreach (clusters; lists)
                        {
                            buffer[len++] = cast(ubyte)clusters.length;
                            foreach (c; clusters)
                            {
                                buffer[len .. len + 2] = c.nativeToLittleEndian;
                                len += 2;
                            }
                        }
                        buffer[4] = cast(ubyte)(len - 5);
                    }
                }

                if (status != ZDOStatus.success)
                {
                    if (aps.delivery_mode != APSDeliveryMode.unicast)
                        return ZDOReply.intentionally_none;
                    if (aps.cluster_id == active_ep_req || simple)
                        buffer[len++] = 0;
                }
                buffer[1] = status;
                return send_zdo_payload(aps, buffer[0 .. len]);

            case match_desc_req,
                 parent_annce,
                 system_server_discovery_req,
                 bind_req,
                 unbind_req,
                 clear_all_bindings_req,
                 mgmt_lqi_req,
                 mgmt_rtg_req,
                 mgmt_bind_req,
                 mgmt_leave_req,
                 mgmt_permit_joining_req,
                 mgmt_nwk_update_req,
                 mgmt_nwk_enhanced_update_req,
                 mgmt_nwk_ieee_joining_list_req,
                 mgmt_nwk_beacon_survey_req:
                return send_zdo_status(aps, req_data[0], ZDOStatus.not_supported);

            case device_annce:
                return ZDOReply.intentionally_none;

            default:
                return send_zdo_status(aps, req_data[0], ZDOStatus.not_supported);
        }
    }

    final ZDOReply send_zdo_status(ref const APSFrame aps, ubyte seq, ZDOStatus status)
    {
        // a broadcast request is answered only by a node that can satisfy it
        if (aps.delivery_mode != APSDeliveryMode.unicast)
            return ZDOReply.intentionally_none;
        int tag = send_zdo_response(aps.src, aps.cluster_id | 0x8000, seq, status, null);
        return tag > 0 ? ZDOReply.sent : ZDOReply.impossible;
    }

    final ZDOReply send_zdo_payload(ref const APSFrame aps, void[] payload)
    {
        int tag = send_zdo_message(aps.src, aps.cluster_id | 0x8000, payload, PCP.ca);
        return tag > 0 ? ZDOReply.sent : ZDOReply.impossible;
    }


private:

    void release_interface()
    {
        if (!_subscribed)
            return;
        // a destroyed interface has already dropped its subscribers
        if (BaseInterface i = _interface)
        {
            if (ZigbeeInterface zi = zigbee_iface())
                zi.release_identity(this);
            i.unsubscribe(&interface_state_change);
            i.unsubscribe(&incoming_packet);
        }
        _subscribed = false;
    }

    ubyte allocate_sequence()
    {
        foreach (_; 0 .. ubyte.max)
        {
            ubyte sequence = _seq;
            _seq = sequence == ubyte.max ? ubyte(1) : cast(ubyte)(sequence + 1);
            if (sequence != 0 && !sequence_in_use(sequence))
                return sequence;
        }
        return 0;
    }

    bool sequence_active(ubyte sequence) const
    {
        foreach (req; _zdo_requests[])
            if (req.seq == sequence)
                return true;
        foreach (req; _zcl_requests[])
            if (req.seq == sequence)
                return true;
        return false;
    }

    bool sequence_in_use(ubyte sequence) const
    {
        if (sequence_active(sequence))
            return true;
        foreach (ref recent; _recent_requests)
            if (recent.seq == sequence)
                return true;
        return false;
    }

    static void constrain_deadline(ref MonoTime deadline, MonoTime limit)
    {
        if (!deadline || deadline > limit)
            deadline = limit;
    }

    static ZigbeeResult message_result(MessageState state)
    {
        if (state == MessageState.timeout || state == MessageState.expired)
            return ZigbeeResult.timeout;
        if (state == MessageState.aborted)
            return ZigbeeResult.aborted;
        return ZigbeeResult.failed;
    }

    static bool response_source_matches(ushort destination, ushort source)
        => destination == source || destination >= 0xFFFB;

    void record_recent(ushort dst, ushort cluster, ubyte sequence)
    {
        record_recent(dst, cluster, sequence, 0);
    }

    void record_recent(ushort dst, ushort cluster, ubyte sequence, ubyte endpoint)
    {
        _recent_requests[_recent_request_pos++ & 7] = RecentRequest(dst, cluster, sequence, endpoint);
    }

    void discard_request(ZDORequest* req)
    {
        foreach (i, active; _zdo_requests[])
        {
            if (active is req)
            {
                _zdo_requests.remove(i);
                _zdo_request_pool.free(req);
                return;
            }
        }
    }

    void discard_request(ZCLRequest* req)
    {
        foreach (i, active; _zcl_requests[])
        {
            if (active is req)
            {
                _zcl_requests.remove(i);
                _zcl_request_pool.free(req);
                return;
            }
        }
    }

    void abort_zdo_request_at(size_t index, ZigbeeResult reason)
    {
        ZDORequest* req = _zdo_requests[index];
        record_recent(req.dst, req.cluster, req.seq);
        _zdo_requests.remove(index);
        ZDOResponseHandler handler = req.response_handler;
        req.response_handler = null;
        if (req.iface && req.message_handle > 0)
            req.iface.abort(req.message_handle);
        void* user_data = req.user_data;
        _zdo_request_pool.free(req);
        if (handler)
            handler(reason, ZDOStatus.success, null, user_data);
    }

    void abort_zcl_request_at(size_t index, ZigbeeResult reason)
    {
        ZCLRequest* req = _zcl_requests[index];
        record_recent(req.dst, req.cluster, req.seq, req.endpoint);
        _zcl_requests.remove(index);
        ZCLResponseHandler handler = req.response_handler;
        req.response_handler = null;
        if (req.iface && req.message_handle > 0)
            req.iface.abort(req.message_handle);
        void* user_data = req.user_data;
        _zcl_request_pool.free(req);
        if (handler)
            handler(reason, null, null, user_data);
    }

    struct RequestState
    {
        MonoTime deadline;
        BaseInterface iface;
        int message_handle;
        ushort dst;
        ushort cluster;
        ubyte seq;
        ubyte endpoint;
        ZigbeeResult expiry_result;

        void progress_callback(int handle, MessageState state) nothrow @nogc
        {
            message_handle = handle;
            if (state <= MessageState.in_flight)
                return;

            iface = null;
            if (state == MessageState.complete)
            {
                expiry_result = ZigbeeResult.timeout;
                deadline = getTime() + zigbee_response_timeout;
            }
            else if (state == MessageState.delivery_failed)
            {
                expiry_result = ZigbeeResult.failed;
                deadline = getTime() + zigbee_indirect_grace;
            }
            else
            {
                expiry_result = message_result(state);
                deadline = getTime();
            }
        }
    }

    struct ZDORequest
    {
        RequestState state;
        alias state this;

        ZDOResponseHandler response_handler;
        void* user_data;
    }

    struct ZCLRequest
    {
        RequestState state;
        alias state this;

        ZCLResponseHandler response_handler;
        void* user_data;
    }

    struct RecentRequest
    {
        ushort dst;
        ushort cluster;
        ubyte seq;
        ubyte endpoint;
    }

    static final class YieldZB : AwakenEvent
    {
    nothrow @nogc:
        Timer timeout;
        bool finished;
        override bool ready() { return finished || timeout.expired(); }
    }

    FreeList!ZDORequest _zdo_request_pool;
    Array!(ZDORequest*) _zdo_requests;

    FreeList!ZCLRequest _zcl_request_pool;
    Array!(ZCLRequest*) _zcl_requests;

    RecentRequest[8] _recent_requests;
    ubyte _recent_request_pos;

    bool holds(ref Endpoint e)
    {
        ZigbeeEndpoint ep = e.endpoint;
        return ep && ep._node is this && ep._endpoint == e.id;
    }

    bool is_active(ref Endpoint e)
        => holds(e) && e.endpoint.running && e.endpoint.validate();

    const(char)[] add_endpoint(ZigbeeEndpoint endpoint)
    {
        remove_endpoint(endpoint);
        size_t i = 0;
        while (i < _endpoints.length && _endpoints[i].id < endpoint.endpoint)
            ++i;
        if (i < _endpoints.length && _endpoints[i].id == endpoint.endpoint)
            return "node already has an endpoint with this id";
        if (_endpoints.length == active_ep_capacity)
            return "node has no room for another endpoint";
        ref Endpoint ep = _endpoints.insert_emplace(i);
        ep.id = endpoint.endpoint;
        ep.endpoint = endpoint;
        return null;
    }

    // a deleted endpoint no longer resolves when its destructor runs, so take out any the node no longer holds
    void remove_endpoint(ZigbeeEndpoint endpoint)
    {
        for (size_t i = 0; i < _endpoints.length; )
        {
            if (_endpoints[i].endpoint.get is endpoint || !holds(_endpoints[i]))
                _endpoints.remove(i);
            else
                ++i;
        }
    }
}


final class ZigbeeEndpoint : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("node", node),
                                 Prop!("endpoint-id", endpoint),
                                 Prop!("profile", profile),
                                 Prop!("profile-id", profile_id),
                                 Prop!("device", device),
                                 Prop!("in-clusters", in_clusters),
                                 Prop!("out-clusters", out_clusters));
nothrow @nogc:

    enum collection_id = CollectionType.zb_endpoint;
    enum type_name = "zb-endpoint";
    enum path = "/protocol/zigbee/endpoint";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ZigbeeEndpoint, id, flags);
    }

    ~this()
    {
        if (_node)
            _node.remove_endpoint(this);
    }

    // Properties...

    final inout(ZigbeeNode) node() inout pure // TODO: should return zigbee interface?
        => _node;
    final const(char)[] node(ZigbeeNode value)
    {
        if (!value)
            return "node cannot be null";
        if (_node is value)
            return null;
        if (_endpoint != 0)
        {
            if (const(char)[] error = value.add_endpoint(this))
                return error;
        }
        if (_node)
            _node.remove_endpoint(this);
        _node = value;
        mark_set!(typeof(this), "node")();
        return null;
    }

    final ubyte endpoint() inout pure
        => _endpoint;
    final const(char)[] endpoint(ubyte value)
    {
        if (value == 0 || value > 240)
            return "endpoint must be in range 1..240";
        ubyte previous = _endpoint;
        if (_node && previous != 0)
            _node.remove_endpoint(this);
        _endpoint = value;
        if (_node)
        {
            if (const(char)[] error = _node.add_endpoint(this))
            {
                _endpoint = previous;
                if (previous != 0)
                    _node.add_endpoint(this);
                return error;
            }
        }
        mark_set!(typeof(this), "endpoint-id")();
        return null;
    }

    final const(char)[] profile() inout
        => profile_name(_profile);
    final const(char)[] profile(const(char)[] value)
    {
        switch (value)
        {
            case "zdo":
            case "zdp":  _profile = 0x0000; break;
            case "ipm":  _profile = 0x0101; break; // industrial plant monitoring
            case "ha":
            case "zha":  _profile = 0x0104; break; // home assistant
            case "ba":
            case "cba":  _profile = 0x0105; break; // building automation
            case "ta":   _profile = 0x0107; break; // telco automation
            case "hc":
            case "hcp":
            case "phhc": _profile = 0x0108; break; // health care
            case "zse":
            case "se":   _profile = 0x0109; break; // smart energy
            case "gp":
            case "zgp":  _profile = 0xA1E0; break; // green power
            case "zll":  _profile = 0xC05E; break; // only for the commissioning cluster (0x1000); zll commands use `ha`
            default:
                import urt.conv : parse_uint_with_base;
                size_t taken;
                ulong ul = parse_uint_with_base(value, &taken);
                if (taken == 0 || taken != value.length || ul > ushort.max)
                    return tconcat("unknown zigbee profile: ", value);
                _profile = cast(ushort)ul;
        }
        mark_set!(typeof(this), [ "profile", "profile-id" ])();
        return null;
    }

    final ushort profile_id() inout
        => _profile;

    final ushort device() inout pure
        => _device;
    final void device(ushort value)
    {
        _device = value;
        mark_set!(typeof(this), "device")();
    }

    final const(ushort)[] in_clusters() inout pure
        => _in_clusters[];
    final const(char)[] in_clusters(const(ushort)[] value)
    {
        if (const(char)[] error = check_clusters(value.length + _out_clusters.length))
            return error;
        _in_clusters = value;
        mark_set!(typeof(this), "in-clusters")();
        return null;
    }
    final const(char)[] in_clusters(Array!ushort value)
    {
        if (const(char)[] error = check_clusters(value.length + _out_clusters.length))
            return error;
        _in_clusters = value.move;
        mark_set!(typeof(this), "in-clusters")();
        return null;
    }

    final const(ushort)[] out_clusters() inout pure
        => _out_clusters[];
    final const(char)[] out_clusters(const(ushort)[] value)
    {
        if (const(char)[] error = check_clusters(value.length + _in_clusters.length))
            return error;
        _out_clusters = value;
        mark_set!(typeof(this), "out-clusters")();
        return null;
    }
    final const(char)[] out_clusters(Array!ushort value)
    {
        if (const(char)[] error = check_clusters(value.length + _in_clusters.length))
            return error;
        _out_clusters = value.move;
        mark_set!(typeof(this), "out-clusters")();
        return null;
    }


    // API...

    void set_message_handler(ZigbeeMessageHandler handler)
    {
        _message_handler = handler;
    }

    int send_message(ushort dst, ubyte endpoint, ushort profile, ushort cluster, const(void)[] message, PCP pcp = PCP.be, bool group = false)
        => _node.send_message(dst, endpoint, _endpoint, profile, cluster, message, pcp, group);

    int send_message(EUI64 eui, ubyte endpoint, ushort profile, ushort cluster, const(void)[] message, PCP pcp = PCP.be)
        => _node.send_message(eui, endpoint, _endpoint, profile, cluster, message, pcp);

    ZigbeeResult send_message_async(ushort dst, ubyte endpoint, ushort profile_id, ushort cluster_id, const(void)[] message, PCP pcp = PCP.be, bool group = false)
        => _node.send_message_async(dst, endpoint, _endpoint, profile_id, cluster_id, message, pcp, group);

    ZigbeeResult send_message_async(EUI64 eui, ubyte endpoint, ushort profile_id, ushort cluster, const(void)[] message, PCP pcp = PCP.be)
        => _node.send_message_async(eui, endpoint, _endpoint, profile_id, cluster, message, pcp);

    int send_zdo_message(ushort dst, ushort cluster, void[] message, PCP pcp = PCP.be, ZDOResponseHandler response_handler = null, void* user_data = null)
        => _node.send_zdo_message(dst, cluster, message, pcp, response_handler, user_data);

    int send_zdo_response(ushort dst, ushort cluster, ubyte tsn, ZDOStatus status, void[] message, PCP pcp = PCP.ca)
        => _node.send_zdo_response(dst, cluster, tsn, status, message, pcp);

    void abort_zdo_request(int handle)
        => _node.abort_zdo_request(handle);

    ZigbeeResult zdo_request(ushort dst, ushort cluster, void[] message, out ZDOResponse response, PCP pcp = PCP.be)
        => _node.zdo_request(dst, cluster, message, response, pcp);

    int send_zcl_message(ushort dst, ubyte endpoint, ushort profile, ushort cluster, ZCLCommand command, ubyte flags, const(void)[] payload, PCP pcp = PCP.be, ZCLResponseHandler response_handler = null, void* user_data = null)
        => _node.send_zcl_message(dst, endpoint, _endpoint, profile, cluster, command, flags, payload, pcp, response_handler, user_data);

    int send_zcl_message(EUI64 eui, ubyte endpoint, ushort profile, ushort cluster, ZCLCommand command, ubyte flags, const(void)[] payload, PCP pcp = PCP.be, ZCLResponseHandler response_handler = null, void* user_data = null)
        => _node.send_zcl_message(eui, endpoint, _endpoint, profile, cluster, command, flags, payload, pcp, response_handler, user_data);

    int send_zcl_response(ushort dst, ubyte endpoint, ushort profile, ushort cluster, ZCLCommand command, ref const ZCLHeader req, const(void)[] payload, PCP pcp = PCP.ca)
        => _node.send_zcl_response(dst, endpoint, _endpoint, profile, cluster, command, req, payload, pcp);

    void abort_zcl_request(int handle)
        => _node.abort_zcl_request(handle);

    ZigbeeResult zcl_request(ushort dst, ubyte endpoint, ushort profile, ushort cluster, ZCLCommand command, ubyte flags, const(void)[] payload, out ZCLResponse response, PCP pcp = PCP.be)
        => _node.zcl_request(dst, endpoint, _endpoint, profile, cluster, command, flags, payload, response, pcp);

protected:

    override bool validate() const pure
    {
        if (!_node || _endpoint == 0)
            return false;
        else
            return _profile != 0;
    }

    override CompletionStatus startup()
        => _node.running ? CompletionStatus.complete : CompletionStatus.continue_;

    override void update()
    {
        // nothing to do here maybe? I think it's all event driven...
    }

    version (unittest)
    final void set_test_running(bool up)
    {
        _state = up ? State.running : State.disabled;
    }

private:

    enum max_clusters = 34; // as many as a simple descriptor reply holds in one frame

    ZigbeeNode _node;
    ubyte _endpoint;

    ushort _profile, _device;
    Array!ushort _in_clusters, _out_clusters;

    ZigbeeMessageHandler _message_handler;

    static const(char)[] check_clusters(size_t count) pure
        => count > max_clusters ? "an endpoint takes at most 34 in and out clusters together" : null;

    void incoming_packet(const(Packet)* p, ZigbeeNode iface, PacketDirection dir)
    {
        // TODO: this seems inefficient!
        if (_message_handler)
            _message_handler(p.hdr!APSFrame, p.data[], p.creation_time);
    }
}


version (unittest)
private final class TestBackend : ZigbeeBackend
{
    import manager.base : BaseObject;

nothrow @nogc:
    uint cancels;
    ushort power = 0xC110;
    bool released;
    ZigbeeResult outcome = ZigbeeResult.pending;
    ushort sent_cluster;
    size_t sent_length;
    ubyte[128] sent;

    this(ZigbeeInterface iface)
    {
        super(iface);
    }

    void answered(ZigbeeResult result, ZDOStatus, const(ubyte)[], void*)
    {
        outcome = result;
    }

    override void release()
    {
        released = true;
    }

    override inout(BaseObject) foundation() inout pure
        => null;
    override CompletionStatus startup()
        => CompletionStatus.continue_;
    override CompletionStatus shutdown()
        => CompletionStatus.complete;
    override void detach() {}
    override ZigbeeResult send(ubyte, ref const APSFrame aps, const(ubyte)[] message, ubyte)
    {
        sent_cluster = aps.cluster_id;
        sent_length = message.length;
        sent[0 .. message.length] = message[];
        return ZigbeeResult.success;
    }
    override void cancel(ubyte)
    {
        assert(!released);
        ++cancels;
    }
    override void resolve_sender(ushort, ushort) {}
    override ushort pan_id() const pure
        => 0x1234;
    override ushort node_id() const pure
        => 0;
    override EUI64 eui() const pure
        => EUI64(2, 1, 2, 3, 4, 5, 6, 1);
    override ubyte channel() const pure
        => 15;
    override ubyte mac_capabilities() const pure
        => 0x8E;
    override ushort power_descriptor() const pure
        => power;
}

unittest
{
    auto state = ZigbeeNode.RequestState(MonoTime(), null, -1, 0x1234, 0x5678, 1, 2, ZigbeeResult.pending);

    state.progress_callback(7, MessageState.in_flight);
    assert(state.message_handle == 7);
    assert(state.expiry_result == ZigbeeResult.pending);
    assert(!state.deadline);

    MonoTime before = getTime();
    state.deadline = before - 1.seconds;
    state.progress_callback(7, MessageState.complete);
    assert(state.expiry_result == ZigbeeResult.timeout);
    assert(state.deadline >= before + zigbee_response_timeout);

    before = getTime();
    state.progress_callback(7, MessageState.failed);
    assert(state.expiry_result == ZigbeeResult.failed);
    assert(state.deadline >= before);
}

version (zigbee_ezsp)
unittest
{
    import urt.mem : alloc, free;
    import protocol.ezsp.client;
    import protocol.ezsp.commands;
    import protocol.zigbee.coordinator : ZigbeeCoordinator;
    import protocol.zigbee.ezsp : EzspBackend;

    auto clients = Collection!EZSPClient();
    auto client = clients.create("zdo-owner", ObjectFlags.disabled);
    scope(exit) free(client);
    scope(exit) clients.remove(client);
    client.hold_commands_for_test(true);
    scope(exit) client.hold_commands_for_test(false);
    auto radios = Collection!ZigbeeInterface();
    auto radio = radios.create("zdo-owner", ObjectFlags.disabled);
    scope(exit) free(radio);
    scope(exit) radios.remove(radio);
    auto coord = alloc!ZigbeeCoordinator(CID(3));
    scope(exit) free(coord);
    auto node = alloc!ZigbeeNode(CID(4));
    scope(exit) free(node);

    auto backend = alloc!EzspBackend(radio, client);
    radio.set_backend(backend);
    assert(coord.iface(radio).succeeded);
    assert(node.iface(radio).succeeded);
    coord.set_test_pan(0x1234);
    scope(exit) coord.set_test_pan(0xFFFF);
    coord._eui = EUI64(2, 1, 2, 3, 4, 5, 6, 1);
    radio.max_in_flight = 16;
    radio.set_test_running(true);
    scope(exit) radio.set_test_running(false);
    radio.router(coord);
    scope(exit) radio.router(null);
    ZigbeeNode owner = coord;
    assert(owner.startup() == CompletionStatus.complete);
    scope(exit) owner.release_interface();
    assert(node.startup() == CompletionStatus.complete);
    node.set_test_running(true);
    scope(exit)
    {
        node.shutdown();
        node.set_test_running(false);
    }

    auto zb = get_module!ZigbeeProtocolModule;
    zb.attach_node(coord._eui, 0x1234, 0);
    scope(exit) zb.remove_node(coord._eui);
    auto peer = EUI64(2, 1, 2, 3, 4, 5, 6, 2);
    scope(exit) zb.remove_node(peer);

    size_t replies(ushort cluster, const(ubyte)[] request)
    {
        StackPacket p;
        ref hdr = p.init!APSFrame(request);
        hdr.type = APSFrameType.data;
        hdr.pan_id = 0x1234;
        hdr.src = 42;
        hdr.dst = 0;
        hdr.cluster_id = cluster;
        hdr.flags = APSFlags.zdo_response_required;
        radio.receive(p, peer);
        size_t sent = client.queued_count;
        assert(!sent || client.first_queued_command == EZSP_SendUnicast.Command);
        client.cancel_requests_for(cast(void*)backend);
        return sent;
    }

    ubyte[11] by_eui;
    by_eui[1..9] = coord._eui.b[];
    ubyte[5] by_id;
    assert(replies(ZDOCluster.nwk_addr_req, by_eui[]) == 1);
    assert(replies(ZDOCluster.ieee_addr_req, by_id[]) == 1);
    assert(replies(ZDOCluster.mgmt_lqi_req, by_id[]) == 1);
}

unittest
{
    import urt.mem : alloc, free;
    import protocol.zigbee.coordinator : ZigbeeCoordinator;

    // the radio releases its backend when freed
    TestBackend first, second;
    scope(exit)
    {
        free(first);
        free(second);
    }
    auto radios = Collection!ZigbeeInterface();
    auto radio = radios.create("replace-backend", ObjectFlags.disabled);
    scope(exit) free(radio);
    scope(exit) radios.remove(radio);
    auto coord = alloc!ZigbeeCoordinator(CID(3));
    scope(exit) free(coord);
    first = alloc!TestBackend(radio);
    second = alloc!TestBackend(radio);

    radio.set_backend(first);
    assert(coord.iface(radio).succeeded);
    coord.set_test_pan(0x1234);
    scope(exit) coord.set_test_pan(0xFFFF);
    radio.set_test_running(true);
    scope(exit) radio.set_test_running(false);
    radio.router(coord);
    scope(exit) radio.router(null);
    ZigbeeNode owner = coord;
    assert(owner.startup() == CompletionStatus.complete);
    scope(exit) owner.release_interface();

    // the coordinator aborts its request inside the replacement
    ubyte[3] request;
    assert(coord.send_zdo_message(42, ZDOCluster.node_desc_req, request[], PCP.be, &first.answered) >= 0);
    radio.set_backend(second);
    assert(first.released && first.outcome == ZigbeeResult.aborted);
    assert(first.cancels + second.cancels > 0);
}

unittest
{
    import urt.mem : alloc, free;
    import protocol.zigbee.coordinator : ZigbeeCoordinator;

    TestBackend backend;
    scope(exit) free(backend);
    auto radios = Collection!ZigbeeInterface();
    auto radio = radios.create("zdo-descriptors", ObjectFlags.disabled);
    scope(exit) free(radio);
    scope(exit) radios.remove(radio);
    auto coord = alloc!ZigbeeCoordinator(CID(3));
    scope(exit) free(coord);
    backend = alloc!TestBackend(radio);
    radio.set_backend(backend);
    assert(coord.iface(radio).succeeded);
    coord.set_test_pan(0x1234);
    scope(exit) coord.set_test_pan(0xFFFF);
    radio.max_in_flight = 64;
    radio.set_test_running(true);
    scope(exit) radio.set_test_running(false);
    radio.router(coord);
    scope(exit) radio.router(null);
    ZigbeeNode node = coord;
    assert(node.startup() == CompletionStatus.complete);
    scope(exit) node.release_interface();
    node.set_test_running(true);
    scope(exit) node.set_test_running(false);

    auto endpoints = Collection!ZigbeeEndpoint();
    ZigbeeEndpoint[ZigbeeNode.active_ep_capacity + 1] eps;
    scope(exit)
    {
        foreach (ep; eps)
        {
            if (!ep)
                continue;
            ep.set_test_running(false);
            endpoints.remove(ep);
            free(ep);
        }
    }

    auto peer = EUI64(2, 1, 2, 3, 4, 5, 6, 2);
    scope(exit) get_module!ZigbeeProtocolModule.remove_node(peer);

    const(ubyte)[] reply(ushort cluster, const(ubyte)[] request, APSDeliveryMode mode = APSDeliveryMode.unicast, APSFlags flags = APSFlags.zdo_response_required)
    {
        backend.sent_length = 0;
        StackPacket p;
        ref hdr = p.init!APSFrame(request);
        hdr.type = APSFrameType.data;
        hdr.delivery_mode = mode;
        hdr.pan_id = 0x1234;
        hdr.src = 42;
        hdr.dst = 0;
        hdr.cluster_id = cluster;
        hdr.flags = flags;
        radio.receive(p, peer);
        assert(!backend.sent_length || backend.sent_cluster == (cluster | 0x8000));
        return backend.sent[0 .. backend.sent_length];
    }

    static immutable ubyte[3] ours = [ 9, 0, 0 ];
    static immutable ubyte[3] other = [ 9, 0x34, 0x12 ];
    static immutable ubyte[17] node_desc = [ 9, 0, 0, 0, 0, 0x40, 0x8E, 0xFF, 0xFF, 82, 82, 0, 0, 0x2C, 82, 0, 0 ];
    static immutable ubyte[6] power_desc = [ 9, 0, 0, 0, 0x10, 0xC1 ];
    static immutable ubyte[4] not_found = [ 9, ZDOStatus.device_not_found, 0x34, 0x12 ];
    static immutable ubyte[5] not_found_list = [ 9, ZDOStatus.device_not_found, 0x34, 0x12, 0 ];
    static immutable ubyte[5] truncated = [ 9, ZDOStatus.inv_requesttype, 0, 0, 0 ];
    static immutable ubyte[6] battery = [ 9, 0, 0, 0, 0x22, 0x42 ];
    with (ZDOCluster)
    {
        assert(reply(node_desc_req, ours[]) == node_desc[]);
        assert(reply(power_desc_req, ours[]) == power_desc[]);
        assert(reply(node_desc_req, other[]) == not_found[]);
        assert(reply(active_ep_req, other[]) == not_found_list[]);
        assert(reply(node_desc_req, other[], APSDeliveryMode.broadcast).length == 0);

        // a request with no address in it cannot be answered, nor is one the NCP has already answered
        foreach (cluster; [ node_desc_req, power_desc_req, active_ep_req, simple_desc_req ])
        {
            assert(reply(cluster, ours[0 .. 2]).length == 0);
            assert(reply(cluster, ours[], APSDeliveryMode.unicast, APSFlags.none).length == 0);
        }
        assert(reply(simple_desc_req, ours[]) == truncated[]);

        // the power descriptor is the backend's own: here a rechargeable battery at a third, woken by a button
        backend.power = 0x4222;
        assert(reply(power_desc_req, ours[]) == battery[]);
        backend.power = 0xC110;
    }

    // the list comes back in id order whatever order the endpoints were added in
    foreach (i, ref ep; eps)
    {
        ep = endpoints.create(tconcat("zdo-ep-", i), ObjectFlags.disabled);
        assert(!ep.endpoint(cast(ubyte)(eps.length - i)));
        if (i < eps.length - 1)
            assert(!ep.node(coord));
        assert(!ep.profile("ha"));
        ep.set_test_running(true);
    }
    assert(eps[$ - 1].node(coord) && !eps[$ - 1].node);
    const(ubyte)[] list = reply(ZDOCluster.active_ep_req, ours[]);
    assert(list.length == 5 + ZigbeeNode.active_ep_capacity && list[1] == ZDOStatus.success);
    assert(list[4] == ZigbeeNode.active_ep_capacity);
    foreach (i, id; list[5 .. $])
        assert(id == i + 2);

    // an endpoint that is stopped, or running with a profile no longer valid, is neither listed nor described
    static immutable ubyte[5] not_active = [ 9, ZDOStatus.not_active, 0, 0, 0 ];
    static immutable ubyte[4] third = [ 9, 0, 0, 3 ];
    void assert_third_unlisted()
    {
        list = reply(ZDOCluster.active_ep_req, ours[]);
        assert(list[4] == ZigbeeNode.active_ep_capacity - 1 && list[5] == 2 && list[6] == 4);
        assert(reply(ZDOCluster.simple_desc_req, third[]) == not_active[]);
    }
    eps[$ - 3].set_test_running(false);
    assert_third_unlisted();
    eps[$ - 3].set_test_running(true);
    assert(!eps[$ - 3].profile("zdo") && eps[$ - 3].running);
    assert_third_unlisted();

    // a full node still lets an endpoint change its id
    assert(!eps[0].endpoint(ubyte(200)));

    static immutable ushort[2] inputs = [ 0x0000, 0x0402 ];
    static immutable ushort[1] outputs = [ 0x0019 ];
    eps[0].device = 0x0302;
    assert(!eps[0].in_clusters(inputs[]) && !eps[0].out_clusters(outputs[]));
    static immutable ubyte[4] simple = [ 9, 0, 0, 200 ];
    static immutable ubyte[19] simple_desc = [ 9, 0, 0, 0, 14, 200, 0x04, 0x01, 0x02, 0x03, 0, 2, 0x00, 0x00, 0x02, 0x04, 1, 0x19, 0x00 ];
    static immutable ubyte[4] absent = [ 9, 0, 0, 201 ];
    static immutable ubyte[4] zero = [ 9, 0, 0, 0 ];
    static immutable ubyte[5] invalid_ep = [ 9, ZDOStatus.invalid_ep, 0, 0, 0 ];
    assert(reply(ZDOCluster.simple_desc_req, simple[]) == simple_desc[]);
    assert(reply(ZDOCluster.simple_desc_req, absent[]) == not_active[]);
    assert(reply(ZDOCluster.simple_desc_req, zero[]) == invalid_ep[]);

    // the most clusters an endpoint takes still fits the reply
    ushort[34] clusters = 0x0B04;
    assert(eps[0].in_clusters(clusters[]) && eps[0].in_clusters.length == 2);
    assert(!eps[0].in_clusters(clusters[0 .. 33]));
    list = reply(ZDOCluster.simple_desc_req, simple[]);
    assert(list.length == 81 && list[1] == ZDOStatus.success && list[4] == 76);

    // a deleted endpoint is not listed, and makes room for another
    endpoints.remove(eps[0]);
    assert(reply(ZDOCluster.simple_desc_req, simple[])[1] == ZDOStatus.not_active);
    assert(!eps[$ - 1].node(coord));
    list = reply(ZDOCluster.active_ep_req, ours[]);
    assert(list[4] == ZigbeeNode.active_ep_capacity - 1 && list[5] == 1 && list[$ - 1] == 76);

    // an end device refuses a request for another address differently
    node.shutdown();
    radio.router(null);
    radio.set_test_running(true);
    auto device = alloc!ZigbeeNode(CID(4));
    scope(exit) free(device);
    assert(device.iface(radio).succeeded);
    assert(device.startup() == CompletionStatus.complete);
    scope(exit) device.shutdown();
    device.set_test_running(true);
    scope(exit) device.set_test_running(false);
    device.set_node_id(0);
    static immutable ubyte[4] inv_requesttype = [ 9, ZDOStatus.inv_requesttype, 0x34, 0x12 ];
    assert(reply(ZDOCluster.node_desc_req, other[]) == inv_requesttype[]);
    assert(reply(ZDOCluster.node_desc_req, ours[])[4] == 2);
}
