module protocol.zigbee.controller;

version (zigbee):

import urt.array;
import urt.async;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.temp;
import urt.result;
import urt.string;
import urt.time;
import urt.variant;

import manager;
import manager.base;
import manager.collection;
import manager.component;
import manager.device;
import manager.element;
import manager.profile;
import manager.sample;
import manager.series;

import protocol.zigbee;
import protocol.zigbee.aps;
import protocol.zigbee.client;
import protocol.zigbee.iface : is_zigbee_broadcast;
import protocol.zigbee.zcl;
import protocol.zigbee.sampling;
import protocol.zigbee.zdo;

import router.iface.mac;
import router.iface.packet : PCP;

version = DebugZigbeeController;

nothrow @nogc:

enum MaxFibers = 2;

enum MonoTime wake_only = MonoTime(ulong.max);

final class ZigbeeController : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("endpoint", endpoint),
                                 Prop!("auto-create", auto_create));
nothrow @nogc:

    enum type_name = "zb-controller";
    enum path = "/protocol/zigbee/controller";
    enum collection_id = CollectionType.zb_controller;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!ZigbeeController, id, flags);

        _promises.reserve(MaxFibers);
    }

    ~this()
    {
        if (_endpoint)
        {
            _endpoint.set_message_handler(null);
            _endpoint = null;
        }
    }

    // Properties...

    final inout(ZigbeeEndpoint) endpoint() inout pure
        => _endpoint;
    final StringResult endpoint(ZigbeeEndpoint value)
    {
        if (!value)
            return StringResult("endpoint cannot be null");
        if (_endpoint)
        {
            if (_endpoint is value)
                return StringResult.success;
            _endpoint.set_message_handler(null);
        }
        _endpoint = value;
        if (_endpoint)
            _endpoint.set_message_handler(&message_handler);
        mark_set!(typeof(this), "endpoint")();
        return StringResult.success;
    }

    final bool auto_create() const pure
        => _auto_create_devices;
    final void auto_create(bool value)
    {
        _auto_create_devices = value;
        mark_set!(typeof(this), "auto-create")();
        if (value)
            arm_timer(getTime());
    }

    // API...

    void work_pending()
    {
        arm_timer(getTime());
    }

    void node_awake(NodeMap* node)
    {
        if (node.initialised == 0xFF && !node.scan_in_progress)
            node.sampling_window = getTime() + 1.seconds;
        if (node.initialised == 0xFF && !needs_priming(*node))
        {
            if (!node.scan_in_progress && node.desc.type == NodeType.sleepy_end_device)
                arm_timer(getTime());
            return;
        }
        if (node.scan_in_progress)
            node.woke_during_scan = true;
        else if (node.retry_after == wake_only)
        {
            node.retry_after = MonoTime();
            version (DebugZigbeeController)
                log.debugf("node {0,04x} is awake; resuming interview", node.id);
        }
        // This runs inside receive dispatch, so defer the scheduler pass to avoid re-entering
        // the transmit path. The pass also publishes any identity learned by an active interview.
        arm_timer(getTime());
    }

protected:

    override bool validate() const
        => _endpoint !is null;

    override CompletionStatus startup()
    {
        if (!_endpoint.running)
            return CompletionStatus.continue_;
        if (!_zigbee_profile && g_app.acquire_profile("zigbee", _zigbee_profile) == CompletionStatus.continue_)
            return CompletionStatus.continue_;
        foreach (ref sample; _sample_elements.values)
        {
            if (!_zigbee_profile || sample.schedule > _zigbee_profile.schedules.length)
                sample.schedule = 0;
            attach_model_element(sample.element, sample.access);
        }
        return CompletionStatus.complete;
    }

    override void online()
    {
        super.online();
        pump();
    }

    override CompletionStatus shutdown()
    {
        if (_timer_armed)
        {
            g_app.cancel(&timer_expired);
            _timer_armed = false;
        }

        // abort any outstanding interviews
        while (!_promises.empty)
        {
            Promise!bool* p = _promises.popBack();
            if (!p.finished)
                p.abort();
            free_promise(p);
        }

        // release, don't free: devices created from this profile borrow its strings
        if (_zigbee_profile)
        {
            g_app.release_profile(_zigbee_profile);
            _zigbee_profile = null;
        }

        tuya_dedup.clear();
        foreach (ref sample; _sample_elements.values)
            sample.element.unsubscribe(&on_samples);
        foreach (device; _bound_devices)
            device.detach_binding(this);
        _bound_devices.clear();

        return CompletionStatus.complete;
    }

    version (unittest)
    void set_test_running(bool up)
    {
        _state = up ? State.running : State.disabled;
    }

    void pump()
    {
        if (!running)
            return;

        for (size_t i = 0; i < _promises.length; )
        {
            if (_promises[i].finished)
            {
                free_promise(_promises[i]);
                _promises.remove(i);
            }
            else
                ++i;
        }

        if (!_endpoint.node.is_network_up)
        {
            // TODO: the interface has no state signal to subscribe to, so look again shortly;
            //       this only runs while the network is down
            arm_timer(getTime() + 1.seconds);
            return;
        }

        ZigbeeProtocolModule* zb = get_module!ZigbeeProtocolModule();
        MonoTime now = getTime();
        MonoTime next;

        foreach (ref NodeMap nm; zb.nodes_by_eui.values)
        {
            if (!nm.available)
                continue;

            if (_auto_create_devices && !nm.device_created && (nm.initialised & 0x80))
            {
                nm.device_created = true;
                if (nm.desc.type != NodeType.coordinator)
                    create_device(nm);
            }

            if (nm.scan_in_progress)
                continue;

            if (nm.retry_after != MonoTime() && now < nm.retry_after)
            {
                if (nm.retry_after != wake_only && (next == MonoTime() || nm.retry_after < next))
                    next = nm.retry_after;
                continue;
            }

            if (nm.initialised == 0xFF)
            {
                if (nm.device_created && _promises.length < MaxFibers && needs_priming(nm))
                {
                    nm.scan_in_progress = true;
                    _promises.pushBack(async(&do_prime_node, &nm));
                }
                else if (nm.device_created && _promises.length < MaxFibers && _zigbee_profile)
                {
                    if (_endpoint.node.on_pan(nm.pan_id) && zb.find_node(nm.pan_id, nm.id) is &nm && next_group(nm, now, next))
                    {
                        nm.scan_in_progress = true;
                        nm.sampling_window = MonoTime();
                        _promises.pushBack(async(&sample_group, &nm));
                    }
                }
                continue;
            }

            if (_promises.length >= MaxFibers)
                continue; // a finishing attempt pumps again, which picks this node up

            nm.scan_in_progress = true;
            _promises.pushBack(async(&do_node_interview, &nm));
        }

        foreach (ref unk; zb.unknown_nodes)
        {
            if (!unk.request)
            {
                uint request = zb.begin_request(unk, true);
                if (send_ieee_request(unk.id, PCP.ca, &probe_response, cast(void*)cast(size_t)request) < 0)
                {
                    unk.request = 0;
                    MonoTime retry = now + 1.seconds;
                    if (next == MonoTime() || retry < next)
                        next = retry;
                }
            }
        }

        // TODO: periodically read the software/build id's
        //       if they change (firmware update) we should re-interview the device to rebuild it's detail map

        arm_timer(next);
    }

    void arm_timer(MonoTime when)
    {
        if (when == MonoTime() || !running)
            return;
        if (_timer_armed)
        {
            if (_timer_at <= when)
                return;
            g_app.cancel(&timer_expired);
        }
        _timer_armed = true;
        _timer_at = when;
        g_app.schedule(when, &timer_expired);
    }

    void timer_expired(MonoTime)
    {
        _timer_armed = false;
        pump();
    }

    package(protocol.zigbee) void probe_response(ZigbeeResult result, ZDOStatus status, const(ubyte)[] message, void* user_data)
    {
        if (result == ZigbeeResult.pending)
            return;

        auto zb = get_module!ZigbeeProtocolModule;
        auto unk = zb.pending_request(user_data);
        if (!unk)
            return;
        if (result == ZigbeeResult.success && status == ZDOStatus.success && message.length >= 10 &&
            message[8..10].littleEndianToNative!ushort == unk.id)
        {
            const eui = EUI64(message[0..8]);
            if (eui != EUI64() && !eui.is_zigbee_broadcast)
            {
                zb.complete_request(*unk, eui);
                return;
            }
        }
        unk.request = 0;
    }

    final void add_sample_element(Element* element, EUI64 eui, ref const ElementDesc desc, ref const ElementDesc_Zigbee zb, ubyte endpoint)
    {
        ulong[2] key = make_sample_key(eui, endpoint, zb.cluster_id, zb.attribute_id, zb.manufacturer_code);
        assert(key !in _sample_elements, "TODO: support element duplicates?");
        SampleDesc sd;
        if (zb.desc != ushort.max)
            sd = desc_by_index(zb.desc);
        SampleElement* se = _sample_elements.insert(key, SampleElement(element, sd));
        se.access = cast(manager.element.Access)desc.access;
        se.eui = eui;
        se.endpoint = endpoint;
        se.cluster = zb.cluster_id;
        se.attribute = zb.attribute_id;
        se.manufacturer = zb.manufacturer_code;
        se.length = zb.length;
        se.tuya_type = zb.tuya_type;
        if (desc.schedule && zb.cluster_id != 0xEF00 && !(zb.cluster_id == 0x0500 && zb.attribute_id >= 0xFC00))
            se.schedule = desc.schedule;
        _sample_elements_by_element.insert(element, se);
    }

    final SampleElement* find_sample_element(EUI64 eui, ubyte endpoint, ushort cluster, ushort attribute, ushort manufacturer = 0)
    {
        ulong[2] key = make_sample_key(eui, endpoint, cluster, attribute, manufacturer);
        return key in _sample_elements;
    }

    final SampleElement* find_sample_element_tuya(EUI64 eui, ubyte endpoint, ushort dp)
        => find_sample_element(eui, endpoint, 0xEF00, dp);

    final void on_samples(ref const SampleUpdate update)
    {
        if (!update.value_ready)
            return;
        SampleElement** pse = update.element in _sample_elements_by_element;
        if (pse)
            set_value(**pse, update.value, update.timestamp);
    }

private:

    enum ZCLReply : ubyte
    {
        default_,
        sent,
        none,
    }

    struct SampleElement
    {
        Element* element;
        SampleDesc desc;
        manager.element.Access access;
        EUI64 eui;
        ubyte endpoint;
        ushort cluster;
        ushort attribute;
        ushort manufacturer;
        ubyte length;
        TuyaDataType tuya_type;
        ubyte schedule;
        ubyte failures;
        bool primed;
        bool bound;
        bool configured;
        bool rejected;
        uint attachment;
        MonoTime due;
    }

    struct TuyaDedup
    {
        MonoTime first;
        MonoTime last;
        ushort node;
        ushort tag;
    }

    Map!(ulong[2], SampleElement) _sample_elements;
    Map!(Element*, SampleElement*) _sample_elements_by_element;
    Array!Device _bound_devices;

    bool _auto_create_devices;
    bool _timer_armed;
    ushort tuya_txn_id = 1;

    ObjectRef!ZigbeeEndpoint _endpoint;
    Array!(Promise!bool*) _promises;
    MonoTime _timer_at;

    Array!NodeMap discover_nodes;
    Array!TuyaDedup tuya_dedup;

    Profile* _zigbee_profile;

    void attach_model_element(Element* element, manager.element.Access access)
    {
        Component component = element.parent;
        while (component && !component.is_device)
            component = component.parent;
        if (!component)
            return;
        Device device = cast(Device)cast(void*)component;
        if (access & manager.element.Access.write)
            element.subscribe(&on_samples);
        foreach (bound; _bound_devices)
        {
            if (bound is device)
            {
                device.attach_binding(this, element, access);
                return;
            }
        }
        _bound_devices ~= device;
        device.attach_binding(this, element, access);
    }

    ulong[2] make_sample_key(EUI64 eui, ubyte endpoint, ushort cluster, ushort attribute, ushort manufacturer = 0)
    {
        ulong[2] r;
        r[0] = eui.ul;
        r[1] = (ulong(endpoint) << 48) | (ulong(manufacturer) << 32) | (ulong(cluster) << 16) | attribute;
        return r;
    }

    ulong[2] make_sample_key_tuya(EUI64 eui, ubyte endpoint, ubyte dp)
        => make_sample_key(eui, endpoint, 0xEF00, dp);

    void write_decoded_sample(ref SampleElement e, ref const Variant decoded, const(void)[] wire, SysTime timestamp)
    {
        if (!e.desc.valid)
        {
            e.element.value(decoded, timestamp, &on_samples);
            return;
        }

        const(DataFormat)* fmt = e.desc.fmt;
        if (fmt.is_text)
        {
            if (decoded.isString)
            {
                if (e.element.format == e.desc.format)
                    e.element.write_sample(decoded.asString, timestamp, &on_samples);
                else
                    e.element.value(decoded, timestamp, &on_samples);
            }
            return;
        }

        if (fmt.is_scalar)
        {
            Scalar s;
            s.u = 0;
            if (!sample_record(wire, e.desc, s.raw[0 .. fmt.stride]))
                return;
            if (e.element.format == e.desc.format)
                e.element.write_record(s.raw[0 .. fmt.stride], timestamp, &on_samples);
            else
                e.element.value(box_record(s.raw.ptr, *fmt), timestamp, &on_samples);
            return;
        }

        ubyte[256] record = void;
        if (fmt.stride <= record.length && sample_record(wire, e.desc, record[0 .. fmt.stride]))
            e.element.value(box_record(record.ptr, *fmt), timestamp, &on_samples);
    }

    void apply_zone_status(EUI64 eui, ubyte endpoint, ushort cluster, ushort zone_status, SysTime timestamp)
    {
        static immutable ushort[7] bit_attrs = [ 0xFC00, 0xFC01, 0xFC02, 0xFC03, 0xFC06, 0xFC07, 0xFC09 ];
        static immutable ushort[7] bit_masks = [ 1, 2, 4, 8, 0x40, 0x80, 0x200 ];
        foreach (i; 0 .. bit_attrs.length)
        {
            if (SampleElement* e = find_sample_element(eui, endpoint, cluster, bit_attrs[i]))
                e.element.value((zone_status & bit_masks[i]) != 0, timestamp, &on_samples);
        }
    }

    void replay_known_attributes(ref NodeMap node)
    {
        foreach (ref ep; node.endpoints.values)
        {
            foreach (ref NodeMap.Cluster c; ep.clusters.values)
            {
                if (c.cluster_id == 0x0500)
                {
                    NodeMap.Attribute* zone_status = 2 in c.attributes;
                    if (zone_status && zone_status.last_updated != SysTime() && !zone_status.value.isNull)
                        apply_zone_status(node.eui, ep.endpoint, c.cluster_id, zone_status.value.as!ushort, zone_status.last_updated);
                }

                foreach (key; c.attributes.keys)
                {
                    ref a = c.attributes[key];
                    if (a.last_updated == SysTime() || a.value.isNull)
                        continue;
                    SampleElement* e = find_sample_element(node.eui, ep.endpoint, c.cluster_id, a.attribute_id, cast(ushort)(key >> 16));
                    if (!e)
                        continue;

                    // back to wire form, so the profile scales it like a live report
                    if (e.desc.valid && a.data_type >= ZCLDataType.bitmap8 && a.data_type <= ZCLDataType.enum16 && (a.value.isLong || a.value.isUlong))
                    {
                        ulong bits = a.value.isLong ? cast(ulong)a.value.asLong : a.value.asUlong;
                        auto wire = bits.nativeToLittleEndian;
                        size_t width = (a.data_type & 7) + 1;
                        write_decoded_sample(*e, a.value, wire[0 .. width], a.last_updated);
                    }
                    else if (e.desc.valid && (a.data_type == ZCLDataType.single_prec_float || a.data_type == ZCLDataType.double_prec_float))
                    {
                        ubyte[8] wire = void;
                        ptrdiff_t width = set_zcl_value(a.data_type, a.value, wire);
                        if (width > 0)
                            write_decoded_sample(*e, a.value, wire[0 .. width], a.last_updated);
                    }
                    else
                        e.element.value(a.value, a.last_updated, &on_samples);
                }
            }
        }
    }

    ZigbeeResult ieee_request(ushort dst, out EUI64 eui, PCP pcp = PCP.be)
    {
        ubyte[5] addr_req_msg = void;
        addr_req_msg[0] = 0;
        addr_req_msg[1..3] = dst.nativeToLittleEndian;
        addr_req_msg[3] = 0; // request type: single device response
        addr_req_msg[4] = 0; // start index

        ZDOResponse response;
        ZigbeeResult r = _endpoint.zdo_request(dst, ZDOCluster.ieee_addr_req, addr_req_msg[], response, pcp);
        if (r == ZigbeeResult.success && response.status == ZDOStatus.success && response.message.length >= 8)
            eui.b[] = response.message[0..8];
        return r;
    }

    int send_default_response(ushort dst, ubyte endpoint, ushort profile, ushort cluster, ref const ZCLHeader req, ubyte cmd, ubyte status, PCP pcp = PCP.ca)
    {
        const ubyte[2] msg = [ cmd, status ];
        return _endpoint.send_zcl_response(dst, endpoint, profile, cluster, ZCLCommand.default_response, req, msg[], pcp);
    }

    int send_ieee_request(ushort dst, PCP pcp = PCP.be, ZDOResponseHandler response_hander = null, void* user_data = null)
    {
        ubyte[5] addr_req_msg = void;
        addr_req_msg[0] = 0;
        addr_req_msg[1..3] = dst.nativeToLittleEndian;
        addr_req_msg[3] = 0; // request type: single device response
        addr_req_msg[4] = 0; // start index
        return _endpoint.send_zdo_message(dst, ZDOCluster.ieee_addr_req, addr_req_msg[], pcp, response_hander, user_data);
    }

    ZCLStatus apply_reports(ref NodeMap node, ref const APSFrame aps, ushort manufacturer, const(ubyte)[] payload, SysTime timestamp)
    {
        ref ep = node.get_endpoint(aps.src_endpoint);
        if (!ep.profile_id)
            ep.profile_id = aps.profile_id;
        ref cluster = ep.get_cluster(aps.cluster_id);

        while (payload.length)
        {
            if (payload.length < 3)
                return ZCLStatus.malformed_command;
            ushort id = payload[0 .. 2].littleEndianToNative!ushort;
            auto type = cast(ZCLDataType)payload[2];
            Variant value;
            ptrdiff_t taken = get_zcl_value(type, payload[3 .. $], value);
            if (taken < 0)
                return ZCLStatus.malformed_command;

            auto wire = payload[3 .. 3 + taken];
            payload = payload[3 + taken .. $];
            SampleElement* e = find_sample_element(node.eui, aps.src_endpoint, aps.cluster_id, id, manufacturer);
            if (e && e.schedule && _zigbee_profile && e.attachment == node.attachment &&
                (e.configured || e.failures >= report_attempts))
            {
                ref policy = _zigbee_profile.schedules[e.schedule - 1];
                if (policy.rate == Frequency.report)
                {
                    // Some devices refuse the setup and report anyway.
                    e.configured = true;
                    e.primed = e.rejected = false;
                    e.failures = 0;
                    e.due = getTime() + (policy.settings.maximum + 10).seconds;
                }
            }
            if (is_non_value(type, wire))
                continue;

            ref attr = cluster.get_attribute(id, manufacturer);
            attr.data_type = type;
            attr.value = value.move;
            attr.last_updated = timestamp;
            if (e)
                write_decoded_sample(*e, attr.value, wire, timestamp);

            version (DebugZigbeeController)
                log.debugf("{0,04x}:{1,02x} report {2}:{3,04x}:{4,04x} = {5}", aps.src, aps.src_endpoint, aps.profile_id.profile_name, aps.cluster_id, id, attr.value);
        }
        return ZCLStatus.success;
    }

    void message_handler(ref const APSFrame aps, const(void)[] message, MonoTime timestamp)
    {
        if (message.length < ZCLHeader.min_length)
            return;

        ZCLHeader zcl;
        ptrdiff_t bytes = message.decode_zcl_header(zcl);
        if (bytes < 0)
            return; // TODO: should we send malformed_command default response?
        const(ubyte)[] payload = cast(ubyte[])message[bytes..$]; // get the payload...
        ubyte[138] response = void; // complete message, nothing to report...

        NodeMap* nm = get_module!ZigbeeProtocolModule.find_node(aps.pan_id, aps.src);
        if (!nm)
        {
            version (DebugZigbeeController)
                log.warningf("Received ZCL message from unknown device {0,04x}", aps.src);
        }

        ZCLStatus status = ZCLStatus.success;
        ZCLReply reply = ZCLReply.default_;

        // Every decoded command owes a Default Response unless the sender disabled it or the
        // handler explicitly sent/consumed a more specific response. This guard also runs through
        // duplicate and malformed-command returns, where acknowledging the frame is essential to
        // stop the sender retrying an event that we already processed.
        scope(exit)
        {
            if (reply == ZCLReply.default_ && !(zcl.control & ZCLControlFlags.disable_default_response))
            {
                int tag = send_default_response(aps.src, aps.src_endpoint, aps.profile_id, aps.cluster_id, zcl, zcl.command, status);
                version (DebugZigbeeController)
                    log.debugf("{0,04x}:{1,02x} ZCL default response seq={2} cmd={3,02x} status={4,02x} tag={5}", aps.src, aps.src_endpoint, zcl.seq, zcl.command, status, tag);
            }
        }

        if (!zcl.cluster_local)
        {
            outer: switch (zcl.command) with (ZCLCommand)
            {
                case read_attributes:
                    size_t num_attrs = payload.length / 2;
                    size_t offset = 0;
                    foreach (i; 0 .. num_attrs)
                    {
                        ushort attr_id = payload[i*2 .. i*2 + 2][0..2].littleEndianToNative!ushort;
                        response[offset..offset + 2] = attr_id.nativeToLittleEndian;
                        offset += 2;

                        ptrdiff_t len;
                        switch (aps.cluster_id)
                        {
                            case 0x0000: // basic cluster
                                switch (attr_id)
                                {
                                    case 0x0000: // zcl version
                                        len = write_attribute(response[offset .. $], ubyte(3)); // ZCL version 3
                                        goto check_write;
                                    case 0x0001: // application version
                                        // TODO: patch an actual app version through to this...
                                        len = write_attribute(response[offset .. $], ubyte(0)); // app version 0
                                        goto check_write;
                                    case 0x0002: // stack version
                                        len = write_attribute(response[offset .. $], ubyte(0)); // stack version 0
                                        goto check_write;
                                    case 0x0003: // hw version
                                        len = write_attribute(response[offset .. $], ubyte(0)); // hw version 0
                                        goto check_write;
                                    case 0x0004: // manufacturer name
                                        len = write_attribute(response[offset .. $], "OpenWatt");
                                        goto check_write;
                                    case 0x0005: // model identifier
                                        len = write_attribute(response[offset .. $], "OpenWatt"); // TODO: better name?
                                        goto check_write;
                                    case 0x0007: // power source
                                        len = write_attribute(response[offset .. $], ZCLPowerSource.mains_single_phase); // mains powered
                                        goto check_write;
                                    case 0x0012: // device enabled
                                        len = write_attribute(response[offset .. $], true);
                                        goto check_write;
                                    case 0x4000: // sw-build-id
                                        len = write_attribute(response[offset .. $], "ow-zb-1.0.0"); // TODO: better version string?
                                        goto check_write;
                                    case 0xFFFD: // cluster revision
                                        len = write_attribute(response[offset .. $], ushort(1));
                                        goto check_write;
                                    default:
                                        goto unknown_attribute;
                                }
                                break;

                            case 0x0001: // power configuration cluster
                                switch (attr_id)
                                {
                                    default:
                                        goto unknown_attribute;
                                }
                                break;

                            case 0x000A: // time cluster
                                switch (attr_id)
                                {
                                    case 0x0000: // time
                                        len = write_attribute(response[offset .. $], get_zigbee_time(), ZCLDataType.utc_time);
                                        goto check_write;
                                    case 0x0001: // time status
                                        len = write_attribute(response[offset .. $], ubyte(7), ZCLDataType.bitmap8); // synchronized, master, master zone dst
                                        goto check_write;
                                    case 0x0002: // time zone
                                        len = write_attribute(response[offset .. $], int(0));
                                        goto check_write;
                                    default:
                                        goto unknown_attribute;
                                }
                                break;

                            check_write:
                                if (len < 0)
                                {
                                    status = ZCLStatus.insufficient_space;
                                    break outer;
                                }
                                offset += len;
                                break;

                            default: unknown_attribute:
                                response[offset] = ZCLStatus.unsupported_attribute;
                                offset += 1;
                                version (DebugZigbeeController)
                                    log.debugf("{0,04x}:{1,02x} read unknown attribute {2}:{3,04x}:{4,04x}", aps.src, aps.src_endpoint, aps.profile_id.profile_name, aps.cluster_id, attr_id);
                                break;
                        }
                    }

                    _endpoint.send_zcl_response(aps.src, aps.src_endpoint, aps.profile_id, aps.cluster_id, ZCLCommand.read_attributes_response, zcl, response[0..offset]);
                    reply = ZCLReply.sent;
                    return;

                case write_attributes, configure_reporting, read_reporting_configuration:
                    // DOES CONTROLLER HAVE ANY RECORDS?
                    status = ZCLStatus.unsup_cluster_command;
                    break;

                case write_attributes_no_response:
                    // DOES CONTROLLER HAVE ANY RECORDS TO WRITE?
                    reply = ZCLReply.none;
                    return; // no response expected...

                case discover_attributes:
                    if (payload.length < 3)
                    {
                        status = ZCLStatus.malformed_command;
                        break;
                    }

                    ushort start_attr = payload[0..2].littleEndianToNative!ushort;
                    ubyte max_attrs = payload[2];

                    // DOES CONTROLLER HAVE ANY RECORDS TO REPORT?

                    response[0] = 1; // complete message, nothing to report...

                    _endpoint.send_zcl_response(aps.src, aps.src_endpoint, aps.profile_id, aps.cluster_id, ZCLCommand.discover_attributes_response, zcl, response[0..1]);
                    reply = ZCLReply.sent;
                    return;

                case discover_attributes_extended:
                    if (payload.length < 3)
                    {
                        status = ZCLStatus.malformed_command;
                        break;
                    }

                    ushort start_attr = payload[0..2].littleEndianToNative!ushort;
                    ubyte max_attrs = payload[2];

                    // DOES CONTROLLER HAVE ANY RECORDS TO REPORT?

                    response[0] = 1; /// complete message, nothing to report...

                    _endpoint.send_zcl_response(aps.src, aps.src_endpoint, aps.profile_id, aps.cluster_id, ZCLCommand.discover_attributes_extended_response, zcl, response[0..1]);
                    reply = ZCLReply.sent;
                    return;

                case read_attributes_response:
                    // my request for attributes returned...
                    version (DebugZigbeeController)
                        log.debugf("{0,04x}:{1,02x} UNEXPECTED read_attributes_response {2}:{3,04x}", aps.src, aps.src_endpoint, aps.profile_id.profile_name, aps.cluster_id);
                    reply = ZCLReply.none;
                    return;

                case write_attributes_response:
                    // my request to write attributes returned...
                    reply = ZCLReply.none;
                    return;

                case discover_attributes_response:
                    // my request to discover attributes returned...
                    version (DebugZigbeeController)
                        log.debugf("{0,04x}:{1,02x} UNEXPECTED discover_attributes_response {2}:{3,04x}", aps.src, aps.src_endpoint, aps.profile_id.profile_name, aps.cluster_id);
                    reply = ZCLReply.none;
                    return;

                case discover_attributes_extended_response:
                    // my request to discover attributes returned...
                    version (DebugZigbeeController)
                        log.debugf("{0,04x}:{1,02x} UNEXPECTED discover_attributes_extended_response {2}:{3,04x}", aps.src, aps.src_endpoint, aps.profile_id.profile_name, aps.cluster_id);
                    reply = ZCLReply.none;
                    return;

                case configure_reporting_response:
                    // my request to configure reporting returned...
                    reply = ZCLReply.none;
                    return;

                case read_reporting_configuration_response:
                    // my request to read reporting configuration returned...
                    reply = ZCLReply.none;
                    return;

                case report_attributes:
                    if (!nm)
                        break;

                    status = apply_reports(*nm, aps, zcl.manufacturer_code, payload, cast(SysTime)timestamp);
                    return;

                case default_response:
                    // response to my previous command...
                    // check failure status and log?
                    reply = ZCLReply.none;
                    return;

                default:
                    version (DebugZigbeeController)
                        log.debugf("{0,04x}:{1,02x} sent unsupported command {2}:{3,04x} cmd: {4,02x}", aps.src, aps.src_endpoint, aps.profile_id.profile_name, aps.cluster_id, zcl.command);
                    break;
            }
        }
        else
        {
            ZCLCommand cmd = cast(ZCLCommand)(zcl.command | 0x4000);

            switch (aps.cluster_id)
            {
                case 0:
                    if (cmd == ZCLCommand.factory_reset)
                        log.debugf("{0,04x}:{1,02x} sent UNSUPPORTED factory reset command...", aps.src, aps.src_endpoint);
                    break;

                case 0x500: // IAS Zone
                    if (cmd == ZCLCommand.ias_zone_status_change)
                    {
                        if (payload.length < 6)
                        {
                            status = ZCLStatus.malformed_command;
                            break;
                        }

                        ushort zone_status = payload[0..2].littleEndianToNative!ushort;
                        ubyte extended_status = payload[2];
                        ubyte zone_id = payload[3];
                        ushort delay = payload[4..6].littleEndianToNative!ushort;

                        if (nm)
                        {
                            SysTime now = getSysTime();

                            ref NodeMap.Endpoint ep = nm.get_endpoint(aps.src_endpoint);
                            if (ep.profile_id == 0)
                                ep.profile_id = aps.profile_id;
                            ref NodeMap.Cluster cluster = ep.get_cluster(aps.cluster_id);

                            ref attr_status = cluster.get_attribute(2);
                            attr_status.value = zone_status;
                            attr_status.last_updated = now;

                            // update some synthetic attributes under the 500 cluster...
                            ref attr_zone = cluster.get_attribute(0xFC10);
                            attr_zone.value = zone_id;
                            attr_zone.last_updated = now;
                            ref attr_delay = cluster.get_attribute(0xFC20);
                            attr_delay.value = delay;
                            attr_delay.last_updated = now;

                            apply_zone_status(nm.eui, aps.src_endpoint, aps.cluster_id, zone_status, now);
                            if (SampleElement* e = find_sample_element(nm.eui, aps.src_endpoint, aps.cluster_id, 0xFC10))
                                e.element.value = zone_id;
                            if (SampleElement* e = find_sample_element(nm.eui, aps.src_endpoint, aps.cluster_id, 0xFC20))
                                e.element.value = delay;
                        }

                        version (DebugZigbeeController)
                            log.debugf("{0,04x}:{1,02x} sent IAS zone: status={2,04x} ext={3,02x} zone={4} delay={5}", aps.src, aps.src_endpoint, zone_status, extended_status, zone_id, delay);
                        return;
                    }
                    else if (cmd == ZCLCommand.ias_zone_enroll_request)
                    {
                        if (nm)
                        {
                            ref ep = nm.get_endpoint(aps.src_endpoint);
                            if (ep.profile_id == 0)
                                ep.profile_id = aps.profile_id;
                            ep.get_cluster(aps.cluster_id);
                            ep.mark_ias_enrolled();
                        }
                        ubyte[2] enroll_response = [0x00, 0x00];
                        _endpoint.send_zcl_response(aps.src, aps.src_endpoint, aps.profile_id, aps.cluster_id, ZCLCommand.ias_zone_enroll_response, zcl, enroll_response[], PCP.ca);
                        reply = ZCLReply.sent;

                        version (DebugZigbeeController)
                        {
                            ushort zone_type = payload.length >= 2 ? payload[0..2].littleEndianToNative!ushort : 0;
                            writeDebugf("ZigbeeController: {0,04x}:{1,02x} IAS Zone Enroll Request: zone_type={2,04x}, accepted", aps.src, aps.src_endpoint, zone_type);
                        }
                        return;
                    }
                    else
                    {
                        version (DebugZigbeeController)
                            writeDebugf("ZigbeeController: {0,04x}:{1,02x} unknown IAS zone command {2}", aps.src, aps.src_endpoint, cast(ubyte)zcl.command);
                    }
                    break;

                case 0xEF00: // Tuya
                    if (payload.length < 2)
                    {
                        status = ZCLStatus.malformed_command;

                        version (DebugZigbeeController)
                            log.debugf("{0,04x}:{1,02x} sent malformed Tuya command {2,02x}", aps.src, aps.src_endpoint, cast(ubyte)zcl.command);
                        break;
                    }
                    ushort tuya_seq = payload[0..2].bigEndianToNative!ushort;

                    // Tuya messages are spammy!
                    MonoTime now = getTime();
                    bool duplicate = false;
                    for (size_t d = 0; d < tuya_dedup.length; )
                    {
                        ref dedup = tuya_dedup[d];
                        if (now - dedup.last > 2.seconds || now - dedup.first > 10.seconds)
                        {
                            tuya_dedup.remove(d);
                            continue;
                        }
                        if (dedup.node == aps.src && dedup.tag == tuya_seq)
                        {
                            dedup.last = now;
                            duplicate = true;
                        }
                        ++d;
                    }
                    if (duplicate)
                        return; // suppress duplicate application data; scope(exit) still ACKs it
                    tuya_dedup.pushBack(TuyaDedup(now, now, aps.src, tuya_seq));

                    switch (cmd) with (ZCLCommand)
                    {
                        case tuya_data_request:
                            status = ZCLStatus.unsup_cluster_command;
                            return;

                        case tuya_data_response, tuya_data_report:
                            TuyaDP dp = parse_dp(payload[2 .. $]);
                            if (!dp.dp_data.length)
                            {
                                status = ZCLStatus.malformed_command;
                                return;
                            }
                            Variant v;
                            if (!decode_dp(dp, v))
                            {
                                log.warningf("Zigbee: malformed or unsupported Tuya DP {0} type {1} from {2,04x}", dp.dp_id, dp.dp_type, aps.src);
                                status = ZCLStatus.malformed_command;
                                return;
                            }
                            version (DebugZigbeeController)
                                log.debugf("{0,04x}:{1,02x} Tuya seq={2} cmd={3,02x} dp{4} = {5} ({6})", aps.src, aps.src_endpoint, tuya_seq, zcl.command, dp.dp_id, v, dp.dp_type);
                            if (nm)
                            {
                                nm.tuya_datapoints[dp.dp_id] = v;
                                if (SampleElement* e = find_sample_element_tuya(nm.eui, aps.src_endpoint, dp.dp_id))
                                    write_decoded_sample(*e, v, dp.dp_data, cast(SysTime)timestamp);
                            }
                            return;

                        case tuya_mcu_version_req:
                            // TODO: this seems odd? why is someone asking us for this? just ignore it?
                            return;

                        case tuya_mcu_version_rsp:
                            if (payload.length < 3)
                            {
                                status = ZCLStatus.malformed_command;
                                return;
                            }
                            log.infof("{0,04x}:{1,02x} Tuya MCU version {2}.{3}.{4}", aps.src, aps.src_endpoint, payload[0], payload[1], payload[2]);
                            log.warning("TODO: record the version into a synthetic attribute!!"); // ie, EF00:FC00?
                            return;

                        case tuya_mcu_sync_time:
                            uint time_secs = get_zigbee_time();
                            response[0..2] = tuya_seq.nativeToBigEndian;
                            response[2..6] = time_secs.nativeToBigEndian; // TODO: CONFIRM is big or little endian??
                            response[6..10] = time_secs.nativeToBigEndian;
                            _endpoint.send_zcl_response(aps.src, aps.src_endpoint, aps.profile_id, aps.cluster_id, cmd, zcl, response[0..10]);
                            reply = ZCLReply.sent;
                            return;

                        default:
                            version (DebugZigbeeController)
                                log.debugf("{0,04x}:{1,02x} sent unsupported Tuya command {2,02x}", aps.src, aps.src_endpoint, cast(ubyte)zcl.command);
                            status = ZCLStatus.unsup_cluster_command;
                            return;
                    }
                    break;

                default:
                    break;
            }

            version (DebugZigbeeController)
                log.debugf("{0,04x}:{1,02x} sent unsupported cluster command {2}:{3,04x} cmd: {4,02x}", aps.src, aps.src_endpoint, aps.profile_id.profile_name, aps.cluster_id, zcl.command);
        }
    }

    void set_value(ref SampleElement e, ref const Variant val, SysTime timestamp)
    {
        if (!(e.access & manager.element.Access.write))
            return;

        switch (e.cluster)
        {
            case 0x0006: // on/off
                if (e.attribute == 0)
                {
                    // on/off attribute must be translated to on/off command
                    bool on = val.as!bool;
                    ZCLCommand cmd = on ? ZCLCommand.onoff_on : ZCLCommand.onoff_off;

                    // TODO: we should request an ACK!!!

                    _endpoint.send_zcl_message(e.eui, e.endpoint, 0x0104, 0x0006, cmd, APSFlags.none, null, PCP.vo);
                    break;
                }
                goto default;

            case 0xEF00: // Tuya
                // attribute id is Tuya datapoint
                ubyte[256] buffer = void;
                ushort txn = tuya_txn_id;
                buffer[0..2] = txn.nativeToBigEndian;
                tuya_txn_id++;
                tuya_txn_id += tuya_txn_id == 0;

                assert(e.attribute < 256, "Invalid Tuya DP id!");
                ptrdiff_t len = encode_dp(cast(ubyte)e.attribute, val, e.tuya_type, e.desc, e.length, buffer[2 .. $]);
                if (len <= 0)
                    break; // failed?!

                // TODO: we should request an ACK!!!

                int tag = _endpoint.send_zcl_message(e.eui, e.endpoint, 0x0104, 0xEF00, ZCLCommand.tuya_data_request, APSFlags.none, buffer[0..2+len], PCP.vo);
                version (DebugZigbeeController)
                    log.debugf("{0} Tuya write txn={1} dp{2} = {3} tag={4}", e.eui, txn, e.attribute, val, tag);
                break;

            default:
                // should we use a generic write_attributes?
                break;
        }
    }

    void create_device(ref NodeMap node)
    {
        if (_zigbee_profile)
        {
            MutableString!0 fingerprint = node.get_fingerprint;
            if (fingerprint[] != "::0.0") // don't attempt the default fingerprint
            {
                import urt.encoding : hex_encode;
                char[] eui_string = cast(char[])talloc(16);
                node.eui.b[].hex_encode(eui_string);
                const char[] id = tconcat("zb_", eui_string.to_lower);

                // see if we can create one for this fingerprint
                Device device = create_device_from_profile(*_zigbee_profile, fingerprint[], id, null, (Device device, Element* e, ref const ElementDesc desc, ubyte endpoint) {
                    import protocol.zigbee : zb_section_kind;

                    if (desc.kind != zb_section_kind)
                        return FormatId.invalid;
                    ref const ElementDesc_Zigbee zb = _zigbee_profile.get_section!ElementDesc_Zigbee(zb_section_kind, desc.element);
                    if (zb.desc == ushort.max)
                        return FormatId.invalid;
                    SampleDesc sample_desc = desc_by_index(zb.desc);
                    if (!e.format.valid)
                        e.format = sample_desc.format;
                    add_sample_element(e, node.eui, desc, zb, endpoint);
                    attach_model_element(e, cast(manager.element.Access)desc.access);

                    return sample_desc.format;
                });

                if (!device)
                {
                    log.warning("failed to create device for node ", node.eui, " with fingerprint: ", fingerprint[]);
                    return;
                }
                node.device = device;
                node.seen();

                DeviceBuilder builder = device.edit();
                builder.constant("status.network.mode", StringLit!"zigbee");
                builder.constant("status.network.zigbee.eui", node.eui);
                builder.element("status.network.zigbee.address", register_value_format(node.id)).value = node.id;
                builder.element("status.network.zigbee.rssi", register_value_format!byte());
                builder.element("status.network.zigbee.lqi", register_value_format!ubyte());

                // set component templates for components we ma have created
                Component c = device.find_component("status");
                c.template_ = StringLit!"DeviceStatus";
                c = device.find_component("status.network");
                c.template_ = StringLit!"Network";
                c = device.find_component("status.network.zigbee");
                c.template_ = StringLit!"Zigbee";

                builder.commit();
                replay_known_attributes(node);
                return;
            }
        }

        // otherwise, interrogate and create something
        // TODO: ...?

        log.warning("no fingerprint match for node ", node.eui);
    }

    // a timeout means the node acked the frame and then failed to answer: it is awake and the reply
    // was lost, so try again. a delivery failure means it never heard us, and repeating is pure noise
    ZigbeeResult try_thrice(scope ZigbeeResult delegate() nothrow @nogc fn)
    {
        ZigbeeResult res;
        for (size_t attempt = 0; attempt < 3; ++attempt)
        {
            res = fn();
            if (res != ZigbeeResult.timeout)
                break;
        }
        return res;
    }

    static uint poll_seconds(Frequency rate)
    {
        return rate == Frequency.low ? 60 : rate == Frequency.medium ? 10 : 1;
    }

    bool next_group(ref NodeMap node, MonoTime now, ref MonoTime next)
    {
        bool sleepy = node.desc.type == NodeType.sleepy_end_device;
        if (sleepy && node.sampling_window <= now)
            return false;

        ulong first = ulong.max, after = ulong.max;
        foreach (ref key; _sample_elements.keys)
        {
            if (key[0] != node.eui.ul)
                continue;
            ref e = _sample_elements[key];
            if (!e.schedule)
                continue;
            if (e.attachment != node.attachment)
            {
                e.attachment = node.attachment;
                e.primed = e.bound = e.configured = e.rejected = false;
                e.failures = 0;
                e.due = MonoTime();
            }
            if (e.rejected)
                continue;
            auto ep = e.endpoint in node.endpoints;
            if (!ep || !ep.profile_id || !ep.has_cluster(e.cluster))
                continue;
            if (e.due > now)
            {
                if (!sleepy && (next == MonoTime() || e.due < next))
                    next = e.due;
                continue;
            }
            if (key[1] < first)
                first = key[1];
            if (key[1] > node.sampling_cursor && key[1] < after)
                after = key[1];
        }
        if (first == ulong.max)
            return false;
        node.sampling_cursor = after == ulong.max ? first : after;
        return true;
    }

    enum ubyte report_attempts = 3; // after which the attribute is read instead

    static void read_instead(ref SampleElement item, ushort interval, MonoTime now)
    {
        item.failures = report_attempts;
        item.due = now + interval.seconds;
    }

    enum Action : ubyte { read, bind, configure }

    struct Batch
    {
        enum capacity = 4;
        Action action;
        ushort[capacity] ids;
        SampleElement*[capacity] items;
        bool[capacity] unknown;
        size_t count;
        ubyte[64] bytes;
        size_t length;
    }

    bool prepare_batch(ref NodeMap node, ref SampleElement seed, MonoTime now, out Batch batch)
    {
        ref cluster = node.endpoints[seed.endpoint].clusters[seed.cluster];
        bool report = _zigbee_profile.schedules[seed.schedule - 1].rate == Frequency.report;
        bool included;
        foreach (ref item; _sample_elements.values)
        {
            if (batch.count == Batch.capacity)
                break;
            if (!included && batch.count == Batch.capacity - 1 && &item !is &seed)
                continue;
            if (!item.schedule || item.eui != seed.eui || item.endpoint != seed.endpoint ||
                item.cluster != seed.cluster || item.manufacturer != seed.manufacturer ||
                item.rejected || item.due > now)
                continue;
            ref policy = _zigbee_profile.schedules[item.schedule - 1];
            if ((policy.rate == Frequency.report) != report)
                continue;

            uint id = (uint(item.manufacturer) << 16) | item.attribute;
            auto attr = id in cluster.attributes;
            bool unknown = !attr || attr.access == ZCLAccess.unknown;
            bool read = !report || item.failures >= report_attempts ||
                        (!item.primed && (unknown || (attr.access & ZCLAccess.read)));
            if (!unknown && !(attr.access & (read ? ZCLAccess.read : ZCLAccess.report)))
            {
                if (read)
                    item.rejected = true;
                else
                    read_instead(item, policy.settings.maximum, now);
                continue;
            }

            Action action = Action.read;
            size_t len;
            auto buffer = batch.bytes[batch.length..$];
            if (read)
            {
                buffer[0..2] = item.attribute.nativeToLittleEndian;
                len = 2;
            }
            else
            {
                action = item.bound ? Action.configure : Action.bind;
                len = attr ? reporting_record(buffer, item.attribute, attr.data_type, policy.settings) : 0;
                if (!len)
                {
                    read_instead(item, policy.settings.maximum, now);
                    continue;
                }
            }
            if (batch.count && batch.action != action)
                continue;
            included |= &item is &seed;
            batch.action = action;
            batch.length += len;
            batch.items[batch.count] = &item;
            batch.unknown[batch.count] = unknown;
            batch.ids[batch.count++] = item.attribute;
        }
        return batch.count != 0;
    }

    static void bind_request(ref ubyte[22] req, EUI64 source, ubyte ep, ushort cluster, EUI64 target, ubyte endpoint)
    {
        req[0] = 0;
        req[1..9] = source.b[];
        req[9] = ep;
        req[10..12] = cluster.nativeToLittleEndian;
        req[12] = 3;
        req[13..21] = target.b[];
        req[21] = endpoint;
    }

    void finish_batch(ref Batch batch, const(ZCLStatus)[] results, MonoTime now)
    {
        foreach (i, item; batch.items[0..batch.count])
        {
            if (item.due > now)
                continue; // a report arrived while this was in flight
            auto status = results[i];
            ref policy = _zigbee_profile.schedules[item.schedule - 1];
            bool report = policy.rate == Frequency.report;
            if (batch.action == Action.read)
            {
                if (report && item.failures < report_attempts)
                {
                    // A failed read says nothing about whether the device can report.
                    item.primed = true;
                    item.due = now;
                }
                else if (unsupported(status))
                    item.rejected = true;
                else
                    item.due = now + (report ? policy.settings.maximum : poll_seconds(policy.rate)).seconds;
            }
            else if (status == ZCLStatus.success)
            {
                if (batch.action == Action.configure)
                {
                    // An acknowledgement alone does not prove that reports will arrive.
                    item.configured = true;
                    item.primed = false;
                    item.failures = batch.unknown[i] ? report_attempts : cast(ubyte)(item.failures + 1);
                    item.due = now + (policy.settings.maximum + 10).seconds;
                }
                else
                {
                    item.failures = 0;
                    item.due = now;
                }
            }
            else if (unsupported(status) || (batch.action == Action.configure && batch.unknown[i]) ||
                     ++item.failures >= report_attempts)
                read_instead(*item, policy.settings.maximum, now);
            else
                item.due = now + (5 * item.failures).seconds;
        }
    }

    bool sample_group(NodeMap* node)
    {
        scope(exit)
        {
            node.scan_in_progress = false;
            arm_timer(getTime());
        }

        auto zb = get_module!ZigbeeProtocolModule;
        ushort pan = node.pan_id;
        ushort id = node.id;
        uint attachment = node.attachment;
        bool current()
        {
            return node.available && node.attachment == attachment && node.id == id &&
                   node.pan_id == pan && zb.find_node(pan, id) is node && _endpoint.node.on_pan(pan);
        }

        ulong[2] key = [node.eui.ul, node.sampling_cursor];
        auto seed = key in _sample_elements;
        Batch batch;
        if (!seed || !current() || !prepare_batch(*node, *seed, getTime(), batch))
            return false;

        ZCLStatus[Batch.capacity] results = ZCLStatus.failure;
        auto statuses = results[0..batch.count];
        if (batch.action == Action.bind)
        {
            ubyte[22] request;
            bind_request(request, node.eui, seed.endpoint, seed.cluster, _endpoint.node.eui, _endpoint.endpoint);
            ZDOResponse reply;
            auto r = _endpoint.zdo_request(id, ZDOCluster.bind_req, request[], reply, PCP.bk);
            if (!current() || r == ZigbeeResult.aborted)
                return false;
            if (r == ZigbeeResult.success)
            {
                if (reply.status == ZDOStatus.success)
                {
                    foreach (ref e; _sample_elements.values)
                        if (e.eui == seed.eui && e.cluster == seed.cluster && e.endpoint == seed.endpoint)
                            e.bound = true;
                    statuses[] = ZCLStatus.success;
                }
                else if (reply.status == ZDOStatus.not_supported || reply.status == ZDOStatus.invalid_ep)
                    statuses[] = ZCLStatus.unsupported_attribute;
            }
        }
        else
        {
            auto cmd = batch.action == Action.read ? ZCLCommand.read_attributes : ZCLCommand.configure_reporting;
            ushort profile = node.endpoints[seed.endpoint].profile_id;
            ZCLResponse reply;
            auto r = _endpoint.zcl_request(id, seed.endpoint, profile, seed.cluster, cmd, 0,
                                           batch.bytes[0..batch.length], reply, PCP.bk, seed.manufacturer);
            if (!current() || r == ZigbeeResult.aborted)
                return false;
            if (r == ZigbeeResult.success)
            {
                auto msg = reply.message[];
                if (reply.hdr.command == ZCLCommand.default_response && msg.length == 2 && msg[0] == cmd &&
                    msg[1] != ZCLStatus.success)
                    statuses[] = cast(ZCLStatus)msg[1];
                else if (batch.action == Action.configure && reply.hdr.command == ZCLCommand.configure_reporting_response)
                {
                    if (!reporting_results(msg, batch.ids[0..batch.count], statuses))
                        statuses[] = ZCLStatus.failure;
                }
                else if (batch.action == Action.read && reply.hdr.command == ZCLCommand.read_attributes_response)
                    apply_read_response(*node, seed.endpoint, seed.cluster, msg, getSysTime(), seed.manufacturer, batch.ids[0..batch.count], statuses);
            }
        }
        finish_batch(batch, statuses, getTime());

        version (DebugZigbeeController)
        {
            if (batch.action != Action.read)
                foreach (i, attribute; batch.ids[0..batch.count])
                    log.debugf("{0,04x}:{1,02x} {2} reporting {3,04x}:{4,04x} status={5,02x}", id, seed.endpoint, batch.action == Action.bind ? "bind" : "configure", seed.cluster, attribute, cast(ubyte)statuses[i]);
        }
        return true;
    }

    // Sleepy nodes only report changes, so read still-empty profile elements while they are awake.
    void prime_elements(NodeMap* node)
    {
        if (node.desc.type != NodeType.sleepy_end_device)
            return;

        align(size_t.sizeof) ubyte[128] req = void;
        ZCLResponse res;

        foreach (ref probe_key; _sample_elements.keys)
        {
            ref SampleElement probe = _sample_elements[probe_key];
            if (!element_needs_prime_read(probe, *node))
                continue;

            bool first = true;
            foreach (ref other_key; _sample_elements.keys)
            {
                if (other_key[0] != probe_key[0])
                    continue;
                if ((other_key[1] >> 16) != (probe_key[1] >> 16))
                    continue;
                if (other_key[1] >= probe_key[1])
                    continue;
                if (!element_needs_prime_read(_sample_elements[other_key], *node))
                    continue;
                first = false;
                break;
            }
            if (!first)
                continue;

            ushort profile = 0x0104;
            if (NodeMap.Endpoint* ep = probe.endpoint in node.endpoints)
                if (ep.profile_id)
                    profile = ep.profile_id;

            if (probe.cluster == 0x0500)
            {
                prime_zone_status(node, probe.endpoint, profile);
                continue;
            }

            size_t n;
            foreach (ref SampleElement e; _sample_elements.values)
            {
                if (e.endpoint != probe.endpoint || e.cluster != probe.cluster || !element_needs_prime_read(e, *node))
                    continue;
                if (n + ushort.sizeof > req.length)
                    break;
                storeLittleEndian(cast(ushort*)(req.ptr + n), e.attribute);
                n += ushort.sizeof;
            }
            if (n == 0)
                continue;

            ZigbeeResult r = _endpoint.zcl_request(node.id, probe.endpoint, profile, probe.cluster, ZCLCommand.read_attributes, 0, req[0 .. n], res, PCP.bk);
            if (r != ZigbeeResult.success || res.hdr.command != ZCLCommand.read_attributes_response)
                continue;

            apply_read_response(*node, probe.endpoint, probe.cluster, res.message[], getSysTime());
        }
    }

    void apply_read_response(ref NodeMap node, ubyte endpoint, ushort cluster, const(ubyte)[] msg, SysTime now, ushort manufacturer = 0, const(ushort)[] ids = null, ZCLStatus[] results = null)
    {
        while (msg.length >= 3)
        {
            ushort attr_id = msg[0..2].littleEndianToNative!ushort;
            auto status = cast(ZCLStatus)msg[2];
            msg = msg[3 .. $];
            size_t index;
            while (index < ids.length && ids[index] != attr_id)
                ++index;
            if (ids.length && index == ids.length)
                return;
            if (status != ZCLStatus.success)
            {
                if (results.length)
                    results[index] = status;
                continue;
            }
            if (msg.length == 0)
                break;
            ZCLDataType type = cast(ZCLDataType)msg[0];
            Variant value;
            ptrdiff_t taken = get_zcl_value(type, msg[1 .. $], value);
            if (taken < 0)
                break;
            auto wire = msg[1 .. 1 + taken];
            msg = msg[1 + taken .. $];
            if (results.length)
                results[index] = ZCLStatus.success;
            ref attr = node.get_endpoint(endpoint).get_cluster(cluster).get_attribute(attr_id, manufacturer);
            if (is_non_value(type, wire))
            {
                if (attr.value.isNull)
                    attr.data_type = type;
                continue;
            }
            attr.data_type = type;
            attr.value = value;
            attr.last_updated = now;
            if (SampleElement* e = find_sample_element(node.eui, endpoint, cluster, attr_id, manufacturer))
                write_decoded_sample(*e, value, wire, now);
        }
    }

    void enroll_ias(NodeMap* node, bool retry = false)
    {
        foreach (ref SampleElement e; _sample_elements.values)
        {
            if (e.eui != node.eui || e.cluster != 0x0500)
                continue;
            ref ep = node.get_endpoint(e.endpoint);
            if (ep.profile_id == 0)
                ep.profile_id = 0x0104;
            ep.mark_ias_profile();
        }

        align(size_t.sizeof) ubyte[11] req = void;
        storeLittleEndian(cast(ushort*)req.ptr, ushort(0x0010));
        req[2] = ubyte(ZCLDataType.ieee_address);
        req[3 .. 11] = _endpoint.node.eui.b[];

        foreach (ref ep; node.endpoints.values)
        {
            if (!ep.has_ias_zone || ep.ias_enrolled || ep.ias_attempts >= 3)
                continue;
            if (!retry && ep.ias_attempts != 0)
                continue;

            ushort profile = ep.profile_id ? ep.profile_id : 0x0104;
            int tag = _endpoint.send_zcl_message(node.id, ep.endpoint, profile, 0x0500, ZCLCommand.write_attributes_no_response, ZCLControlFlags.disable_default_response, req[], PCP.ca);
            if (tag < 0)
                continue;
            ep.note_ias_attempt();
            version (DebugZigbeeController)
                log.debugf("enrolling ias zone on {0,04x}:{1,02x}", node.id, ep.endpoint);
        }
    }

    void prime_zone_status(NodeMap* node, ubyte endpoint, ushort profile)
    {
        align(size_t.sizeof) ubyte[2] req = void;
        storeLittleEndian(cast(ushort*)req.ptr, ushort(0x0002));
        ZCLResponse res;
        ZigbeeResult r = _endpoint.zcl_request(node.id, endpoint, profile, 0x0500, ZCLCommand.read_attributes, 0, req[], res, PCP.bk);
        if (r != ZigbeeResult.success || res.hdr.command != ZCLCommand.read_attributes_response)
            return;

        const(ubyte)[] msg = res.message[];
        if (msg.length < 6 || loadLittleEndian(cast(const ushort*)msg.ptr) != 0x0002 || msg[2] != ZCLStatus.success || msg[3] != ZCLDataType.bitmap16)
            return;

        ushort zone_status = loadLittleEndian(cast(const ushort*)(msg.ptr + 4));
        SysTime now = getSysTime();
        if (NodeMap.Endpoint* ep = endpoint in node.endpoints)
        {
            if (NodeMap.Cluster* cluster = 0x0500 in ep.clusters)
            {
                ref NodeMap.Attribute a = cluster.get_attribute(2);
                a.value = zone_status;
                a.last_updated = now;
            }
        }
        apply_zone_status(node.eui, endpoint, 0x0500, zone_status, now);
    }

    bool element_needs_prime_read(ref SampleElement e, ref NodeMap node)
    {
        if (e.schedule || e.eui != node.eui || e.manufacturer != 0 || e.cluster == 0 || e.cluster == 0xEF00)
            return false;
        if (e.cluster != 0x0500 && e.attribute >= 0xFC00)
            return false;
        return e.element.record_update() == SysTime();
    }

    bool needs_priming(ref NodeMap node)
    {
        if (node.desc.type != NodeType.sleepy_end_device)
            return false;
        foreach (ref ep; node.endpoints.values)
            if (ep.has_ias_zone && !ep.ias_enrolled && ep.ias_attempts < 3)
                return true;
        foreach (ref SampleElement e; _sample_elements.values)
            if (node.prime_attempts < 3 && element_needs_prime_read(e, node))
                return true;
        return false;
    }

    bool do_prime_node(NodeMap* node)
    {
        node.woke_during_scan = false;
        scope(exit)
        {
            node.scan_in_progress = false;
            node.retry_after = needs_priming(*node) ? (node.woke_during_scan ? MonoTime() : wake_only) : MonoTime();
            node.woke_during_scan = false;
            arm_timer(getTime());
        }

        enroll_ias(node, true);
        if (node.prime_attempts < 3)
        {
            ++node.prime_attempts;
            prime_elements(node);
        }
        return true;
    }

    static MonoTime next_attempt(ref const NodeMap node, MonoTime now)
    {
        if (node.desc.type != NodeType.sleepy_end_device)
            return now + (2u << node.interview_failures).seconds;
        // it cannot be reached on a schedule, so a timed retry only spends airtime talking
        // at something asleep; the next thing we hear from it is the only useful moment
        return node.woke_during_scan ? MonoTime() : wake_only;
    }

    bool do_node_interview(NodeMap* node)
    {
        version (DebugZigbeeController)
            log.debugf("{0} device {1,04x}...", node.device_created ? "re-initialising" : "beginning interview for", node.id);

        ZigbeeResult r;
        ZDOResponse zdo_res;
        const(ubyte)[] msg = void;
        ubyte[128] req_buffer = void;

        node.woke_during_scan = false;
        scope(exit)
        {
            node.scan_in_progress = false;
            node.woke_during_scan = false;
            arm_timer(getTime());
        }
        bool progressed;

        bool fail(const(char)[] reason = "failed")
        {
            import urt.util : min;
            if (progressed)
                node.interview_failures = 0;
            node.interview_failures = cast(ubyte)min(node.interview_failures + 1, 5);
            if (r == ZigbeeResult.success || r == ZigbeeResult.truncated || r == ZigbeeResult.unexpected)
                node.woke_during_scan = false; // it did answer, and would give the same answer again
            node.retry_after = next_attempt(*node, getTime());
            node.interview_failed = reason;
            node.interview_result = r;
            node.interview_status = zdo_res.status;
            version (DebugZigbeeController)
                log.warningf("interview FAILED for device {0,04x}! {1} (failure {2})", node.id, node.interview_failure, node.interview_failures);
            return false;
        }

        bool ask(ZDOCluster cluster, PCP pcp = PCP.bk, ubyte length = 3)
        {
            req_buffer[0] = 0;
            req_buffer[1..3] = node.id.nativeToLittleEndian;
            r = try_thrice(() => _endpoint.zdo_request(node.id, cluster, req_buffer[0..length], zdo_res, pcp));
            msg = zdo_res.message[];
            return r == ZigbeeResult.success && zdo_res.status == ZDOStatus.success;
        }

        debug assert(node.eui != EUI64());

        // request node descriptor
        if (!(node.initialised & 0x01))
        {
            if (!ask(ZDOCluster.node_desc_req, PCP.ee))
                return fail("node_desc_req failed");

            if (!msg.parse_node_desc(node))
                return fail("invalid response");
            progressed = true;
        }
        // try request basic cluster
        if (!(node.initialised & 0xC0))
        {
            ref ep = node.get_endpoint(1);
            if (ep.profile_id == 0 || ep.profile_id == 0x0104)
            {
                bool create_ep = ep.profile_id == 0 && ep.dynamic;
                if (create_ep)
                    ep.profile_id = 0x0104;
                bool create_cluster = 0 !in ep.clusters;
                ref cluster = ep.get_cluster(0);

                BasicReadResult result = read_basic_info(node.id, ep, node.basic_info, r);
                if (result == BasicReadResult.success)
                {
                    if (!node.device_created)
                        log.infof("interviewing device {0,04x}: {1} \"{2}\" {3} {4}", node.id, node.desc.type, node.get_fingerprint()[], node.basic_info.product_code[], node.basic_info.product_url[]);

                    ep.dynamic = false;
                    cluster.dynamic = false;
                    node.initialised |= 0xC0;
                    progressed = true;

                    // Publish once identified so the remaining wake window can populate the device.
                    if (_auto_create_devices && !node.device_created && node.desc.type != NodeType.coordinator)
                    {
                        node.device_created = true;
                        create_device(*node);
                    }
                    enroll_ias(node);
                    prime_elements(node);
                }
                else
                {
                    if (result == BasicReadResult.refused)
                    {
                        node.initialised |= 0x40;
                        progressed = true;
                    }

                    // this was created for the prospective attempt; we'll clean it up
                    if (create_cluster)
                        ep.clusters.remove(0);
                    if (create_ep)
                        node.endpoints.remove(1);
                }
            }
            else
                node.initialised |= 0x40; // no plausible endpoint to ask
        }

        // request power descriptor
        if (!(node.initialised & 0x02))
        {
            if (!ask(ZDOCluster.power_desc_req))
                return fail("power_desc_req failed");

            if (msg.length < 4 || loadLittleEndian(cast(const ushort*)msg.ptr) != node.id)
                return fail("invalid power descriptor");

            node.power.current_mode = cast(CurrentPowerMode)(msg[2] & 0x0F);
            node.power.available_sources = msg[2] >> 4;
            node.power.current_source = msg[3] & 0x0F;
            node.power.batt_level = g_power_levels[msg[3] >> 6];
            node.initialised |= 0x02;
            progressed = true;
        }

        // request active endpoints
        if (!(node.initialised & 0x04))
        {
            if (!ask(ZDOCluster.active_ep_req))
                return fail("active_ep_req failed");

            if (msg.length < 3 || loadLittleEndian(cast(const ushort*)msg.ptr) != node.id)
                return fail("invalid active endpoint list");

            ubyte num_endpoints = msg[2];
            if (msg.length < 3 + num_endpoints)
                return fail("invalid active endpoint list");
            foreach (endpoint; msg[3 .. 3 + num_endpoints])
                node.get_endpoint(endpoint).dynamic = false;
            node.initialised |= 0x04;
            progressed = true;
        }

        // discover clusters for each endpoint
        if (!(node.initialised & 0x08))
        {
            foreach (ref ep; node.endpoints.values)
            {
                if (ep.initialised & 0x01)
                    continue;

                // request simple descriptor
                req_buffer[3] = ep.endpoint;
                if (!ask(ZDOCluster.simple_desc_req, PCP.bk, 4))
                    return fail("simple_desc_req failed");

                if (msg.length < 3)
                    return fail("response too short");
                ubyte length = msg[2];
                if (length > msg.length - 3)
                    return fail("response too short");
                if (length < 10)
                    return fail("response too short");
                if (msg[3] != ep.endpoint)
                    return fail("simple_desc_req endpoint mismatch");

                ep.profile_id = msg[4..6].littleEndianToNative!ushort;
                ep.device_id = msg[6..8].littleEndianToNative!ushort;
                ep.device_version = msg[8] & 0x0F;

                ubyte num_in_clusters = msg[9];
                size_t offset = 10;
                if (offset + num_in_clusters*2 > msg.length)
                    return fail("response too short");
                foreach (i; 0 .. num_in_clusters)
                {
                    ushort cluster_id = msg[offset..offset + 2][0..2].littleEndianToNative!ushort;
                    offset += 2;
                    ref cluster = ep.get_cluster(cluster_id);
                    cluster.dynamic = false;
                }
                ubyte num_out_clusters = msg[offset++];
                if (offset + num_out_clusters*2 > msg.length)
                    return fail("response too short");
                ep.out_clusters.reserve(num_out_clusters);
                foreach (i; 0 .. num_out_clusters)
                {
                    ep.out_clusters ~= msg[offset..offset + 2][0..2].littleEndianToNative!ushort;
                    offset += 2;
                }

                ep.initialised |= 0x01;
                progressed = true;
            }

            node.initialised |= 0x08;
            enroll_ias(node);
        }

        // for each endpoint...
        if (!(node.initialised & 0x10))
        {
            bool got_basic = false;

            foreach (ref ep; node.endpoints.values)
            {
                if (ep.initialised & 0x02)
                    continue;

                // scan clusters for attributes
                foreach (ref NodeMap.Cluster c; ep.clusters.values)
                {
                    if (c.initialised & 0x01)
                        continue;

                    ushort code = c.cluster_id >= 0xFC00 ? node.desc.manufacturer_code : 0;
                    bool retry = !code || (c.initialised & 0x02);
                    auto failure = discover_attributes(node, ep, c, 0, retry, r);
                    if (retry)
                        c.initialised |= 0x02;
                    if (failure && (retry || r != ZigbeeResult.timeout))
                        return fail(failure);

                    // Some clusters only answer under the manufacturer's code.
                    if (code)
                    {
                        retry = false;
                        auto reason = discover_attributes(node, ep, c, code, retry, r);
                        if (reason && (failure || r == ZigbeeResult.aborted))
                            return fail(reason);
                        r = ZigbeeResult.success;
                    }

                    // if we have a basic cluster, read basic info here so we have it as early as possible
                    if (!(node.initialised & 0x80) && ep.profile_id == 0x0104 && c.cluster_id == 0)
                    {
                        BasicReadResult result = read_basic_info(node.id, ep, node.basic_info, r);
                        if (result == BasicReadResult.transport)
                            return fail("basic read failed");
                        if (result == BasicReadResult.malformed)
                            return fail("invalid basic response");
                        if (result == BasicReadResult.success)
                            node.initialised |= 0x80;
                        // a refusal leaves the default fingerprint; auto-create will report it
                    }

                    c.initialised |= 0x01;
                    progressed = true;
                }

                ep.initialised |= 0x02;
            }

            node.initialised |= 0x10;
        }

        version (DebugZigbeeController)
        {
            MutableString!0 info;
            foreach (ref ep; node.endpoints.values)
            {
                info.append("    ep ", ep.endpoint, ":\n");
                foreach (ref NodeMap.Cluster c; ep.clusters.values)
                {
                    info.append_format("        cluster {0,x}:", c.cluster_id);
                    foreach (ref NodeMap.Attribute a; c.attributes.values)
                        info.append_format(" {0,x}", a.attribute_id);
                    info ~= "\n";
                }
            }
            if (node.device_created)
                log.debugf("re-initialised device {0,04x} ({1})", node.id, node.get_fingerprint()[]);
            else
                log.debugf("completed interview for device {0,04x} ({1}) {2} {3}\n{4}", node.id, node.get_fingerprint()[], node.basic_info.product_code[], node.basic_info.product_url[], info[]);
        }

        node.initialised = 0xFF; // fully initialised
        node.sampling_window = getTime() + 1.seconds;
        node.interview_failures = 0;
        node.interview_failed = null;
        node.retry_after = MonoTime();

        return true;
    }

    // returns why discovery stopped, or null when the device has nothing more to list
    // `retry` is set once the device answers, so a lost page is asked for again
    const(char)[] discover_attributes(NodeMap* node, ref NodeMap.Endpoint ep, ref NodeMap.Cluster cluster, ushort manufacturer, ref bool retry, out ZigbeeResult r)
    {
        ZCLResponse response;
        ubyte[3] request = void;
        request[2] = 0xFF;
        ushort start = 0;
        bool extended = true;

        while (true)
        {
            request[0..2] = start.nativeToLittleEndian;

            // try request extended attributes first, then normal if that fails
            ZCLCommand command = extended ? ZCLCommand.discover_attributes_extended : ZCLCommand.discover_attributes;
            ZigbeeResult ask() nothrow @nogc
                => _endpoint.zcl_request(node.id, ep.endpoint, ep.profile_id, cluster.cluster_id, command, 0, request[], response, PCP.bk, manufacturer);
            r = retry ? try_thrice(&ask) : ask();
            if (r != ZigbeeResult.success)
                return "discover_attributes failed";
            retry = true;
            if (response.hdr.command == ZCLCommand.default_response)
            {
                if (!extended)
                    return null;
                extended = false;
                continue;
            }

            const(ubyte)[] msg = response.message[];
            if (!msg.length)
                return "response too short";
            bool complete = msg[0] != 0;
            uint next = start;

            size_t stride = extended ? 4 : 3;
            for (size_t offset = 1; offset + stride <= msg.length; offset += stride)
            {
                ushort id = msg[offset..offset + 2][0..2].littleEndianToNative!ushort;
                if (id >= next)
                    next = id + 1;
                ref NodeMap.Attribute attr = cluster.get_attribute(id, manufacturer);
                if (attr.data_type != ZCLDataType.security_key)
                    attr.data_type = cast(ZCLDataType)msg[offset + 2];
                attr.access = extended ? cast(ZCLAccess)msg[offset + 3] : ZCLAccess.unknown;
            }

            if (complete || next == start || next > ushort.max)
                return null;
            start = cast(ushort)next;
        }
    }

    enum BasicReadResult : ubyte
    {
        success,
        transport,
        refused,
        malformed,
    }

    BasicReadResult read_basic_info(ushort node_id, ref NodeMap.Endpoint ep, out NodeMap.BasicInfo result, out ZigbeeResult r)
    {
        ZCLResponse zcl_res;
        ubyte[128] req_buffer = void;

        if (ep.profile_id != 0x0104 || 0 !in ep.clusters)
            return BasicReadResult.refused;
        ref NodeMap.Cluster basic = ep.clusters[0];

        // read from the basic cluster
        enum ushort[11] basic_attributes = [ 0, 1, 2, 3, 4, 5, 7, 10, 11, 0x4000, 0xFFFE ];
        for (size_t i = 0; i < basic_attributes.length; ++i)
            req_buffer[i*2..i*2 + 2][0..2] = basic_attributes[i].nativeToLittleEndian;

        // read basic attributes
        r = try_thrice(() => _endpoint.zcl_request(node_id, ep.endpoint, 0x0104, 0, ZCLCommand.read_attributes, 0, req_buffer[0 .. basic_attributes.length*2], zcl_res, PCP.bk));
        if (r != ZigbeeResult.success)
            return BasicReadResult.transport;
        if (zcl_res.hdr.command == ZCLCommand.default_response)
            return BasicReadResult.refused;

        const(ubyte)[] msg = zcl_res.message[];
        if (msg.length < basic_attributes.length*3)
            return BasicReadResult.malformed;
        return apply_basic_info(basic, msg, getSysTime(), result);
    }

    BasicReadResult apply_basic_info(ref NodeMap.Cluster basic, const(ubyte)[] msg, SysTime now, out NodeMap.BasicInfo result)
    {
        for (size_t i = 0; i + 3 <= msg.length; )
        {
            ushort attr_id = msg[i .. i + 2][0..2].littleEndianToNative!ushort;
            ubyte status = msg[i + 2];
            i += 3;
            if (status != 0)
                continue;

            if (i == msg.length)
                return BasicReadResult.malformed;
            ZCLDataType data_type = cast(ZCLDataType)msg[i++];
            Variant value;
            ptrdiff_t taken = get_zcl_value(data_type, msg[i .. $], value);
            if (taken < 0)
                return BasicReadResult.malformed;
            auto wire = msg[i .. i + taken];
            i += taken;

            ref NodeMap.Attribute attr = basic.get_attribute(attr_id);
            version (DebugZigbeeController)
            {
                if (attr.data_type != data_type)
                    log.warningf("basic attribute {0,04x} data type mismatch (expected {1}, got {2})", attr_id, attr.data_type, data_type);
            }
            if (!is_non_value(data_type, wire))
            {
                attr.data_type = data_type;
                attr.value = value.move;
                attr.last_updated = now;
            }
            // the fingerprint selects a profile by version, so the last valid one still counts
            if (taken > 0 && !attr.value.isNull)
            {
                switch (attr_id)
                {
                    case 0:      result.zcl_ver = attr.value.as!ubyte;      break;
                    case 1:      result.app_ver = attr.value.as!ubyte;      break;
                    case 2:      result.stack_ver = attr.value.as!ubyte;    break;
                    case 3:      result.hw_ver = attr.value.as!ubyte;       break;
                    case 7:      result.power_source = cast(ZCLPowerSource)attr.value.as!ubyte;          break;
                    case 4:      result.mfg_name = attr.value.asString.make_string();     break;
                    case 5:      result.model_name = attr.value.asString.make_string();   break;
                    case 10:     result.product_code = attr.value.asString.make_string(); break;
                    case 11:     result.product_url = attr.value.asString.make_string();  break;
                    case 0x4000: result.sw_build_id = attr.value.asString.make_string();  break;
                    default:
                        break;
                }
            }
        }

        return BasicReadResult.success;
    }
}

unittest
{
    import urt.si.unit : ScaledUnit;
    import manager.sample.spec : compile_spec, stream_be_context;

    SampleDesc desc;
    assert(compile_spec("u32", stream_be_context, ScaledUnit(), 1, null, null, desc));

    ubyte[12] buffer;
    Variant number = Variant(uint(0x0102_0304));
    assert(encode_dp(7, number, TuyaDataType.value, desc, 4, buffer) == 8);
    assert(buffer[0] == 7);
    assert(buffer[1] == TuyaDataType.value);
    assert(buffer[2] == 0 && buffer[3] == 4);
    assert(buffer[4] == 1 && buffer[5] == 2 && buffer[6] == 3 && buffer[7] == 4);

    Variant text = Variant("on");
    assert(encode_dp(3, text, TuyaDataType.string, SampleDesc(), 0, buffer) == 6);
    assert(buffer[0] == 3);
    assert(buffer[1] == TuyaDataType.string);
    assert(buffer[2] == 0 && buffer[3] == 2);
    assert(buffer[4] == 'o' && buffer[5] == 'n');

    ZigbeeController controller = alloc!ZigbeeController(CID(1));
    scope(exit) free(controller);
    NodeMap node;
    Element version_element;
    version_element.format = register_value_format!ubyte();
    ElementDesc element_desc;
    ElementDesc_Zigbee version_map = ElementDesc_Zigbee(cluster_id: 0, attribute_id: 0);
    controller.add_sample_element(&version_element, node.eui, element_desc, version_map, 1);
    ref NodeMap.Attribute attribute = node.get_attribute(1, 0, 0);
    controller.replay_known_attributes(node);
    assert(!version_element.has_value && version_element.record_update() == SysTime());

    ubyte zero;
    attribute.value = Variant(zero);
    attribute.last_updated = from_unix_time_ns(1_000_000);
    assert(controller.find_sample_element(node.eui, 1, 0, 0));
    assert(node.get_attribute(1, 0, 0).value.isNumber);
    controller.replay_known_attributes(node);
    assert(version_element.has_value);
    assert(version_element.record_value().asLong == 0);
    assert(version_element.record_update() == attribute.last_updated);

    import manager.sample.spec : stream_le_context;
    import urt.si.unit : Percent;

    SampleDesc battery_desc;
    assert(compile_spec("u8:0.5%", stream_le_context, ScaledUnit(), 1, null, null, battery_desc));
    Element battery;
    battery.format = battery_desc.format;
    ElementDesc_Zigbee battery_map = ElementDesc_Zigbee(cluster_id: 1, attribute_id: 0x21, desc: register_desc(battery_desc));
    controller.add_sample_element(&battery, node.eui, element_desc, battery_map, 1);
    ref level = node.get_attribute(1, 1, 0x21);
    level.data_type = ZCLDataType.uint8;
    level.value = Variant(140);
    level.last_updated = from_unix_time_ns(4_000_000);

    SampleDesc scaled;
    assert(compile_spec("s16", stream_le_context, ScaledUnit(), 0.5f, null, null, scaled));
    Element reading;
    reading.format = scaled.format;
    ElementDesc_Zigbee custom = ElementDesc_Zigbee(cluster_id: 0xFC01, attribute_id: 4, manufacturer_code: 0x1490, desc: register_desc(scaled));
    controller.add_sample_element(&reading, node.eui, element_desc, custom, 1);
    assert(!controller.find_sample_element(node.eui, 1, 0xFC01, 4));
    assert(!controller.find_sample_element(node.eui, 1, 0xFC01, 4, 0x1491));
    assert(!controller.find_sample_element(node.eui, 2, 0xFC01, 4, 0x1490));
    ref cluster = node.get_endpoint(1).get_cluster(0xFC01);
    ref measurement = cluster.get_attribute(4, 0x1490);
    measurement.data_type = ZCLDataType.int16;
    measurement.value = Variant(-23);
    measurement.last_updated = from_unix_time_ns(5_000_000);
    ref other = cluster.get_attribute(4);
    other.data_type = ZCLDataType.int16;
    other.value = Variant(42);
    other.last_updated = from_unix_time_ns(6_000_000);

    controller.replay_known_attributes(node);
    assert(battery.scaled_value(Percent) == 70);
    assert(reading.record_value().asDouble == -11.5);
    assert(reading.record_update() == from_unix_time_ns(5_000_000));

    APSFrame aps;
    aps.src_endpoint = 1;
    aps.cluster_id = 0x000C;
    static immutable ubyte[] floats = [
        1, 0, 0x39, 0, 0, 0x80, 0x40,
        2, 0, 0x3A, 0, 0, 0, 0, 0, 0, 0x12, 0x40
    ];
    static immutable ubyte[] truncated = [1, 0, 0x21, 0xff];
    SysTime first = from_unix_time_ns(7_000_000);
    SysTime next = from_unix_time_ns(8_000_000);
    assert(controller.apply_reports(node, aps, 0, floats, first) == ZCLStatus.success);
    assert(controller.apply_reports(node, aps, 0, truncated, next) == ZCLStatus.malformed_command);
    ref saved = node.get_attribute(1, aps.cluster_id, 1);
    assert(saved.data_type == ZCLDataType.single_prec_float && saved.value.asDouble == 4 && saved.last_updated == first);

    Element[2] readings;
    foreach (i, spec; ["f32", "f64"])
    {
        SampleDesc d;
        assert(compile_spec(spec, stream_le_context, ScaledUnit(), 0.5f, null, null, d));
        readings[i].format = d.format;
        ElementDesc_Zigbee mapping = ElementDesc_Zigbee(cluster_id: aps.cluster_id, attribute_id: cast(ushort)(i + 1), desc: register_desc(d));
        controller.add_sample_element(&readings[i], node.eui, element_desc, mapping, 1);
    }
    controller.replay_known_attributes(node);
    assert(readings[0].record_value().asDouble == 2 && readings[1].record_value().asDouble == 2.25);
    assert(readings[0].record_update() == first && readings[1].record_update() == first);
    assert(controller.apply_reports(node, aps, 0, floats, next) == ZCLStatus.success);
    assert(readings[0].record_value().asDouble == 2 && readings[1].record_value().asDouble == 2.25);
    assert(readings[0].record_update() == next && readings[1].record_update() == next);

    // "no reading" keeps the last value, and the reports after it still apply
    static immutable ubyte[] invalid = [4, 0, 0x29, 0x00, 0x80, 5, 0, 0x21, 0xff, 0xff, 6, 0, 0x21, 7, 0];
    aps.cluster_id = 0xFC01;
    assert(controller.apply_reports(node, aps, 0x1490, invalid, next) == ZCLStatus.success);
    assert(measurement.value.asInt == -23 && reading.record_update() == from_unix_time_ns(5_000_000));
    assert(cluster.get_attribute(5, 0x1490).value.isNull && cluster.get_attribute(6, 0x1490).value.asUint == 7);

    static immutable ubyte[] invalid_read = [0x21, 0, 0, 0x20, 0xff, 1, 0, 0x86, 4, 0, 0, 0x29, 10, 0];
    controller.add_sample_element(&reading, node.eui, element_desc, ElementDesc_Zigbee(cluster_id: 1, attribute_id: 4, desc: custom.desc), 1);
    controller.apply_read_response(node, 1, 1, invalid_read, next);
    assert(battery.scaled_value(Percent) == 70 && battery.record_update() == level.last_updated);
    assert(reading.record_value().asDouble == 5 && reading.record_update() == next);

    // the version read as "no reading" keeps the cached one, and the name after it still applies
    static immutable ubyte[] basic_read = [0, 0, 0, 0x20, 0xff, 1, 0, 0, 0x20, 3, 4, 0, 0, 0x42, 2, 'W', 'S'];
    NodeMap.BasicInfo info;
    ref basic = node.get_endpoint(1).get_cluster(0);
    assert(controller.apply_basic_info(basic, basic_read, next, info) == ZigbeeController.BasicReadResult.success);
    assert(attribute.value.asUint == 0 && attribute.last_updated == from_unix_time_ns(1_000_000));
    assert(info.app_ver == 3 && info.mfg_name[] == "WS" && basic.get_attribute(1).last_updated == next);

    // without a build ID the versions select the profile: a reserved one keeps the last, a zero replaces it
    static immutable ubyte[] versions = [1, 0, 0, 0x20, 70, 3, 0, 0, 0x20, 1, 4, 0, 0, 0x42, 1, 'M', 5, 0, 0, 0x42, 1, 'T'];
    void read_versions(ubyte app, ubyte hw, const(char)[] fingerprint)
    {
        ubyte[versions.length] msg = versions;
        msg[4] = app;
        msg[9] = hw;
        assert(controller.apply_basic_info(basic, msg, next, node.basic_info) == ZigbeeController.BasicReadResult.success);
        assert(node.get_fingerprint()[] == fingerprint);
    }
    read_versions(70, 1, "M:T:1.70");
    read_versions(80, 0xff, "M:T:1.80");
    read_versions(0xff, 2, "M:T:2.80");
    read_versions(80, 0, "M:T:0.80");
    read_versions(0, 0xff, "M:T:0.0");

    struct ReplayObserver
    {
        Subscriber origin;
        SysTime timestamp;
        uint updates;

        void observe(ref const SampleUpdate update) nothrow @nogc
        {
            assert(update.who == origin);
            assert(update.timestamp == timestamp);
            ++updates;
        }
    }

    Element switch_state, zone_alarm;
    switch_state.format = register_value_format!bool();
    zone_alarm.format = switch_state.format;
    element_desc.access = manager.profile.Access.read_write;
    ElementDesc_Zigbee switch_map = ElementDesc_Zigbee(cluster_id: 0x0006, attribute_id: 0);
    controller.add_sample_element(&switch_state, node.eui, element_desc, switch_map, 1);
    switch_state.subscribe(&controller.on_samples);
    scope(exit) switch_state.unsubscribe(&controller.on_samples);
    ref NodeMap.Attribute cached_switch = node.get_attribute(1, 0x0006, 0);
    cached_switch.value = Variant(false);
    cached_switch.last_updated = from_unix_time_ns(2_000_000);

    ElementDesc_Zigbee zone_map = ElementDesc_Zigbee(cluster_id: 0x0500, attribute_id: 0xFC00);
    controller.add_sample_element(&zone_alarm, node.eui, element_desc, zone_map, 1);
    ref NodeMap.Attribute cached_zone = node.get_attribute(1, 0x0500, 2);
    ushort zone_bits = 1;
    cached_zone.value = Variant(zone_bits);
    cached_zone.last_updated = from_unix_time_ns(3_000_000);

    ReplayObserver switch_observer = ReplayObserver(&controller.on_samples, cached_switch.last_updated);
    ReplayObserver zone_observer = ReplayObserver(&controller.on_samples, cached_zone.last_updated);
    switch_state.subscribe(&switch_observer.observe);
    zone_alarm.subscribe(&zone_observer.observe);
    scope(exit)
    {
        switch_state.unsubscribe(&switch_observer.observe);
        zone_alarm.unsubscribe(&zone_observer.observe);
    }
    controller.replay_known_attributes(node);
    assert(switch_observer.updates == 1 && switch_state.record_value().isFalse);
    assert(zone_observer.updates == 1 && zone_alarm.record_value().isTrue);
}

unittest
{
    ZigbeeController controller = alloc!ZigbeeController(CID(1));
    scope(exit) free(controller);
    NodeMap node;

    // a device that is always awake waits out its backoff, whatever is heard from it meanwhile
    MonoTime now = getTime();
    node.desc.type = NodeType.router;
    node.interview_failures = 1;
    node.woke_during_scan = true;
    node.retry_after = ZigbeeController.next_attempt(node, now);
    assert(node.retry_after == now + 4.seconds);
    controller.node_awake(&node);
    assert(node.retry_after == now + 4.seconds);

    // a sleepy one is tried again when it is next heard, or at once if that was during the attempt
    node.desc.type = NodeType.sleepy_end_device;
    assert(ZigbeeController.next_attempt(node, now) == MonoTime());
    node.woke_during_scan = false;
    node.retry_after = ZigbeeController.next_attempt(node, now);
    assert(node.retry_after == wake_only);
    controller.node_awake(&node);
    assert(node.retry_after == MonoTime());
}

unittest
{
    test_zigbee_controller(false);
}

version (unittest)
void test_zigbee_controller(bool sampling)
{
    import protocol.ezsp.client : EZSPClient;
    import protocol.zigbee.coordinator : ZigbeeCoordinator;
    import protocol.zigbee.iface : ZigbeeInterface;
    import router.iface : BaseInterface, PacketDirection, PacketFilter;
    import router.iface.packet;

    static struct Request
    {
        ubyte endpoint;
        ushort cluster;
        ubyte command;
        ushort start;
        ushort manufacturer;
    }

    static struct Peer
    {
    nothrow @nogc:
        Array!Request asked;
        ubyte first, seq;
        bool pending;

        void request(const(Packet)* p, BaseInterface, PacketDirection, void*)
        {
            const(ubyte)[] data = cast(const(ubyte)[])p.data;
            first = data[0];
            seq = data[1];
            if (p.hdr!APSFrame.dst_endpoint != 0)
            {
                ZCLHeader hdr;
                ptrdiff_t taken = decode_zcl_header(data, hdr);
                seq = hdr.seq;
                asked ~= Request(p.hdr!APSFrame.dst_endpoint, p.hdr!APSFrame.cluster_id, hdr.command, data[taken .. taken + 2][0 .. 2].littleEndianToNative!ushort, hdr.manufacturer_code);
            }
            pending = true;
        }
    }

    auto clients = Collection!EZSPClient();
    auto client = clients.create("discovery", ObjectFlags.disabled);
    scope(exit) free(client);
    scope(exit) clients.remove(client);
    client.hold_commands_for_test(true);
    scope(exit) client.hold_commands_for_test(false);
    auto radios = Collection!ZigbeeInterface();
    auto radio = radios.create("discovery", ObjectFlags.disabled);
    scope(exit) free(radio);
    scope(exit) radios.remove(radio);
    assert(radio.ezsp_client(client).succeeded);
    auto coord = alloc!ZigbeeCoordinator(CID(3));
    scope(exit) free(coord);
    assert(coord.iface(radio).succeeded);
    coord.set_test_pan(0x1234);
    scope(exit) coord.set_test_pan(0xFFFF);
    radio.set_test_running(true);
    scope(exit) radio.set_test_running(false);
    auto endpoints = Collection!ZigbeeEndpoint();
    auto endpoint = endpoints.create("discovery", ObjectFlags.disabled);
    scope(exit) free(endpoint);
    scope(exit) endpoints.remove(endpoint);
    assert(!endpoint.endpoint(ubyte(1)) && !endpoint.node(coord));
    auto controller = alloc!ZigbeeController(CID(4));
    scope(exit) free(controller);
    controller._endpoint = endpoint;

    void deliver(const(ubyte)[] message, ushort cluster, ubyte src_endpoint, ubyte dst_endpoint)
    {
        StackPacket p;
        ref aps = p.init!APSFrame(message);
        aps.type = APSFrameType.data;
        aps.src = 42;
        aps.src_endpoint = src_endpoint;
        aps.dst_endpoint = dst_endpoint;
        aps.profile_id = dst_endpoint ? 0x0104 : 0;
        aps.cluster_id = cluster;
        coord.receive_for_test(&p.packet);
    }

    Peer device;
    radio.subscribe(&device.request, PacketFilter(type: PacketType.zigbee_aps, direction: PacketDirection.outgoing));
    scope(exit) radio.unsubscribe(&device.request);

    enum ushort vendor = 0xFC01, code = 0x1490;
    enum ubyte extended_reply = ZCLCommand.discover_attributes_extended_response;
    void answer(ushort manufacturer, ubyte command, const(ubyte)[] payload, bool cluster_local = false)
    {
        ubyte[32] reply = void;
        ZCLHeader hdr;
        hdr.control = 0x18;
        hdr.manufacturer_code = manufacturer;
        hdr.cluster_local = cluster_local;
        hdr.seq = device.seq;
        hdr.command = command;
        ptrdiff_t length = format_zcl_header(hdr, reply[]);
        reply[length .. length + payload.length] = payload[];
        deliver(reply[0 .. length + payload.length], vendor, 1, 1);
        async_update();
    }

    static immutable ubyte[2] plain_refusal = [ ZCLCommand.discover_attributes, ZCLStatus.failure ];
    if (sampling)
    {
        auto zb = get_module!ZigbeeProtocolModule;
        auto sensor = zb.attach_node(EUI64(2, 1, 2, 3, 4, 5, 6, 18), 0x1234, 42);
        scope(exit) zb.remove_node(sensor.eui);
        sensor.desc.type = NodeType.sleepy_end_device;
        sensor.get_endpoint(1).profile_id = 0x0104;
        ref attribute = sensor.get_cluster(1, vendor).get_attribute(7, code);
        attribute.data_type = ZCLDataType.uint8;
        attribute.access = ZCLAccess.read_report;
        sensor.initialised = 0xFF;
        sensor.device_created = true;
        Profile profile;
        controller._zigbee_profile = &profile;
        Element sample;
        sample.format = register_value_format!ubyte();
        ElementDesc desc;
        desc.schedule = profile.add_schedule(Frequency.report, ReportSettings.init);
        ElementDesc_Zigbee mapping = ElementDesc_Zigbee(cluster_id: vendor, attribute_id: 7, manufacturer_code: code);
        controller.add_sample_element(&sample, sensor.eui, desc, mapping, 1);
        auto item = controller.find_sample_element(sensor.eui, 1, vendor, 7, code);
        radio.set_network_up(true);
        radio.router(coord);
        scope(exit) radio.router(null);
        controller.set_test_running(true);
        scope(exit)
        {
            controller._zigbee_profile = null;
            controller.shutdown();
            controller.set_test_running(false);
        }

        void wake()
        {
            device.pending = false;
            controller.pump();
            assert(!device.pending && !sensor.scan_in_progress);
            controller.node_awake(sensor);
            controller.pump();
            assert(device.pending && sensor.scan_in_progress);
            device.pending = false;
        }

        void bind_reply(ZDOStatus status)
        {
            ubyte[2] reply = [device.first, status];
            deliver(reply, ZDOCluster.bind_req | 0x8000, 0, 0);
            async_update();
        }

        void report(ubyte reading)
        {
            ubyte[9] frame = [0x1C, code & 0xFF, code >> 8, 1, ZCLCommand.report_attributes, 7, 0, ZCLDataType.uint8, reading];
            APSFrame aps;
            aps.pan_id = sensor.pan_id;
            aps.src = sensor.id;
            aps.src_endpoint = 1;
            aps.cluster_id = vendor;
            aps.profile_id = 0x0104;
            controller.message_handler(aps, frame, getTime());
            assert(sample.record_value().asUint == reading);
        }

        static immutable ubyte[] denied = [7, 0, ZCLStatus.write_only];
        static immutable ubyte[] value = [7, 0, 0, ZCLDataType.uint8, 52];
        static immutable ubyte[] wrong = [ZCLCommand.read_attributes, ZCLStatus.unsupported_attribute];
        static immutable ubyte[] success = [ZCLStatus.success];
        foreach (timeout; [false, true])
        {
            ++sensor.attachment;
            wake();
            assert(device.asked[$ - 1] == Request(1, vendor, ZCLCommand.read_attributes, 7, code));
            answer(code, ZCLCommand.read_attributes_response, value, true);
            answer(code + 1, ZCLCommand.default_response, wrong);
            answer(code + 1, ZCLCommand.read_attributes_response, value);
            assert(sensor.scan_in_progress && !item.primed && !sample.has_value);
            if (timeout)
            {
                coord.abort_zcl_request(device.seq, ZigbeeResult.timeout);
                async_update();
            }
            else
                answer(code, ZCLCommand.read_attributes_response, denied);
            assert(item.primed && !item.rejected && !item.bound);
            wake();
            bind_reply(ZDOStatus.success);
            assert(item.bound && !item.configured);
            wake();
            assert(device.asked[$ - 1].command == ZCLCommand.configure_reporting);
            answer(code, ZCLCommand.configure_reporting_response, success);
            assert(item.configured);
        }

        void refuse_setup()
        {
            ++sensor.attachment;
            wake();
            answer(code, ZCLCommand.read_attributes_response, value);
            wake();
            bind_reply(ZDOStatus.not_supported);
            assert(!item.bound && !item.configured && item.failures == ZigbeeController.report_attempts);
            item.due = getTime();
            wake();
            assert(device.asked[$ - 1].command == ZCLCommand.read_attributes);
        }

        // a report overtakes the read that replaced the setup
        foreach (timeout; [false, true])
        {
            refuse_setup();
            report(60);
            auto due = item.due;
            if (timeout)
            {
                coord.abort_zcl_request(device.seq, ZigbeeResult.timeout);
                async_update();
            }
            else
                answer(code, ZCLCommand.read_attributes_response, value);
            assert(!sensor.scan_in_progress && item.due == due && !item.failures);
            controller.node_awake(sensor);
            controller.pump();
            assert(!device.pending);
            sensor.sampling_window = MonoTime();
        }

        // it refuses the setup and the reads that replace it, but reports anyway
        refuse_setup();
        answer(code, ZCLCommand.read_attributes_response, denied);
        assert(item.rejected);
        foreach (ubyte reading; 60 .. 62)
        {
            item.due = getTime();
            auto before = getTime();
            report(reading);
            assert(!item.rejected && !item.failures && item.due >= before + 910.seconds);
        }

        // it goes quiet, and accepts the setup this time
        item.due = getTime();
        wake();
        assert(device.asked[$ - 1].command == ZCLCommand.read_attributes);
        answer(code, ZCLCommand.read_attributes_response, value);
        wake();
        bind_reply(ZDOStatus.success);
        assert(item.bound);
        wake();
        assert(device.asked[$ - 1].command == ZCLCommand.configure_reporting);
        answer(code, ZCLCommand.configure_reporting_response, success);
        assert(item.failures == 1);

        item.schedule = profile.add_schedule(Frequency.low, ReportSettings.init);
        ++sensor.attachment;
        uint attachment = sensor.attachment;
        foreach (i; 0 .. 3)
        {
            wake();
            auto before = getTime();
            coord.abort_zcl_request(device.seq, ZigbeeResult.timeout);
            async_update();
            assert(!item.rejected && item.due >= before + 60.seconds);
            auto due = item.due;
            report(70);
            assert(item.due == due && !item.configured);
            item.due = getTime();
        }
        wake();
        answer(code, ZCLCommand.read_attributes_response, value);
        assert(sensor.attachment == attachment && sample.record_value().asUint == 52);
        return;
    }

    // A refusal on one cluster does not change how the next one is asked.
    enum ushort identify = 3, groups = 4, scenes = 5, onoff = 6;
    NodeMap node;
    node.id = 42;
    node.eui = EUI64(2, 1, 2, 3, 4, 5, 6, 12);
    foreach (cluster; [identify, groups, onoff])
        node.get_cluster(1, cluster);
    foreach (cluster; [scenes, onoff])
        node.get_cluster(2, cluster);
    foreach (ref ep; node.endpoints.values)
        ep.profile_id = 0x0104;
    node.get_attribute(2, onoff, 0).data_type = ZCLDataType.security_key;
    node.initialised = 0xCF; // only the attributes are left to discover

    auto interview = async(&controller.do_node_interview, &node);
    scope(exit) free_promise(interview);
    while (!interview.finished)
    {
        assert(device.pending && device.asked.length <= 9);
        device.pending = false;
        const asked = device.asked[$ - 1];
        const extended = asked.command == ZCLCommand.discover_attributes_extended;

        ubyte[12] reply = [ 0x18, device.seq, cast(ubyte)(asked.command + 1), 1, 0, 0, ZCLDataType.boolean, ZCLAccess.read_report, 0, 0, 0, 0 ];
        size_t length = 8;
        if (asked.cluster == groups || (asked.cluster == identify && extended))
        {
            ubyte[3] refusal = [ ZCLCommand.default_response, asked.command, ZCLStatus.failure ];
            reply[2 .. 5] = refusal;
            length = 5;
        }
        else if (asked.cluster == identify)
        {
            // two pages, the first with two attributes
            const last = device.asked.length > 2;
            ubyte[7] page = [ last, last ? 2 : 0, 0, ZCLDataType.uint16, 1, 0, ZCLDataType.uint8 ];
            reply[3 .. 10] = page;
            length = last ? 7 : 10;
        }
        else if (asked.endpoint == 2)
        {
            // always more to come, but nothing is listed, or the same page is sent whatever was asked for
            reply[3] = 0;
            if (asked.cluster == scenes)
                length = 4;
        }

        deliver(reply[0 .. length], asked.cluster, asked.endpoint, 1);
        async_update();
    }

    assert(interview.result && node.initialised == 0xFF);
    enum ubyte plain = ZCLCommand.discover_attributes, with_access = ZCLCommand.discover_attributes_extended;
    static immutable Request[9] expected = [
        Request(1, identify, with_access), Request(1, identify, plain), Request(1, identify, plain, 2),
        Request(1, groups, with_access), Request(1, groups, plain),
        Request(1, onoff, with_access),
        Request(2, scenes, with_access), Request(2, onoff, with_access), Request(2, onoff, with_access, 1)
    ];
    assert(device.asked[] == expected[]);
    assert(node.get_cluster(1, identify).attributes.length == 3);
    assert(node.get_attribute(1, identify, 1).data_type == ZCLDataType.uint8);
    assert(node.get_attribute(1, identify, 2).access == ZCLAccess.unknown);
    assert(node.get_cluster(1, groups).attributes.empty);
    assert(node.get_attribute(2, onoff, 0).data_type == ZCLDataType.security_key);
    foreach (ubyte ep; 1 .. 3)
        assert(node.get_attribute(ep, onoff, 0).access == ZCLAccess.read_report);

    // a sleepy device heard during the attempt is asked again at once if a frame was lost, but not if its reply was bad
    NodeMap sleepy;
    sleepy.id = node.id;
    sleepy.eui = node.eui;
    sleepy.desc.type = NodeType.sleepy_end_device;
    sleepy.get_cluster(3, identify);
    sleepy.endpoints[3].profile_id = 0x0104;
    enum Reply { lost, empty_page, missing_status, wrong_command }
    foreach (reply; [Reply.lost, Reply.empty_page, Reply.missing_status, Reply.wrong_command])
    {
        sleepy.initialised = 0xCF;
        auto attempt = async(&controller.do_node_interview, &sleepy);
        scope(exit) free_promise(attempt);
        assert(device.asked[$ - 1] == Request(3, identify, with_access));
        sleepy.woke_during_scan = true;
        if (reply == Reply.lost)
            coord.abort_zcl_request(device.seq, ZigbeeResult.failed);
        else if (reply == Reply.empty_page)
        {
            ubyte[3] cut_short = [ 0x18, device.seq, ZCLCommand.discover_attributes_extended_response ];
            deliver(cut_short, identify, 3, 1);
        }
        else
        {
            ubyte[5] invalid = [ 0x18, device.seq, ZCLCommand.default_response, reply == Reply.missing_status ? with_access : plain, ZCLStatus.failure ];
            deliver(invalid[0 .. reply == Reply.missing_status ? 4 : 5], identify, 3, 1);
        }
        async_update();
        assert(attempt.finished && !attempt.result);
        assert(sleepy.retry_after == (reply == Reply.lost ? MonoTime() : wake_only));
    }

    foreach (lost; [false, true])
    {
        NodeMap basic;
        basic.id = node.id;
        basic.eui = node.eui;
        basic.desc.type = NodeType.sleepy_end_device;
        basic.get_cluster(1, 0);
        basic.endpoints[1].profile_id = 0x0104;
        basic.initialised = 0x4F;
        auto attempt = async(&controller.do_node_interview, &basic);
        scope(exit) free_promise(attempt);
        assert(device.asked[$ - 1] == Request(1, 0, with_access));
        ubyte[4] complete = [ 0x18, device.seq, ZCLCommand.discover_attributes_extended_response, 1 ];
        deliver(complete, 0, 1, 1);
        async_update();
        assert(device.asked[$ - 1] == Request(1, 0, ZCLCommand.read_attributes));
        basic.woke_during_scan = true;
        if (lost)
            coord.abort_zcl_request(device.seq, ZigbeeResult.failed);
        else
        {
            ubyte[3] malformed = [ 0x18, device.seq, ZCLCommand.read_attributes_response ];
            deliver(malformed, 0, 1, 1);
        }
        async_update();
        assert(attempt.finished && !attempt.result);
        assert(basic.retry_after == (lost ? MonoTime() : wake_only));
    }

    Element charge;
    charge.format = register_value_format!ubyte();
    ElementDesc desc;
    ElementDesc_Zigbee battery = ElementDesc_Zigbee(cluster_id: 1, attribute_id: 0x21);
    controller.add_sample_element(&charge, sleepy.eui, desc, battery, 3);
    sleepy.get_attribute(3, 1, 0x21).access = ZCLAccess.read_report;
    auto read = async(&controller.prime_elements, &sleepy);
    scope(exit) free_promise(read);
    assert(device.asked[$ - 1] == Request(3, 1, ZCLCommand.read_attributes, 0x21));
    ubyte[8] response = [ 0x18, device.seq, ZCLCommand.read_attributes_response, 0x21, 0, ZCLStatus.success, ZCLDataType.uint8, 128 ];
    deliver(response, 1, 3, 1);
    async_update();
    assert(read.finished && charge.has_value && charge.record_value().asLong == 128);
    ref NodeMap.Attribute cached = sleepy.get_attribute(3, 1, 0x21);
    assert(cached.data_type == ZCLDataType.uint8 && cached.access == ZCLAccess.read_report);
    assert(cached.value.asLong == 128 && cached.last_updated == charge.record_update());

    // a refusal, a reply that makes no sense and a request that fails are told apart
    void check_failure(ZDOStatus status, bool send, const(char)[] expected)
    {
        node.initialised = 0;
        auto attempt = async(&controller.do_node_interview, &node);
        scope(exit) free_promise(attempt);
        if (send)
        {
            ubyte[2] reply = [ device.first, status ];
            deliver(reply, ZDOCluster.node_desc_req | 0x8000, 0, 0);
            async_update();
        }
        assert(attempt.finished && !attempt.result);
        assert(node.interview_failure == expected);
    }
    check_failure(ZDOStatus.not_supported, true, "node_desc_req failed: status 84");
    check_failure(ZDOStatus.success, true, "invalid response");
    coord.set_test_pan(0xFFFF);
    check_failure(ZDOStatus.success, false, "node_desc_req failed: failed");

    // a basic read that fails after its cluster was listed reports its own result, not the listing's
    void check_basic_read(bool sent, const(char)[] expected)
    {
        coord.set_test_pan(0x1234);
        node.initialised = 0x4F;
        auto attempt = async(&controller.do_node_interview, &node);
        scope(exit) free_promise(attempt);
        assert(device.asked[$ - 1] == Request(3, 0, with_access));
        ubyte[4] none_listed = [ 0x18, device.seq, ZCLCommand.discover_attributes_extended_response, 1 ];
        deliver(none_listed, 0, 3, 1);
        if (!sent)
            coord.set_test_pan(0xFFFF);
        async_update();
        for (size_t tries = 0; sent && tries < 3; ++tries)
        {
            assert(!attempt.finished && device.asked[$ - 1].command == ZCLCommand.read_attributes);
            coord.abort_zcl_request(device.seq, ZigbeeResult.timeout);
            async_update();
        }
        assert(attempt.finished && !attempt.result);
        assert(node.interview_failure == expected);
    }
    node.get_cluster(3, 0);
    node.endpoints[3].profile_id = 0x0104;
    check_basic_read(true, "basic read failed: timeout");
    check_basic_read(false, "basic read failed: failed");

    // a manufacturer's cluster is asked again under its code, and what that adds is optional
    void prepare(ref NodeMap n, NodeType type)
    {
        n.id = 42;
        n.eui = EUI64(2, 1, 2, 3, 4, 5, 6, 12);
        n.desc.type = type;
        n.desc.manufacturer_code = code;
        n.get_cluster(1, vendor);
        n.endpoints[1].profile_id = 0x0104;
        n.initialised = 0xCF;
        coord.set_test_pan(0x1234);
        device.asked.clear();
    }

    static immutable ubyte[5] seven = [ 1, 7, 0, ZCLDataType.uint8, ZCLAccess.read ];
    static immutable ubyte[9] unordered = [ 0, 4, 0, ZCLDataType.uint16, ZCLAccess.read_write, 0, 0, ZCLDataType.uint16, ZCLAccess.read ];
    static immutable ubyte[5] seven_again = [ 1, 7, 0, ZCLDataType.uint16, ZCLAccess.read_write ];
    {
        NodeMap n;
        prepare(n, NodeType.router);
        auto scan = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(scan);
        answer(0, extended_reply, seven[]);
        answer(code, extended_reply, unordered[]);
        answer(code, extended_reply, seven_again[]);
        assert(scan.finished && scan.result);
        static immutable Request[3] pages = [ Request(1, vendor, with_access), Request(1, vendor, with_access, 0, code), Request(1, vendor, with_access, 5, code) ];
        assert(device.asked[] == pages[]);
        ref c = n.get_cluster(1, vendor);
        assert(c.attributes.length == 4);
        assert(c.get_attribute(7).data_type == ZCLDataType.uint8);
        assert(c.get_attribute(7, code).data_type == ZCLDataType.uint16 && c.get_attribute(7, code).access == ZCLAccess.read_write);
    }

    static immutable ubyte[2] extended_refusal = [ ZCLCommand.discover_attributes_extended, ZCLStatus.failure ];
    {
        NodeMap n;
        prepare(n, NodeType.sleepy_end_device);
        auto scan = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(scan);
        coord.abort_zcl_request(device.seq, ZigbeeResult.timeout);
        async_update();
        assert(device.asked.length == 2 && device.asked[1] == Request(1, vendor, with_access, 0, code));
        answer(0, extended_reply, seven[]);
        answer(0, ZCLCommand.default_response, extended_refusal[]);
        assert(!scan.finished && device.asked.length == 2);
        answer(code, extended_reply, seven_again[]);
        assert(scan.finished && scan.result);
        ref c = n.get_cluster(1, vendor);
        assert(c.attributes.length == 1 && c.get_attribute(7, code).data_type == ZCLDataType.uint16);
    }
    {
        NodeMap n;
        prepare(n, NodeType.sleepy_end_device);
        n.desc.manufacturer_code = 0;
        auto scan = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(scan);
        foreach (i; 0 .. 3)
        {
            assert(!scan.finished && device.asked.length == i + 1);
            coord.abort_zcl_request(device.seq, ZigbeeResult.timeout);
            async_update();
        }
        assert(scan.finished && !scan.result && n.retry_after == wake_only);
    }
    // a cluster's own command may share its number with the reply
    {
        NodeMap n;
        prepare(n, NodeType.router);
        auto scan = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(scan);
        static immutable ushort[2] passes = [ 0, code ];
        foreach (i, manufacturer; passes)
        {
            answer(manufacturer, extended_reply, unordered[], true);
            answer(manufacturer, ZCLCommand.default_response, extended_refusal[], true);
            assert(!scan.finished && device.asked.length == i + 1);
            answer(manufacturer, extended_reply, seven[]);
        }
        assert(scan.finished && scan.result);
        ref c = n.get_cluster(1, vendor);
        assert(c.attributes.length == 2);
        assert(c.get_attribute(7).data_type == ZCLDataType.uint8 && c.get_attribute(7, code).data_type == ZCLDataType.uint8);
    }

    // once the cluster has answered, a lost page is retried, and a standard one is never skipped
    void lose()
    {
        coord.abort_zcl_request(device.seq, ZigbeeResult.timeout);
        async_update();
    }
    {
        NodeMap n;
        prepare(n, NodeType.router);
        auto scan = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(scan);
        answer(0, extended_reply, unordered[]);
        lose();
        answer(0, extended_reply, seven[]);
        answer(code, extended_reply, unordered[]);
        lose();
        answer(code, extended_reply, seven_again[]);
        assert(scan.finished && scan.result);
        static immutable Request[6] pages = [ Request(1, vendor, with_access), Request(1, vendor, with_access, 5), Request(1, vendor, with_access, 5),
                                              Request(1, vendor, with_access, 0, code), Request(1, vendor, with_access, 5, code), Request(1, vendor, with_access, 5, code) ];
        assert(device.asked[] == pages[]);
        ref c = n.get_cluster(1, vendor);
        assert(c.attributes.length == 6);
        assert(c.get_attribute(7).data_type == ZCLDataType.uint8 && c.get_attribute(7, code).data_type == ZCLDataType.uint16);
    }
    {
        NodeMap n;
        prepare(n, NodeType.router);
        auto scan = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(scan);
        answer(0, extended_reply, unordered[]);
        foreach (i; 0 .. 3)
            lose();
        assert(scan.finished && !scan.result && device.asked.length == 4 && device.asked[3] == Request(1, vendor, with_access, 5));

        device.asked.clear();
        auto again = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(again);
        lose();
        assert(!again.finished && device.asked.length == 2 && device.asked[1] == Request(1, vendor, with_access));
        answer(0, extended_reply, unordered[]);
        answer(0, extended_reply, seven[]);
        answer(code, extended_reply, seven_again[]);
        assert(again.finished && again.result && n.get_cluster(1, vendor).attributes.length == 4);
    }
    foreach (qualified; [false, true])
    {
        NodeMap n;
        prepare(n, NodeType.router);
        auto scan = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(scan);
        if (qualified)
            answer(0, extended_reply, seven[]);
        coord.abort_zcl_request(device.seq, ZigbeeResult.aborted);
        async_update();
        assert(scan.finished && !scan.result && n.interview_result == ZigbeeResult.aborted);
    }

    enum Extra { silent, refused, misread, cut_off }
    foreach (extra; [Extra.silent, Extra.refused, Extra.misread, Extra.cut_off])
    {
        NodeMap n;
        prepare(n, NodeType.router);
        auto scan = async(&controller.do_node_interview, &n);
        scope(exit) free_promise(scan);
        answer(0, extended_reply, seven[]);
        final switch (extra)
        {
            case Extra.silent:
                lose();
                break;
            case Extra.refused:
                answer(code, ZCLCommand.default_response, extended_refusal[]);
                assert(device.asked[$ - 1] == Request(1, vendor, plain, 0, code));
                answer(code, ZCLCommand.default_response, plain_refusal[]);
                break;
            case Extra.misread:
                answer(code, ZCLCommand.default_response, plain_refusal[]);
                break;
            case Extra.cut_off:
                answer(code, extended_reply, unordered[]);
                foreach (i; 0 .. 3)
                    lose();
                assert(device.asked.length == 5 && device.asked[4] == Request(1, vendor, with_access, 5, code));
                break;
        }
        assert(scan.finished && scan.result && n.initialised == 0xFF);
        assert(n.get_cluster(1, vendor).attributes.length == (extra == Extra.cut_off ? 3 : 1));
    }
}

unittest
{
    auto zb = get_module!ZigbeeProtocolModule;
    auto node = zb.attach_node(EUI64(2, 1, 2, 3, 4, 5, 6, 17), 0x1234, 42);
    scope(exit) zb.remove_node(node.eui);
    auto controller = alloc!ZigbeeController(CID(5));
    scope(exit) free(controller);
    APSFrame aps;
    aps.pan_id = node.pan_id;
    aps.src = node.id;
    aps.src_endpoint = 1;
    aps.cluster_id = 0xFC01;
    aps.profile_id = 0x0104;
    static immutable ubyte[] standard = [0x18, 1, ZCLCommand.report_attributes, 7, 0, ZCLDataType.uint8, 11];
    static immutable ubyte[] custom = [0x1C, 0x90, 0x14, 2, ZCLCommand.report_attributes, 7, 0, ZCLDataType.uint8, 22];
    controller.message_handler(aps, standard, getTime());
    controller.message_handler(aps, custom, getTime());
    assert(node.get_cluster(1, 0xFC01).attributes.length == 2);

    Element a, b;
    a.format = register_value_format!ubyte();
    b.format = a.format;
    ElementDesc desc;
    ElementDesc_Zigbee mapping = ElementDesc_Zigbee(cluster_id: 0xFC01, attribute_id: 7);
    controller.add_sample_element(&a, node.eui, desc, mapping, 1);
    mapping.manufacturer_code = 0x1490;
    controller.add_sample_element(&b, node.eui, desc, mapping, 1);
    controller.replay_known_attributes(*node);
    assert(a.record_value().asUint == 11 && b.record_value().asUint == 22);
}

unittest
{
    alias C = ZigbeeController;
    if (!zb_section_kind)
        zb_section_kind = register_profile_section("zb", alloc!ZigbeeProtocolModule());
    auto profile = parse_profile("elements:\n" ~
        "\tzb: 1, 32, u8\tdesc: voltage, , low\n" ~
        "\tzb: 1, 33, u8\tdesc: battery, , low\n" ~
        "\tzb: 1, 64, u8\tdesc: capacitor, , low\n" ~
        "\tzb: 0xFC01, 0(0x1490), u16:0.1m/s\tdesc: wind, m/s, report(10s 15m 1)\n" ~
        "\tzb: 6, 0, u8\tdesc: onoff, , report\n" ~
        "\tzb: 0xEF00, 24, bool\tdesc: state, , report\n" ~
        "\tzb: 0x0500, 0xFC00, bool\tdesc: alarm, , report\n" ~
        "\tzb: 6, 1, u8\tdesc: implicit\n" ~
        "\tzb: 6, 2, u8\tdesc: explicit_medium, , medium\n" ~
        "device-template:\n\tmodel: \"Test:Model:*\"\n\tcomponent:\n\t\tid: sensor\n" ~
        "\t\telement-map: speed, @1$wind\n" ~
        "\t\telement-map: level, @1$battery\tdesc: , report(1m 2h 2), \"Level\"\n" ~
        "\t\telement-map: enabled, @1$onoff\tdesc: , high, \"Enabled\"\n", "zigbee-sampling");
    assert(profile);
    scope(exit) free(profile);
    auto c = alloc!C(CID(2));
    scope(exit) free(c);
    c._zigbee_profile = profile;
    auto model = profile.get_model_template("Test:Model:1");
    assert(model);
    ref component = model.get_component(0, *profile);
    ElementDesc effective;
    ref inherited = component.get_element(0, *profile);
    assert(!inherited.override_schedule(inherited.get_element_desc(*profile), effective));
    ref level = component.get_element(1, *profile);
    assert(level.override_schedule(level.get_element_desc(*profile), effective));
    assert(effective.update_frequency == Frequency.report);
    assert(profile.schedules[effective.schedule - 1].settings == ReportSettings(60, 7200, 2));
    ref enabled = component.get_element(2, *profile);
    assert(enabled.override_schedule(enabled.get_element_desc(*profile), effective));
    assert(profile.schedules[effective.schedule - 1].rate == Frequency.high);
    assert(C.poll_seconds(Frequency.realtime) == 1 && C.poll_seconds(Frequency.medium) == 10);

    NodeMap n;
    n.eui = EUI64(2,1,2,3,4,5,6,7);
    n.desc.type = NodeType.sleepy_end_device;
    ref ep = n.get_endpoint(1);
    ep.profile_id = 0x0104;
    ep.get_cluster(1);
    ref wind = ep.get_cluster(0xFC01);
    static immutable string[] names = ["voltage", "battery", "capacitor", "wind", "onoff",
                                       "state", "alarm", "implicit", "explicit_medium"];
    Element[names.length] targets;
    foreach (i, ref target; targets)
    {
        auto index = profile.find_element(names[i]);
        assert(index >= 0);
        ref const d = profile.element_desc(cast(ushort)index);
        ref const mapping = profile.get_section!ElementDesc_Zigbee(zb_section_kind, d.element);
        target.format = desc_by_index(mapping.desc).format;
        c.add_sample_element(&target, n.eui, d, mapping, 1);
    }
    assert(!c.find_sample_element(n.eui, 1, 0xEF00, 24).schedule);
    assert(!c.find_sample_element(n.eui, 1, 0x0500, 0xFC00).schedule);
    assert(c.find_sample_element(n.eui, 1, 6, 1).schedule == c.find_sample_element(n.eui, 1, 6, 0).schedule);
    assert(c.find_sample_element(n.eui, 1, 6, 2).schedule);

    MonoTime now = getTime(), next;
    assert(!c.next_group(n, now, next) && next == MonoTime());
    n.sampling_window = now + 1.seconds;
    assert(c.next_group(n, now, next));
    ulong first = n.sampling_cursor;
    n.sampling_window = MonoTime();
    assert(!c.next_group(n, now, next));
    n.sampling_window = now + 1.seconds;
    assert(c.next_group(n, now, next) && n.sampling_cursor != first);
    C.Batch batch;
    auto battery = c.find_sample_element(n.eui, 1, 1, 33);
    assert(c.prepare_batch(n, *battery, now, batch));
    assert(batch.action == C.Action.read && batch.count == 3 && batch.length == 6);
    static immutable ubyte[] response = [33,0,0,0x20,137, 64,0,0,0x20,24, 32,0,0,0x20,32];
    ZCLStatus[3] ok = ZCLStatus.failure;
    c.apply_read_response(n, 1, 1, response, getSysTime(), 0, batch.ids[0..batch.count], ok[]);
    foreach (status; ok)
        assert(status == ZCLStatus.success);
    assert(targets[0].record_value().asLong == 32);
    assert(targets[1].record_value().asLong == 137);
    assert(targets[2].record_value().asLong == 24);
    c.finish_batch(batch, ok[], now);
    assert(battery.due == now + 60.seconds);
    assert(!c.prepare_batch(n, *battery, now + 59.seconds, batch));
    assert(c.prepare_batch(n, *battery, now + 180.seconds, batch) && batch.count == 3);
    c.finish_batch(batch, ok[], now + 180.seconds);
    assert(battery.due == now + 240.seconds);

    auto speed = c.find_sample_element(n.eui, 1, 0xFC01, 0, 0x1490);
    // a report element is read first, which gives it a value and an attribute the interview missed a type
    assert(c.prepare_batch(n, *speed, now, batch) && batch.action == C.Action.read && batch.count == 1);
    static immutable ubyte[] first_wind = [0,0,0,0x21,52,0];
    c.apply_read_response(n, 1, 0xFC01, first_wind, getSysTime(), 0x1490, batch.ids[0..1], ok[0..1]);
    assert(ok[0] == ZCLStatus.success && targets[3].record_update() != SysTime());
    c.finish_batch(batch, ok[0..1], now);
    wind.get_attribute(0, 0x1490).access = ZCLAccess.read_report;
    assert(c.prepare_batch(n, *speed, now, batch) && batch.action == C.Action.bind);
    ubyte[22] bind;
    auto destination = EUI64(2,9,8,7,6,5,4,3);
    C.bind_request(bind, n.eui, 1, 0xFC01, destination, 2);
    assert(bind[0] == 0 && bind[1..9] == n.eui.b[] && bind[9] == 1 && bind[10] == 1 && bind[11] == 0xFC);
    assert(bind[12] == 3 && bind[13..21] == destination.b[] && bind[21] == 2);
    speed.bound = true;
    assert(c.prepare_batch(n, *speed, now, batch) && batch.action == C.Action.configure);
    assert(batch.length == 10 && batch.bytes[3] == 0x21 && batch.bytes[8] == 1);
    c.finish_batch(batch, ok[0..1], now);
    assert(speed.configured && !c.prepare_batch(n, *speed, now + 900.seconds, batch));
    ubyte[5] header;
    ZCLHeader hdr;
    hdr.command = ZCLCommand.configure_reporting;
    hdr.manufacturer_code = speed.manufacturer;
    assert(format_zcl_header(hdr, header[]) == 5);
    assert(header[0] == 4 && header[1] == 0x90 && header[2] == 0x14 && header[4] == 6);
    foreach (i; 1..3)
    {
        auto overdue = now + (910 * i).seconds;
        assert(c.prepare_batch(n, *speed, overdue, batch) && batch.action == C.Action.read);
        c.finish_batch(batch, ok[0..1], overdue);
        assert(c.prepare_batch(n, *speed, overdue, batch) && batch.action == C.Action.configure);
        c.finish_batch(batch, ok[0..1], overdue);
    }
    // it accepted every request but never reported
    foreach (i; 0..2)
    {
        auto overdue = speed.due;
        assert(c.prepare_batch(n, *speed, overdue, batch) && batch.action == C.Action.read);
        c.finish_batch(batch, ok[0..1], overdue);
        assert(speed.due == overdue + 900.seconds);
    }
    ++n.attachment;
    assert(c.next_group(n, now, next) && !speed.primed && !speed.bound && !speed.configured);
    wind.get_attribute(0, 0x1490).access = ZCLAccess.read;
    assert(c.prepare_batch(n, *speed, now, batch) && batch.action == C.Action.read);
    c.finish_batch(batch, ok[0..1], now);
    assert(!c.prepare_batch(n, *speed, now, batch) && !speed.rejected);
    assert(c.prepare_batch(n, *speed, now + 900.seconds, batch) && batch.action == C.Action.read);

    ref onoff = ep.get_cluster(6);
    onoff.get_attribute(0).data_type = ZCLDataType.boolean;
    auto sw = c.find_sample_element(n.eui, 1, 6, 0);
    sw.primed = sw.bound = true;
    c.find_sample_element(n.eui, 1, 6, 2).rejected = true;
    assert(c.prepare_batch(n, *sw, now, batch) && batch.length == 8 && batch.unknown[0]);
    ZCLStatus[1] failed = ZCLStatus.failure;
    c.finish_batch(batch, failed[], now);
    assert(!sw.rejected && sw.due == now + 900.seconds);
    sw.due = now;
    c.finish_batch(batch, ok[0..1], now);
    assert(sw.configured && sw.due == now + 910.seconds);
    assert(c.prepare_batch(n, *sw, sw.due, batch) && batch.action == C.Action.read);
    ZCLStatus[2] missing = ZCLStatus.unsupported_attribute;
    c.finish_batch(batch, missing[0..batch.count], sw.due);
    assert(sw.rejected);
    c._zigbee_profile = null;
}


private:

__gshared immutable ubyte[4] g_power_levels = [ 0, 33, 66, 100 ];

struct TuyaDP
{
    ubyte dp_id;
    TuyaDataType dp_type;
    const(ubyte)[] dp_data;
}

TuyaDP parse_dp(const(ubyte)[] data)
{
    if (data.length < 5)
        return TuyaDP(0, cast(TuyaDataType)0, null);
    ubyte id = data[0];
    TuyaDataType type = cast(TuyaDataType)data[1];
    ushort len = data[2..4].bigEndianToNative!ushort;
    if (data.length < 4 + len)
        return TuyaDP(0, cast(TuyaDataType)0, null);
    return TuyaDP(id, type, data[4 .. 4 + len]);
}

bool decode_dp(ref const TuyaDP dp, ref Variant result)
{
    switch (dp.dp_type)
    {
        case TuyaDataType.raw:
            result = Variant(cast(const(void)[])dp.dp_data);
            return true;
        case TuyaDataType.string:
            result = Variant(cast(const(char)[])dp.dp_data);
            return true;
        case TuyaDataType.bool_:
            if (dp.dp_data.length != 1)
                return false;
            result = Variant(dp.dp_data[0] != 0);
            return true;
        case TuyaDataType.value:
            if (dp.dp_data.length != 4)
                return false;
            result = Variant(dp.dp_data[0..4].bigEndianToNative!uint);
            return true;
        case TuyaDataType.enum_:
            if (dp.dp_data.length != 1)
                return false;
            result = Variant(dp.dp_data[0]);
            return true;
        case TuyaDataType.bitmap:
            if (dp.dp_data.length == 1)
                result = Variant(dp.dp_data[0]);
            else if (dp.dp_data.length == 2)
                result = Variant(dp.dp_data[0..2].bigEndianToNative!ushort);
            else if (dp.dp_data.length == 4)
                result = Variant(dp.dp_data[0..4].bigEndianToNative!uint);
            else
                return false;
            return true;
        default:
            return false;
    }
}

ptrdiff_t encode_dp(ubyte datapoint, ref const Variant value, TuyaDataType type, ref const SampleDesc desc, ubyte length, ubyte[] buffer)
{
    if (buffer.length < 4)
        return -1;

    buffer[0] = datapoint;
    buffer[1] = type;

    if (type == TuyaDataType.string)
    {
        if (!value.isString)
            return -1;
        const(char)[] str = value.asString[];
        if (str.length > 0xFFFF || buffer.length < 4 + str.length)
            return -1;
        buffer[2..4] = (cast(ushort)str.length).nativeToBigEndian;
        buffer[4..4 + str.length] = cast(ubyte[])str[];
        return 4 + str.length;
    }
    if (!desc.valid || length == 0 || buffer.length < 4 + length)
        return -1;

    const(DataFormat)* fmt = desc.fmt;
    Scalar scalar;
    if (!fmt.is_scalar || !unbox_scalar(value, *fmt, scalar))
        return -1;
    if (!emit_record(scalar.raw[0 .. fmt.stride], desc, buffer[4 .. 4 + length]))
        return -1;
    buffer[2..4] = (cast(ushort)length).nativeToBigEndian;
    return 4 + length;
}

uint get_zigbee_time()
{
    return cast(uint)(getSysTime().unixTimeNs() / 1_000_000_000);
}

ptrdiff_t write_attribute(T)(ubyte[] buffer, const T attribute, ZCLDataType type_override = ZCLDataType.no_data)
{
    static if (is(T E == enum) && T.sizeof <= 2)
        return write_attribute!E(buffer, attribute, E.sizeof == 1 ? ZCLDataType.enum8 : ZCLDataType.enum16);
    else static if (is(T == bool))
        return write_attribute(buffer, ubyte(attribute), type_override == ZCLDataType.no_data ? ZCLDataType.boolean : type_override);
    else static if (is(T == byte))
        return write_attribute(buffer, ubyte(attribute), type_override == ZCLDataType.no_data ? ZCLDataType.int8 : type_override);
    else static if (is(T == short))
        return write_attribute(buffer, ushort(attribute), type_override == ZCLDataType.no_data ? ZCLDataType.int16 : type_override);
    else static if (is(T == int))
        return write_attribute(buffer, uint(attribute), type_override == ZCLDataType.no_data ? ZCLDataType.int32 : type_override);
    else static if (is(T == long))
        return write_attribute(buffer, ulong(attribute), type_override == ZCLDataType.no_data ? ZCLDataType.int64 : type_override);
    else static if (is(T == float))
        return write_attribute(buffer, *cast(uint*)&attribute, ZCLDataType.single_prec_float);
    else static if (is(T == double))
        return write_attribute(buffer, *cast(ulong*)&attribute, ZCLDataType.double_prec_float);
    else static if (is(T == ubyte))
    {
        if (buffer.length < 3)
            return -1;
        buffer[0] = ZCLStatus.success;
        buffer[1] = type_override == ZCLDataType.no_data ? ZCLDataType.uint8 : type_override;
        buffer[2] = attribute;
        return 3;
    }
    else static if (is(T == ushort))
    {
        if (buffer.length < 4)
            return -1;
        buffer[0] = ZCLStatus.success;
        buffer[1] = type_override == ZCLDataType.no_data ? ZCLDataType.uint16 : type_override;
        buffer[2..4] = attribute.nativeToLittleEndian;
        return 4;
    }
    else static if (is(T == uint))
    {
        if (buffer.length < 6)
            return -1;
        buffer[0] = ZCLStatus.success;
        buffer[1] = type_override == ZCLDataType.no_data ? ZCLDataType.uint32 : type_override;
        buffer[2..6] = attribute.nativeToLittleEndian;
        return 6;
    }
    else static if (is(T == ulong))
    {
        if (buffer.length < 10)
            return -1;
        buffer[0] = ZCLStatus.success;
        buffer[1] = type_override == ZCLDataType.no_data ? ZCLDataType.uint64 : type_override;
        buffer[2..10] = attribute.nativeToLittleEndian;
        return 10;
    }
    else static if (is(T == const(ubyte)[]) || is(T == const(void)[]) || is(T : const(char)[]))
    {
        if (buffer.length < 3 + attribute.length + (attribute.length > 0xFF))
            return -1;
        buffer[0] = ZCLStatus.success;
        static if (is(T : const(char)[]))
            buffer[1] = attribute.length <= 0xFF ? ZCLDataType.char_string : ZCLDataType.long_char_string;
        else
            buffer[1] = attribute.length <= 0xFF ? ZCLDataType.octet_string : ZCLDataType.long_octet_string;
        if (attribute.length <= 0xFF)
        {
            buffer[2] = cast(ubyte)attribute.length;
            buffer[3 .. 3 + attribute.length] = cast(const(ubyte)[])attribute;
            return 3 + attribute.length;
        }
        else
        {
            buffer[2..4] = (cast(ushort)attribute.length).nativeToLittleEndian;
            buffer[4 .. 4 + attribute.length] = cast(const(ubyte)[])attribute;
            return 4 + attribute.length;
        }
    }
    else
        static assert(false, "unsupported attribute type");
}
