module protocol.zigbee;

version (zigbee):

import urt.array;
import urt.conv : parse_uint, parse_uint_with_base;
import urt.endian;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.mem.temp : talloc, tconcat, tformat;
import urt.meta.enuminfo : enum_key_from_value;
import urt.meta.nullable;
import urt.string;
import urt.time;
import urt.util : max;
import urt.variant;

import manager;
import manager.collection;
import manager.config : ConfItem;
import manager.console.command;
import manager.console.session;
import manager.console.table;
import manager.device;
import manager.plugin;
import manager.profile;
import manager.sample.spec : stream_be_context, stream_le_context;

version (zigbee_ezsp)
{
    import protocol.ezsp;
    import protocol.ezsp.client;
    import protocol.ezsp.commands;
}
import protocol.zigbee.aps : profile_name;
import protocol.zigbee.client;
import protocol.zigbee.controller;
import protocol.zigbee.coordinator;
import protocol.zigbee.router;
import protocol.zigbee.zcl;
import protocol.zigbee.zdo : ZDOStatus;

import router.iface;
import protocol.zigbee.iface;

nothrow @nogc:


package __gshared uint zb_section_kind;

enum TuyaDataType : ubyte
{
    raw = 0,
    bool_ = 1,
    value = 2,
    string = 3,
    enum_ = 4,
    bitmap = 5
}

struct ElementDesc_Zigbee
{
    ushort cluster_id;
    ushort attribute_id;
    ushort manufacturer_code;
    ushort desc = ushort.max;
    ubyte length;
    TuyaDataType tuya_type;
}

enum NodeType : ubyte
{
    unknown = 0,
    coordinator = 1,
    router = 2,
    end_device = 3,
    sleepy_end_device = 4
}

enum CurrentPowerMode : ubyte
{
    receiver_on_when_idle = 0,
    receiver_off_when_idle = 1,
    rx_on_during_periodic_intervals = 2,
}

enum PowerSource : ubyte
{
    mains = 1,
    battery = 2,
    disposable_battery = 4,
}

enum ZigbeeResult : ubyte
{
    success = 0,
    failed,
    buffered,
    insufficient_buffer,
    truncated,
    unexpected,
    pending,
    aborted,
    no_network,
    timeout,
    invalid_parameter,
    not_permitted,
    unsupported_cluster,
    unsupported
}

struct NodeMap
{
    struct BasicInfo
    {
        // basic info: (from basic cluster)
        ubyte zcl_ver;
        ubyte app_ver;
        ubyte stack_ver;
        ubyte hw_ver;
        ZCLPowerSource power_source;
        String mfg_name;
        String model_name;
        String sw_build_id;
        String product_code;
        String product_url;
    }

    struct NodeDescriptor
    {
        NodeType type;
        ubyte freq_bands;
        ubyte mac_capabilities;

        ushort manufacturer_code;

        ubyte server_capabilities;
        ubyte stack_compliance_revision;

        ubyte max_nsdu; // max message payload size
        ushort max_asdu_in; // max message size with fragmentation
        ushort max_asdu_out;

        bool complex_desc;
        bool user_desc;
        bool extended_active_ep_list;
        bool extended_simple_desc_list;
    }

    struct PowerDescriptor
    {
        CurrentPowerMode current_mode;
        ubyte available_sources;
        ubyte current_source;
        ubyte batt_level; // percent
    }

    struct Endpoint
    {
        ubyte endpoint;
        bool dynamic;
        ushort profile_id;
        ushort device_id;
        ubyte device_version;
        ubyte initialised;
        Map!(ushort, Cluster) clusters;
        Array!ushort out_clusters; // the clusters that this endpoint can send requests to

    nothrow @nogc:
        bool has_cluster(ushort cluster_id) const pure
            => (cluster_id in clusters) !is null;

        bool has_ias_zone() const pure
            => (initialised & ias_profile_mask) != 0 || has_cluster(0x0500);

        ubyte ias_attempts() const pure
            => (initialised & ias_attempts_mask) >> 4;

        bool ias_enrolled() const pure
            => (initialised & ias_enrolled_mask) != 0;

        void reset_ias_enrollment()
        {
            initialised &= ~(ias_attempts_mask | ias_enrolled_mask);
        }

        void mark_ias_profile()
        {
            initialised |= ias_profile_mask;
        }

        void note_ias_attempt()
        {
            if (ias_attempts < 3)
                initialised += 0x10;
        }

        void mark_ias_enrolled()
        {
            initialised |= ias_enrolled_mask;
        }

        ref Cluster get_cluster(ushort cluster_id)
        {
            Cluster* cluster = cluster_id in clusters;
            if (!cluster)
                cluster = clusters.insert(cluster_id, Cluster(cluster_id: cluster_id, dynamic: true));
            return *cluster;
        }

        ref Attribute get_attribute(ushort cluster_id, ushort attribute_id)
            => get_cluster(cluster_id).get_attribute(attribute_id);

    private:
        // Endpoint interview state occupies bits 0 and 1.
        enum ubyte ias_attempts_mask = 0x30;
        enum ubyte ias_enrolled_mask = 0x40;
        enum ubyte ias_profile_mask = 0x80;
    }

    struct Cluster
    {
        ushort cluster_id;
        bool dynamic; // true when the cluster was reported but not listed in the zdo...
        ubyte initialised;
        bool scan_in_progress;
        Map!(uint, Attribute) attributes; // keyed by manufacturer << 16 | attribute

    nothrow @nogc:
        ref Attribute get_attribute(ushort attribute_id, ushort manufacturer = 0)
        {
            uint key = (uint(manufacturer) << 16) | attribute_id;
            Attribute* attr = key in attributes;
            if (!attr)
                attr = attributes.insert(key, Attribute(attribute_id: attribute_id, manufacturer: manufacturer, data_type: ZCLDataType.no_data));
            return *attr;
        }
    }

    struct Attribute
    {
        ushort attribute_id;
        ushort manufacturer; // 0 for a standard attribute
        ZCLDataType data_type;
        ZCLAccess access;
        Variant value;
        SysTime last_updated;

    nothrow @nogc:
        this(this) @disable;
        this(ref Attribute rh)
        {
            this.attribute_id = rh.attribute_id;
            this.manufacturer = rh.manufacturer;
            this.data_type = rh.data_type;
            this.access = rh.access;
            this.value = rh.value;
            this.last_updated = rh.last_updated;
        }
        version (EnableMoveSemantics) {
        this(Attribute rh)
        {
            this.attribute_id = rh.attribute_id;
            this.manufacturer = rh.manufacturer;
            this.data_type = rh.data_type;
            this.access = rh.access;
            this.value = rh.value.move;
            this.last_updated = rh.last_updated;
        }
        }
    }

    String name;
    EUI64 eui;

    ZigbeeNode node;
    BaseInterface via; // TODO: do we need this? DELETE ME?

    Device device; // if a device has been created for this node

    uint address_revision;
    ushort pan_id = 0xFFFF; // not joined
    ushort id = 0xFFFE; // not online
    ushort parent_id = 0xFFFE;
    ubyte initialised;
    ubyte interview_failures;
    const(char)[] interview_failed; // why the last attempt stopped
    MonoTime retry_after;
    ZigbeeResult interview_result;
    ZDOStatus interview_status;
    uint attachment;
    MonoTime sampling_window;
    ulong sampling_cursor;
    ubyte prime_attempts;
    ubyte lqi;
    byte rssi;
    bool discovered;
    bool scan_in_progress;
    bool woke_during_scan;
    bool device_created;

    NodeDescriptor desc;
    PowerDescriptor power;
    BasicInfo basic_info;

    Map!(ubyte, Endpoint) endpoints;
    Map!(ubyte, Variant) tuya_datapoints;

    SysTime last_seen;

nothrow @nogc:
    bool available() const pure
        => pan_id != 0xFFFF && id != 0xFFFE;

    void publish_address()
    {
        if (device)
            if (auto address = device.find_element("status.network.zigbee.address"))
                address.value = id;
    }

    void seen(bool identified = false)
    {
        if (identified)
            address_revision = get_module!ZigbeeProtocolModule._revision;
        last_seen = getSysTime();
        if (device)
            device.set_online(cast(void*)get_module!ZigbeeProtocolModule, true);
    }

    ref Endpoint get_endpoint(ubyte endpoint_id)
    {
        Endpoint* ep = endpoint_id in endpoints;
        if (ep is null)
        {
            ep = endpoints.insert(endpoint_id, Endpoint(endpoint: endpoint_id, dynamic: true));
            initialised &= 0xF;
        }
        return *ep;
    }

    ref Cluster get_cluster(ubyte endpoint_id, ushort cluster_id)
    {
        ref Endpoint ep = get_endpoint(endpoint_id);
        return ep.get_cluster(cluster_id);
    }

    ref Attribute get_attribute(ubyte endpoint_id, ushort cluster_id, ushort attribute_id)
    {
        ref Endpoint ep = get_endpoint(endpoint_id);
        return ep.get_attribute(cluster_id, attribute_id);
    }

    MutableString!0 get_fingerprint()
    {
        // build a fingerprint string...
        if (basic_info.sw_build_id)
            return MutableString!0(Concat, basic_info.mfg_name, ':', basic_info.model_name, ':', basic_info.sw_build_id);
        else
            return MutableString!0(Concat, basic_info.mfg_name, ':', basic_info.model_name, ':', basic_info.hw_ver, '.', basic_info.app_ver);
    }

    const(char)[] interview_stages() const
    {
        if (initialised == 0xFF)
            return "complete";
        char[] stages = cast(char[])talloc(7);
        size_t length;
        foreach (i, stage; "npeca")
            if (initialised & (1 << i))
                stages[length++] = stage;
        if (initialised & 0x40)
            stages[length++] = 'b';
        if (initialised & 0x80)
            stages[length++] = 'B';
        return length ? stages[0 .. length] : "-";
    }

    const(char)[] interview_failure() const
    {
        if (interview_result != ZigbeeResult.success)
            return tconcat(interview_failed, ": ", enum_key_from_value!ZigbeeResult(interview_result));
        if (interview_status != ZDOStatus.success)
            return tformat("{0}: status {1,02x}", interview_failed, ubyte(interview_status));
        return interview_failed;
    }

    const(char)[] interview_state(MonoTime now) const
    {
        if (!available)
            return "offline";
        if (initialised == 0xFF)
            return "ready";
        if (scan_in_progress)
            return woke_during_scan ? "scanning*" : "scanning";
        if (retry_after != MonoTime() && now < retry_after)
            return retry_after == wake_only ? "wake" : tconcat("retry ", (retry_after - now).as!"seconds", "s");
        return "pending";
    }
}

struct ZigbeeProtocolModule
{
    mixin DeclareStaticModule!"protocol.zigbee";
    static __gshared ZigbeeProtocolModule module_state;
nothrow @nogc:

    struct UnknownNode
    {
        BaseInterface via;
        ushort pan_id;
        ushort id;
        uint request;
        bool probing;
    }


    Map!(EUI64, NodeMap) nodes_by_eui;
    Map!(uint, NodeMap*) nodes_by_pan;
    Array!UnknownNode unknown_nodes;
    private uint _revision;

    void init()
    {
        import protocol.zigbee.aps : APSFrame;

//        register_packet_codec!NWKFrame();
        register_packet_codec!APSFrame();

        zb_section_kind = register_profile_section("zb", &this);

        g_app.console.register_collection!ZigbeeInterface();
        g_app.console.register_collection!ZigbeeNode();
        g_app.console.register_collection!ZigbeeRouter();
        g_app.console.register_collection!ZigbeeCoordinator();
        g_app.console.register_collection!ZigbeeEndpoint();
        g_app.console.register_collection!ZigbeeController();

        version (zigbee_ezsp)
            g_app.console.register_command!scan("/protocol/zigbee", &this);
        g_app.console.register_command!form("/protocol/zigbee", &this);
        g_app.console.register_command!(nodes_print, "nodes")("/protocol/zigbee", &this);
        g_app.console.register_command!describe("/protocol/zigbee", &this);
        g_app.console.register_command!(zcl_read, "read")("/protocol/zigbee", &this);
        g_app.console.register_command!(zcl_write, "write")("/protocol/zigbee", &this);

        g_app.schedule(getTime() + liveness_scan_interval, &liveness_scan);
    }

    uint element_size(uint)
        => cast(uint)ElementDesc_Zigbee.sizeof;

    void count_element(uint, ref const ConfItem, ref ProfileSize) {}

    bool parse_element(uint, ref const ConfItem item, void[] slot, ref ProfileBuilder b)
    {
        const(char)[] tail = item.value;
        ElementDesc_Zigbee* zb = cast(ElementDesc_Zigbee*)slot.ptr;
        *zb = ElementDesc_Zigbee.init;

        const(char)[] cluster = tail.split!',';
        const(char)[] attr_field = tail.split!',';
        const(char)[] attribute = attr_field.split!'(';
        const(char)[] type = tail.split!','.unQuote;
        const(char)[] following = tail.split!','.unQuote;

        size_t taken;
        ulong value = cluster.parse_uint_with_base(&taken);
        if (taken != cluster.length || value > ushort.max)
        {
            writeWarning("Invalid Zigbee cluster ID: ", cluster);
            return false;
        }
        zb.cluster_id = cast(ushort)value;

        value = attribute.parse_uint_with_base(&taken);
        if (taken != attribute.length || value > ushort.max)
        {
            writeWarning("Invalid Zigbee attribute ID: ", attribute);
            return false;
        }
        zb.attribute_id = cast(ushort)value;

        if (attr_field.length)
        {
            if (attr_field[$-1] != ')')
            {
                writeWarning("Invalid Zigbee manufacturer code: ", attr_field);
                return false;
            }
            attr_field = attr_field[0 .. $-1].trimBack;
            value = attr_field.parse_uint_with_base(&taken);
            if (taken != attr_field.length || value > ushort.max)
            {
                writeWarning("Invalid Zigbee manufacturer code: ", attr_field);
                return false;
            }
            zb.manufacturer_code = cast(ushort)value;
        }

        if (type.empty)
            return true;

        const(char)[] value_type = type;
        const(char)[] family = value_type.split!('/', false);
        if (family.startsWith("str"))
            zb.tuya_type = TuyaDataType.string;
        else if (family.startsWith("bf"))
            zb.tuya_type = TuyaDataType.bitmap;
        else if (family.startsWith("enum"))
            zb.tuya_type = TuyaDataType.enum_;
        else if (family.startsWith("bool"))
            zb.tuya_type = TuyaDataType.bool_;
        else
            zb.tuya_type = TuyaDataType.value;

        if (zb.cluster_id == 0xEF00)
        {
            if (!b.compile_value(type, following, stream_be_context, zb.desc, zb.length))
                return false;
        }
        else if (!b.compile_value(type, following, stream_le_context, zb.desc, zb.length))
            return false;

        if (zb.cluster_id == 0xEF00)
        {
            if (zb.tuya_type == TuyaDataType.bitmap)
            {
                if (!(zb.length == 1 || zb.length == 2 || zb.length == 4))
                    writeWarning("Tuya bitmap datapoint '", b.element_id, "' must be 1, 2, 4 bytes");
            }
            else if (zb.tuya_type == TuyaDataType.enum_)
            {
                if (zb.length != 1)
                    writeWarning("Tuya enum datapoint '", b.element_id, "' must be 1 byte");
            }
            else if (zb.tuya_type == TuyaDataType.bool_)
            {
                if (zb.length != 1)
                    writeWarning("Tuya bool datapoint '", b.element_id, "' must be 1 byte");
            }
            else if (zb.tuya_type == TuyaDataType.value && zb.length != 4)
                writeWarning("Tuya value datapoint '", b.element_id, "' must be 4 bytes");
        }
        return true;
    }

    void update()
    {
        // TODO: check; should coordinators or interfaces come first?
        //       does one produce changes which will be consumed by the other?
        Collection!ZigbeeNode().update_all();
        // TODO: routers? nodes? should they be updated together? shoud routers populate the node pool?
        Collection!ZigbeeEndpoint().update_all();
        Collection!ZigbeeController().update_all();
    }

    NodeMap* add_node(EUI64 eui, BaseInterface via = null)
    {
        assert(!eui.is_zigbee_broadcast, "Invalid EUI64");
        assert(eui !in nodes_by_eui, "Already exists");
        return nodes_by_eui.insert(eui, NodeMap(eui: eui, discovered: via !is null, via: via));
    }

    NodeMap* attach_node(EUI64 eui, ushort pan_id, ushort id)
    {
        assert(!eui.is_zigbee_broadcast, "Invalid EUI64");
        assert(pan_id != 0xFFFF && id != 0xFFFE, "Invalid pan_id/id");

        NodeMap* n = eui in nodes_by_eui;
        if (!n)
            n = nodes_by_eui.insert(eui, NodeMap(eui: eui));
        forget_pending(pan_id, id);
        if (n.id != id || n.pan_id != pan_id)
        {
            if (n.available)
                detach_node(n.pan_id, n.id);
            if (find_node(pan_id, id))
                detach_node(pan_id, id);
            n.id = id;
            n.pan_id = pan_id;
            nodes_by_pan.insert((cast(uint)pan_id << 16) | id, n);
            n.publish_address();
        }
        n.address_revision = _revision;
        note_awake(n);
        return n;
    }

    void remove_node(EUI64 eui)
    {
        NodeMap* n = eui in nodes_by_eui;
        if (!n)
            return;
        if (n.available)
            detach_node(n.pan_id, n.id);
        if (n.device)
            n.device.remove_online_source(cast(void*)&this);
        nodes_by_eui.remove(eui);
    }

    void forget_pending(ushort pan_id, ushort id)
    {
        foreach (i, ref unk; unknown_nodes)
        {
            if (pan_id == unk.pan_id && id == unk.id)
            {
                unknown_nodes.remove(i);
                break;
            }
        }
    }

    void detach_node(ushort pan_id, ushort id)
    {
        forget_pending(pan_id, id);
        uint local_id = ((cast(uint)pan_id << 16) | id);
        NodeMap** n = local_id in nodes_by_pan;
        if (!n)
            return;
        auto node = *n;
        ++node.attachment;
        node.sampling_window = MonoTime();
        nodes_by_pan.remove(local_id);
        node.address_revision = _revision;
        node.pan_id = 0xFFFF;
        node.id = 0xFFFE;
        node.parent_id = 0xFFFE;
        node.publish_address();
        if (node.device)
            node.device.set_online(cast(void*)&this, false);
    }

    void detach_all_nodes(BaseInterface iface)
    {
        foreach (ref kvp; nodes_by_eui)
        {
            if (kvp.value.via is iface)
            {
                if (kvp.value.pan_id != 0xFFFF && kvp.value.id != 0xFFFE)
                    detach_node(kvp.value.pan_id, kvp.value.id);
                kvp.value.scan_in_progress = false;
            }
        }

        for (size_t i = 0; i < unknown_nodes.length; )
        {
            if (unknown_nodes[i].via is iface)
                unknown_nodes.remove(i);
            else
                ++i;
        }
    }

    NodeMap* find_node(EUI64 eui)
        => eui in nodes_by_eui;

    NodeMap* find_node(ushort pan_id, ushort id)
    {
        NodeMap** n = ((cast(uint)pan_id << 16) | id) in nodes_by_pan;
        if (n)
            return *n;
        return null;
    }

    // battery devices legitimately report as seldom as daily, so their quiet window is generous
    enum liveness_scan_interval = dur!"minutes"(1);
    enum router_quiet_limit = dur!"hours"(2);
    enum end_device_quiet_limit = dur!"hours"(26);

    void liveness_scan(MonoTime scheduled)
    {
        SysTime now = getSysTime();
        foreach (ref NodeMap n; nodes_by_eui.values)
        {
            if (!n.device || n.last_seen == SysTime())
                continue;
            Duration limit = n.desc.type >= NodeType.end_device ? end_device_quiet_limit : router_quiet_limit;
            if (now - n.last_seen >= limit)
                n.device.set_online(cast(void*)&this, false);
        }
        g_app.schedule(getTime() + liveness_scan_interval, &liveness_scan);
    }

    void note_awake(NodeMap* node)
    {
        if (!node)
            return;
        foreach (ZigbeeController c; Collection!ZigbeeController().values)
            c.node_awake(node);
    }

    // A reply belongs to one observation, even if the address becomes vacant again.
    uint begin_request(ref UnknownNode unk, bool probing)
    {
        if (++_revision == 0)
            ++_revision;
        unk.probing = probing;
        unk.request = _revision;
        return unk.request;
    }

    UnknownNode* pending_request(void* token)
    {
        foreach (ref unk; unknown_nodes)
            if (unk.request && unk.request == cast(size_t)token)
                return &unk;
        return null;
    }

    void complete_request(UnknownNode pending, EUI64 eui)
    {
        auto known = find_node(eui);
        // Only move an existing identity if its mapping predates this request.
        if (known && ((known.available && known.pan_id != pending.pan_id) ||
                      _revision - known.address_revision <= _revision - pending.request))
        {
            forget_pending(pending.pan_id, pending.id);
            return;
        }

        auto n = attach_node(eui, pending.pan_id, pending.id);
        n.via = pending.via;
        n.seen();
        note_awake(n);
    }

    void note_work()
    {
        foreach (ZigbeeController c; Collection!ZigbeeController().values)
            c.work_pending();
    }

    version (zigbee_ezsp)
    {
        // /protocol/zigbee/scan command
        EnergyScanState scan(Session session, const(char)[] ezsp_client, Nullable!bool energy_scan)
        {
            EZSPClient c = Collection!EZSPClient().get(ezsp_client);
            if (!c)
            {
                session.write_line("EZSP client does not exist: ", ezsp_client);
                return null;
            }

            EnergyScanState state = alloc!EnergyScanState(session, c);
            c.set_message_handler(&state.message_handler);
            c.send_command!EZSP_StartScan(&state.start_scan, energy_scan ? EzspNetworkScanType.ENERGY_SCAN : EzspNetworkScanType.ACTIVE_SCAN, 0x07FFF800, energy_scan ? 1 : 3);
            return state;
        }
    }

    CommandState nodes_print(Session session)
    {
        if (nodes_by_eui.length == 0 && unknown_nodes.length == 0)
        {
            session.write_line("No zigbee nodes");
            return null;
        }

        Table t;
        if (nodes_by_eui.length != 0)
        {
            MonoTime now = getTime();
            SysTime now_sys = getSysTime();
            t.add_column("eui");
            t.add_column("interface");
            t.add_column("pan");
            t.add_column("id");
            t.add_column("type");
            t.add_column("state");
            t.add_column("interview");
            t.add_column("fails", Table.TextAlign.right);
            t.add_column("device");
            t.add_column("lqi", Table.TextAlign.right);
            t.add_column("rssi", Table.TextAlign.right);
            t.add_column("seen", Table.TextAlign.right);

            foreach (ref NodeMap n; nodes_by_eui.values)
            {
                bool seen = n.last_seen != SysTime();

                t.add_row();
                t.cell(tconcat(n.eui));
                t.cell(n.available && n.via ? n.via.name[] : "-");
                t.cell(n.pan_id == 0xFFFF ? "-" : tformat("{0,04x}", n.pan_id));
                t.cell(n.available ? tformat("{0,04x}", n.id) : "-");
                t.cell(enum_key_from_value!NodeType(n.desc.type));

                t.cell(n.interview_state(now));
                t.cell(n.interview_stages);
                t.cell(n.interview_failures ? tconcat(n.interview_failures) : "-");
                t.cell(n.device ? n.device.id[] : "-");
                t.cell(seen ? tconcat(n.lqi) : "-");
                t.cell(seen ? tconcat(n.rssi) : "-");
                t.cell(seen ? tconcat((now_sys - n.last_seen).as!"seconds", "s") : "-");
            }
        }

        Table u;
        if (unknown_nodes.length != 0)
        {
            u.add_column("interface");
            u.add_column("pan");
            u.add_column("unresolved id");
            u.add_column("state");
            foreach (ref unk; unknown_nodes)
            {
                u.add_row();
                u.cell(unk.via ? unk.via.name[] : "-");
                u.cell(tformat("{0,04x}", unk.pan_id));
                u.cell(tformat("{0,04x}", unk.id));
                u.cell(unk.request ? "probing" : "pending");
            }
        }
        return t.num_cols ? print_table(session, t, u) : print_table(session, u);
    }

    // /protocol/zigbee/form command
    void form(Session session, ZigbeeInterface iface)
    {
        if (!iface.running || !iface.coordinator)
            session.write_line("No coordinator is running on ", iface.name);
        else if (!iface.form_network())
            session.write_line(iface.name, " cannot form a new network; the one it is on is unchanged");
        else
            session.write_line("Leaving the network and forming a new one; pair every device again once the log shows it is up");
    }

    // /protocol/zigbee/describe command
    CommandState describe(Session session, ref const(Variant) node)
    {
        NodeMap* n = resolve_node(session, node, false);
        if (!n)
            return null;

        SysTime now = getSysTime();

        // one signature for every line: each other set of argument types would instantiate the formatter again
        void put(const(char)[] fmt, const(char)[] text, uint a = 0, uint b = 0, uint c = 0, uint d = 0)
        {
            pragma(inline, false);
            session.writef(fmt, text, a, b, c, d);
        }

        put("node {0}", tconcat(n.eui));
        put(" {0}\n", n.name[]);
        if (n.available)
            put("  address: 0x{1,04x} on pan {2,04x}\n", null, n.id, n.pan_id);
        put("  interview: {0}", n.interview_state(getTime()));
        put(", stages {0}\n", n.interview_stages);
        if (n.interview_failed)
            put("  last failure: {0}\n", n.interview_failure);
        if (n.last_seen != SysTime())
            put("  last seen: {1}s ago, lqi {2}, rssi {0}\n", tconcat(n.rssi), cast(uint)max((now - n.last_seen).as!"seconds", 0L), n.lqi);
        put("  device: {0}\n", n.device ? n.device.id[] : "-");

        if (n.initialised & 0x01)
        {
            put("  type: {0}, manufacturer {1,04x}, stack revision {2}, mac capabilities {3,02x}, server capabilities {4,02x}\n",
                enum_key_from_value!NodeType(n.desc.type), n.desc.manufacturer_code, n.desc.stack_compliance_revision, n.desc.mac_capabilities, n.desc.server_capabilities);
            put("  max message: {1} bytes, fragmented {2} in, {3} out\n", null, n.desc.max_nsdu, n.desc.max_asdu_in, n.desc.max_asdu_out);
        }
        if (n.initialised & 0x02)
            put("  power: mode {1}, sources {2,02x}, using {3,02x}, level {4}%\n", null, n.power.current_mode, n.power.available_sources, n.power.current_source, n.power.batt_level);
        if (n.initialised & 0x80)
            put("  fingerprint: {0}\n", n.get_fingerprint()[]);

        foreach (ref kvp; n.tuya_datapoints)
            put("  tuya datapoint {1}: {0}\n", tconcat(kvp.value), kvp.key);

        Table t;
        t.add_column("ep", Table.TextAlign.right);
        t.add_column("cluster");
        t.add_column("mfr");
        t.add_column("attribute");
        t.add_column("type");
        t.add_column("access");
        t.add_column("value");
        t.add_column("age", Table.TextAlign.right);

        void add_row(ubyte ep, ushort cluster)
        {
            t.add_row();
            t.cell(tconcat(ep));
            t.cell(tformat("{0,04x}", cluster));
        }

        foreach (ref NodeMap.Endpoint ep; n.endpoints.values)
        {
            put("  endpoint {1}: profile {0}, device {2,04x} version {3}", ep.profile_id.profile_name, ep.endpoint, ep.device_id, ep.device_version);
            foreach (i, id; ep.out_clusters[])
                put(i ? " {1,04x}" : ", client of {1,04x}", null, id);
            session.write_line();

            foreach (ref NodeMap.Cluster c; ep.clusters.values)
            {
                if (c.attributes.length == 0)
                {
                    add_row(ep.endpoint, c.cluster_id);
                    t.cell_span(c.initialised & 0x01 ? "none listed" : "not scanned");
                    continue;
                }
                foreach (ref NodeMap.Attribute a; c.attributes.values)
                {
                    char[3] access = "---";
                    foreach (i, flag; "rwp")
                        if (a.access & (1 << i))
                            access[i] = flag;

                    add_row(ep.endpoint, c.cluster_id);
                    t.cell(a.manufacturer ? tformat("{0,04x}", a.manufacturer) : "-");
                    t.cell(tformat("{0,04x}", a.attribute_id));
                    t.cell(tformat("{0,02x}", ubyte(a.data_type)));
                    t.cell(a.access == ZCLAccess.unknown ? "?" : access[]);
                    if (a.data_type == ZCLDataType.security_key)
                        t.cell("(hidden)");
                    else
                        t.cell(a.value);
                    t.cell(a.last_updated != SysTime() ? tconcat((now - a.last_updated).as!"seconds", "s") : "-");
                }
            }
        }

        session.write_line();
        return t.num_rows ? print_table(session, t) : null;
    }

    // /protocol/zigbee/read command
    CommandState zcl_read(Session session, ZigbeeEndpoint source, ref const(Variant) node, ubyte endpoint, ushort cluster, const(ushort)[] attributes)
    {
        NodeMap* nm = resolve_node(session, node);
        if (!nm)
            return null;

        if (cluster == 0xEF00)
            return tuya_read(session, source, nm, endpoint, attributes);

        auto state = alloc!ZCLReadState(session, source, nm.id, endpoint, cluster, attributes);
        state.send_requests();
        return state;
    }

    static CommandState tuya_read(Session session, ZigbeeEndpoint source, NodeMap* nm, ubyte endpoint, const(ushort)[] attributes)
    {
        foreach (dp_id; attributes[])
        {
            if (dp_id >= 256)
            {
                session.write_line("Invalid Tuya DP id (must be 0-255)");
                return null;
            }
        }

        // tuya_data_query requests a device to report *ALL DPs*
        ubyte[2] buffer = void;
        buffer[0..2] = tuya_seq.nativeToBigEndian;
        ++tuya_seq;
        tuya_seq += tuya_seq == 0;

        source.send_zcl_message(nm.id, endpoint, source.profile_id, 0xEF00, ZCLCommand.tuya_data_query, 0, buffer[], PCP.be);

        return alloc!TuyaReadState(session, nm, attributes);
    }

    // /protocol/zigbee/write command
    ZCLWriteState zcl_write(Session session, ZigbeeEndpoint source, ref const(Variant) node, ubyte endpoint, ushort cluster, ushort attribute, ref const(Variant) value, Nullable!ZCLDataType type)
    {
        NodeMap* nm = resolve_node(session, node);
        if (!nm)
            return null;

        if (cluster == 0xEF00)
            return tuya_write(session, source, nm, endpoint, attribute, value);

        ZCLDataType data_type = ZCLDataType.no_data;
        if (type)
            data_type = type.value;
        else
        {
            NodeMap.Endpoint* ep = endpoint in nm.endpoints;
            if (ep)
            {
                NodeMap.Cluster* cl = cluster in ep.clusters;
                if (cl)
                {
                    NodeMap.Attribute* attr = attribute in cl.attributes;
                    if (attr && attr.data_type != ZCLDataType.no_data)
                        data_type = attr.data_type;
                }
            }
        }

        auto state = alloc!ZCLWriteState(session, source, nm, endpoint, cluster, attribute, value, data_type);
        if (data_type != ZCLDataType.no_data)
            state.send_write();
        else
            state.send_type_discovery();
        return state;
    }

    static ZCLWriteState tuya_write(Session session, ZigbeeEndpoint source, NodeMap* nm, ubyte endpoint, ushort attribute, ref const(Variant) value)
    {
        if (attribute >= 256)
        {
            session.write_line("Invalid Tuya DP id (must be 0-255)");
            return null;
        }

        // encode Tuya DP frame: [seq_hi, seq_lo, dp_id, dp_type, len_hi, len_lo, data...]
        ubyte[256] buffer = void;
        buffer[0..2] = tuya_seq.nativeToBigEndian;
        ++tuya_seq;
        tuya_seq += tuya_seq == 0;

        buffer[2] = cast(ubyte)attribute;

        ubyte dp_type;
        ptrdiff_t data_len;

        if (value.isBool)
        {
            dp_type = 1; // bool
            buffer[6] = value.as!bool ? 1 : 0;
            data_len = 1;
        }
        else if (value.isNumber)
        {
            dp_type = 2; // value (uint32 big-endian)
            buffer[6..10] = (value.as!uint).nativeToBigEndian;
            data_len = 4;
        }
        else if (value.isString)
        {
            dp_type = 3; // string
            const(char)[] str = value.asString[];
            if (str.length > 245) // 256 - 11 bytes overhead
            {
                session.write_line("String value too long for Tuya DP");
                return null;
            }
            buffer[6 .. 6 + str.length] = cast(const(ubyte)[])str[];
            data_len = str.length;
        }
        else
        {
            session.write_line("Unsupported value type for Tuya DP");
            return null;
        }

        buffer[3] = dp_type;
        buffer[4..6] = (cast(ushort)data_len).nativeToBigEndian;

        source.send_zcl_message(nm.id, endpoint, source.profile_id, 0xEF00, ZCLCommand.tuya_data_request, 0, buffer[0 .. 6 + data_len], PCP.vo);
        session.writef("Sent Tuya DP {0} = {1}\n", attribute, value);
        return null;
    }

    NodeMap* resolve_node(Session session, ref const Variant node_arg, bool online = true)
    {
        EUI64 eui;
        ulong addr;
        size_t taken;
        const(char)[] node_str;
        NodeMap* found;

        NodeMap* ambiguous()
        {
            session.write_line("More than one node matches; use its EUI64");
            return null;
        }

        if (node_arg.isNumber)
        {
            addr = node_arg.as!ulong;
            goto from_nwk;
        }
        if (node_arg.isUser!EUI64)
        {
            eui = node_arg.as!EUI64;
            goto from_eui;
        }
        if (!node_arg.isString || node_arg.empty)
        {
            session.write_line("Invalid node argument");
            return null;
        }

        node_str = node_arg.asString;
        foreach (ref kvp; nodes_by_eui)
        {
            if (kvp.value.name[] != node_str[])
                continue;
            if (found)
                return ambiguous();
            found = &kvp.value();
            if (online)
                break;
        }
        if (found)
        {
            if (online && !found.available)
            {
                session.write_line("Node '", node_str, "' is not available (not joined)");
                return null;
            }
            return found;
        }

        if (eui.fromString(node_str) == EUI64.StringLen)
        {
        from_eui:
            NodeMap* n = find_node(eui);
            if (!n)
            {
                session.write_line("EUI64 ", eui, " not found in node registry");
                return null;
            }
            if (online && !n.available)
            {
                session.write_line("Node ", eui, " is not available (not joined)");
                return null;
            }
            return n;
        }

        addr = parse_uint_with_base(node_str, &taken);
        if (!online && taken != node_str.length && node_str.length == 4)
            addr = parse_uint(node_str, &taken, 16);
        if (taken == node_str.length)
        {
        from_nwk:
            if (addr >= 0xFFF8)
            {
                session.writef("Invalid nwk address: {0,04x}\n", addr);
                return null;
            }
            ushort nwk = cast(ushort)addr;

            // TODO: a better lookup is possible!
            foreach (ref kvp; nodes_by_eui)
            {
                if (kvp.value.id != nwk)
                    continue;
                if (found)
                    return ambiguous();
                found = &kvp.value();
                if (online)
                    break;
            }
            if (found)
                return found;
            session.writef("No registered node with nwk address {0,04x}\n", nwk);
            return null;
        }

        session.write_line("Cannot resolve node: '", node_str, "'");
        return null;
    }
}


private:

__gshared ushort tuya_seq = 0x8000; // shared between tuya_read and tuya_write, offset from controller's counter

version (zigbee_ezsp)
{
    final class EnergyScanState : CommandState
    {
    nothrow @nogc:

        ~this() {}

        CommandCompletionState state = CommandCompletionState.in_progress;

        EZSPClient client;
        bool finished = false;

        MonoTime start_time;

        this(Session session, EZSPClient client)
        {
            super(session, null);
            this.client = client;
            start_time = getTime();
        }

        override CommandCompletionState update()
        {
            if (state == CommandCompletionState.cancel_requested)
            {
                client.send_command!EZSP_StopScan(&stop_scan);
                state = CommandCompletionState.cancel_pending;
            }
            else if (getTime() - start_time > 5.seconds)
            {
                session.write_line("Zigbee scan timed out");
                state = CommandCompletionState.timeout;
            }

            return state;
        }

        override void request_cancel()
        {
            if (state == CommandCompletionState.in_progress)
                state = CommandCompletionState.cancel_requested;
        }

        void start_scan(sl_status state)
        {
            if (state != sl_status.OK)
            {
                session.write_line("Zigbee scan failed: ", state);
                this.state = CommandCompletionState.error;
            }
            else
                session.write_line("Zigbee scan started");
        }

        void stop_scan(EmberStatus status)
        {
            // the scan is stopped...
            assert(false, "TODO: test this!");

            // flag as finished, but maybe we should flag an error state to emit a message or something?
            state = CommandCompletionState.cancelled;
        }

        void message_handler(ubyte sequence, ushort command, const(ubyte)[] message) nothrow @nogc
        {
            switch (command)
            {
                case EZSP_EnergyScanResultHandler.Command:
                    EZSP_EnergyScanResultHandler.Response r;
                    if (message.ezsp_deserialise(r) == 0)
                        return;
                    session.writef("Energy scan: channel {0} = {1}dBm\n", r.channel, r.maxRssiValue);
                    break;
                case EZSP_NetworkFoundHandler.Command:
                    EZSP_NetworkFoundHandler.Response r;
                    if (message.ezsp_deserialise(r) == 0)
                        return;
                    session.writef("Network found: channel={0} PAN-ID={1,04x} ({2, 0}) {'ALLOW-JOIN', ?3} - lqi: {4}({5}dBm)\n", r.networkFound.channel, r.networkFound.panId, cast(void[])r.networkFound.extendedPanId[], r.networkFound.allowingJoin, r.lastHopLqi, r.lastHopRssi);
                    break;
                case EZSP_ScanCompleteHandler.Command:
                    EZSP_ScanCompleteHandler.Response r;
                    if (message.ezsp_deserialise(r) == 0)
                        return;
                    if (r.status == EmberStatus.SUCCESS)
                    {
                        session.write_line("Zigbee scan complete");
                        state = CommandCompletionState.finished;
                    }
                    else
                    {
                        session.write_line("Zigbee scan failed at channel: ", r.channel);
                        state = CommandCompletionState.error;
                    }
                    break;
                default:
                    session.writef("Zigbee message: {0} 0x{1,04x} - {2}", sequence, command, cast(void[])message);
                    break;
            }
        }
    }
}

final class ZCLReadState : CommandState
{
nothrow @nogc:

    ~this() {}

    CommandCompletionState state = CommandCompletionState.in_progress;
    MonoTime start_time;
    ubyte pending;
    ubyte retries = 3;
    bool had_error;

    ZigbeeEndpoint source;
    ushort dst;
    ubyte endpoint_id;
    ushort cluster_id;
    Array!ushort requested;
    Array!ushort remaining;
    Array!int handles;
    Array!Variant results;

    this(Session session, ZigbeeEndpoint source, ushort dst, ubyte endpoint_id, ushort cluster_id, const(ushort)[] attrs)
    {
        super(session, null);
        this.source = source;
        this.dst = dst;
        this.endpoint_id = endpoint_id;
        this.cluster_id = cluster_id;
        this.requested = attrs[];
        this.remaining = attrs[];
        this.results.resize(attrs.length);
        this.start_time = getTime();
    }

    void send_requests()
    {
        handles.clear();
        enum max_attrs_per_request = 20;
        ubyte[max_attrs_per_request * 2] req_buffer = void;

        size_t i = 0;
        while (i < remaining.length)
        {
            size_t chunk = remaining.length - i;
            if (chunk > max_attrs_per_request)
                chunk = max_attrs_per_request;

            for (size_t j = 0; j < chunk; ++j)
                req_buffer[j*2 .. j*2+2][0..2] = remaining[i+j].nativeToLittleEndian;

            int handle = source.send_zcl_message(dst, endpoint_id, source.profile_id, cluster_id, ZCLCommand.read_attributes, 0, req_buffer[0 .. chunk*2], PCP.be, &response_handler, null);
            if (handle > 0)
            {
                handles.pushBack(handle);
                ++pending;
            }
            i += chunk;
        }

        if (pending == 0)
        {
            session.write_line("ZCL read could not be submitted");
            state = CommandCompletionState.error;
        }
    }

    override CommandCompletionState update()
    {
        if (state == CommandCompletionState.cancel_requested)
        {
            state = CommandCompletionState.cancelled;
            abort_pending();
        }
        else if (getTime() - start_time > 10.seconds)
        {
            state = CommandCompletionState.timeout;
            abort_pending();
            session.write_line("ZCL read timed out");
        }
        return state;
    }

    override void request_cancel()
    {
        if (state == CommandCompletionState.in_progress)
            state = CommandCompletionState.cancel_requested;
    }

    void abort_pending()
    {
        foreach (handle; handles[])
            source.abort_zcl_request(handle);
        handles.clear();
    }

    void response_handler(ZigbeeResult result, const ZCLHeader* hdr, const(ubyte)[] message, void*) nothrow @nogc
    {
        if (state >= CommandCompletionState.cancel_requested)
            return;

        if (result != ZigbeeResult.success)
        {
            session.write_line("ZCL read failed: ", result);
            had_error = true;
            return finish();
        }

        if (hdr.command == ZCLCommand.default_response)
        {
            if (message.length >= 2)
                session.writef("ZCL default response: command=0x{0,02x} status={1}\n", message[0], cast(ZCLStatus)message[1]);
            else
                session.write_line("ZCL default response (malformed)");
            had_error = true;
            return finish();
        }

        // Parse read_attributes_response:
        // for each attribute: [u16 attr_id, u8 status, (u8 data_type, value...)]
        const(ubyte)[] msg = message;
        while (msg.length >= 3)
        {
            ushort attr_id = msg[0..2].littleEndianToNative!ushort;
            ubyte status = msg[2];
            msg = msg[3..$];

            // Mark this attribute as received
            foreach (idx, ref r; remaining[])
            {
                if (r == attr_id)
                {
                    remaining.remove(idx);
                    break;
                }
            }

            if (status != ZCLStatus.success)
            {
                session.writef("  attr {0,04x}: error {1}\n", attr_id, cast(ZCLStatus)status);
                continue;
            }

            if (msg.length < 1)
                break;
            ZCLDataType dtype = cast(ZCLDataType)msg[0];
            msg = msg[1..$];

            Variant val;
            ptrdiff_t taken = get_zcl_value(dtype, msg, val);
            if (taken < 0)
            {
                session.writef("  attr {0,04x}: [{1}] (decode error)\n", attr_id, dtype);
                break;
            }
            msg = msg[taken..$];
            session.writef("  attr {0,04x}: [{1}] = {2}\n", attr_id, dtype, val);

            foreach (ri, id; requested[])
            {
                if (id == attr_id)
                {
                    results.ptr[ri] = val;
                    break;
                }
            }
        }

        finish();
    }

    void finish()
    {
        if (--pending > 0)
            return;

        handles.clear();

        if (state >= CommandCompletionState.cancel_requested)
            return;

        if (remaining.length > 0 && retries > 0)
        {
            --retries;
            send_requests();
            return;
        }

        if (remaining.length > 0)
        {
            session.writef("{0} attribute(s) not returned by device\n", remaining.length);
            had_error = true;
        }

        if (requested.length == 1)
            result = results[0];
        else
            result = Variant(results.move);

        state = had_error ? CommandCompletionState.error : CommandCompletionState.finished;
    }
}


final class TuyaReadState : CommandState
{
nothrow @nogc:

    ~this() {}

    CommandCompletionState state = CommandCompletionState.in_progress;
    MonoTime start_time;

    NodeMap* nm;
    Array!ushort requested;
    Array!Variant results;

    this(Session session, NodeMap* nm, const(ushort)[] attrs)
    {
        super(session, null);
        this.nm = nm;
        this.requested = attrs[];
        this.results.resize(attrs.length);
        this.start_time = getTime();
    }

    override CommandCompletionState update()
    {
        if (state == CommandCompletionState.cancel_requested)
        {
            state = CommandCompletionState.cancelled;
            return state;
        }

        // Check if all requested DPs have arrived in the cache
        bool all_received = true;
        foreach (i, dp_id; requested[])
        {
            Variant* val = cast(ubyte)dp_id in nm.tuya_datapoints;
            if (val)
                results.ptr[i] = *val;
            else
                all_received = false;
        }

        if (all_received)
            return finish(false);

        if (getTime() - start_time > 10.seconds)
        {
            session.write_line("Tuya read timed out");
            return finish(true);
        }

        return state;
    }

    override void request_cancel()
    {
        if (state == CommandCompletionState.in_progress)
            state = CommandCompletionState.cancel_requested;
    }

private:
    CommandCompletionState finish(bool had_timeout)
    {
        foreach (i, dp_id; requested[])
        {
            if (!results[i].isNull)
                session.writef("  dp {0}: {1}\n", dp_id, results[i]);
            else
                session.writef("  dp {0}: (no response)\n", dp_id);
        }

        if (requested.length == 1)
            result = results[0];
        else
            result = Variant(results.move);

        state = had_timeout ? CommandCompletionState.timeout : CommandCompletionState.finished;
        return state;
    }
}


final class ZCLWriteState : CommandState
{
nothrow @nogc:

    ~this() {}

    CommandCompletionState state = CommandCompletionState.in_progress;
    MonoTime start_time;

    ZigbeeEndpoint source;
    NodeMap* node;
    ubyte endpoint_id;
    ushort cluster_id;
    ushort attribute_id;
    Variant write_value;
    ZCLDataType data_type;
    int pending_handle = -1;

    this(Session session, ZigbeeEndpoint source, NodeMap* node, ubyte endpoint_id, ushort cluster_id, ushort attribute_id, ref const Variant write_value, ZCLDataType data_type)
    {
        super(session, null);
        this.source = source;
        this.node = node;
        this.endpoint_id = endpoint_id;
        this.cluster_id = cluster_id;
        this.attribute_id = attribute_id;
        this.write_value = write_value;
        this.data_type = data_type;
        this.start_time = getTime();
    }

    override CommandCompletionState update()
    {
        if (state == CommandCompletionState.cancel_requested)
        {
            state = CommandCompletionState.cancelled;
            abort_pending();
        }
        else if (getTime() - start_time > 10.seconds)
        {
            state = CommandCompletionState.timeout;
            abort_pending();
            session.write_line("ZCL write timed out");
        }
        return state;
    }

    override void request_cancel()
    {
        if (state == CommandCompletionState.in_progress)
            state = CommandCompletionState.cancel_requested;
    }

    void abort_pending()
    {
        if (pending_handle > 0)
        {
            source.abort_zcl_request(pending_handle);
            pending_handle = -1;
        }
    }

    void send_type_discovery()
    {
        ubyte[2] read_buf = void;
        read_buf[0..2] = attribute_id.nativeToLittleEndian;
        int handle = source.send_zcl_message(node.id, endpoint_id, source.profile_id, cluster_id, ZCLCommand.read_attributes, 0, read_buf[], PCP.be, &read_response_handler, null);
        if (handle < 0)
        {
            session.write_line("ZCL read (type discovery) could not be submitted");
            state = CommandCompletionState.error;
            return;
        }
        pending_handle = handle;
    }

    void send_write()
    {
        // Build write_attributes payload: [u16 attr_id, u8 data_type, value...]
        ubyte[128] write_buffer = void;
        write_buffer[0..2] = attribute_id.nativeToLittleEndian;
        write_buffer[2] = cast(ubyte)data_type;

        ptrdiff_t val_len = set_zcl_value(data_type, write_value, write_buffer[3 .. $]);
        if (val_len < 0)
        {
            session.write_line("Failed to encode value for type ", data_type);
            state = CommandCompletionState.error;
            return;
        }

        int handle = source.send_zcl_message(node.id, endpoint_id, source.profile_id, cluster_id, ZCLCommand.write_attributes, 0, write_buffer[0 .. 3 + val_len], PCP.vo, &write_response_handler, null);
        if (handle < 0)
        {
            session.write_line("ZCL write could not be submitted");
            state = CommandCompletionState.error;
            return;
        }
        pending_handle = handle;
    }

    void read_response_handler(ZigbeeResult result, const ZCLHeader* hdr, const(ubyte)[] message, void*)
    {
        pending_handle = -1;

        if (state >= CommandCompletionState.cancel_requested)
            return;

        if (result != ZigbeeResult.success)
        {
            session.write_line("ZCL read (type discovery) failed: ", result);
            state = CommandCompletionState.error;
            return;
        }

        if (hdr.command == ZCLCommand.default_response)
        {
            if (message.length >= 2)
                session.writef("ZCL read (type discovery) default response: status={0}\n", cast(ZCLStatus)message[1]);
            else
                session.write_line("ZCL read (type discovery) default response (malformed)");
            state = CommandCompletionState.error;
            return;
        }

        // Parse read_attributes_response: [u16 attr_id, u8 status, u8 data_type, value...]
        if (message.length < 4)
        {
            session.write_line("ZCL read response too short for type discovery");
            state = CommandCompletionState.error;
            return;
        }

        ushort resp_attr_id = message[0..2].littleEndianToNative!ushort;
        ubyte status = message[2];

        if (status != ZCLStatus.success)
        {
            session.writef("Cannot read attribute {0,04x} to discover type: {1}\n",
                resp_attr_id, cast(ZCLStatus)status);
            state = CommandCompletionState.error;
            return;
        }

        data_type = cast(ZCLDataType)message[3];

        // Cache the discovered type and value in the NodeMap
        ref NodeMap.Attribute attr = node.get_attribute(endpoint_id, cluster_id, attribute_id);
        Variant val;
        ptrdiff_t taken = get_zcl_value(data_type, message[4 .. $], val);
        if (taken >= 0)
        {
            attr.data_type = data_type;
            attr.value = val;
            attr.last_updated = getSysTime();
        }

        session.writef("Discovered type for {0,04x}: {1}\n", attribute_id, data_type);
        send_write();
    }

    void write_response_handler(ZigbeeResult result, const ZCLHeader* hdr, const(ubyte)[] message, void*)
    {
        pending_handle = -1;

        if (state >= CommandCompletionState.cancel_requested)
            return;

        if (result != ZigbeeResult.success)
        {
            session.write_line("ZCL write failed: ", result);
            state = CommandCompletionState.error;
            return;
        }

        if (hdr.command == ZCLCommand.default_response)
        {
            if (message.length >= 2)
                session.writef("ZCL default response: command=0x{0,02x} status={1}\n",
                    message[0], cast(ZCLStatus)message[1]);
            else
                session.write_line("ZCL default response (malformed)");
            state = CommandCompletionState.error;
            return;
        }

        // write_attributes_response: [0x00] on full success, or [status, u16 attr_id]... per failure
        if (message.length >= 1 && message[0] == ZCLStatus.success)
        {
            session.writef("Attribute {0,04x} written successfully\n", attribute_id);
            state = CommandCompletionState.finished;
            return;
        }

        const(ubyte)[] msg = message;
        while (msg.length >= 3)
        {
            ubyte err_status = msg[0];
            ushort err_attr_id = msg[1..3].littleEndianToNative!ushort;
            msg = msg[3 .. $];
            session.writef("Attribute {0,04x}: write error {1}\n", err_attr_id, cast(ZCLStatus)err_status);
        }
        state = CommandCompletionState.error;
    }
}


Nullable!T parse_arg(T)(ref const Variant v) nothrow @nogc
{
    if (v.isNumber)
        return Nullable!T(cast(T)v.as!uint);
    if (v.isString)
    {
        size_t taken;
        ulong val = parse_uint_with_base(v.asString, &taken);
        if (taken == v.asString.length)
            return Nullable!T(cast(T)val);
    }
    return Nullable!T();
}


unittest
{
    import urt.string : contains;
    import manager.console.console : Console;
    import manager.console.session : StringSession;

    Console* console = alloc!Console(null, StringLit!"test.zigbee-describe");
    StringSession session = console.createSession!StringSession();
    scope(exit)
    {
        console.destroy_session(session);
        Collection!Session().update_all();
    }

    ZigbeeProtocolModule zigbee;
    EUI64 eui = EUI64(0x54, 0xef, 0x44, 0x10, 0x00, 0x12, 0x34, 0x56);
    NodeMap* node = zigbee.add_node(eui, null);
    node.initialised = 0x0D;
    node.interview_failed = "discover_attributes failed";
    node.interview_result = ZigbeeResult.timeout;
    ref NodeMap.Attribute on_off = node.get_attribute(2, 0x0006, 0);
    on_off.data_type = ZCLDataType.boolean;
    on_off.access = ZCLAccess.read_report;
    on_off.value = Variant(true);
    ubyte[16] secret = [ 0xD5, 0x3C, 0xA7, 0x19, 0xE4, 0x5B, 0x82, 0xF6, 0x3D, 0x91, 0xC8, 0x2E, 0x74, 0xB9, 0x16, 0xAF ];
    ref NodeMap.Attribute key = node.get_attribute(2, 0x0006, 1);
    key.data_type = ZCLDataType.security_key;
    key.value = Variant(cast(const(void)[])secret[]);
    node.get_cluster(2, 0xFC01).get_attribute(7, 0x1490).data_type = ZCLDataType.uint16;
    node.get_cluster(2, 0x0012);
    node.initialised = 0x0D;

    console.register_command!(ZigbeeProtocolModule.describe)("/protocol/zigbee", &zigbee);
    MutableString!0 run(const(char)[] command)
    {
        Variant result;
        CommandState state = console.execute(session, command, result);
        while (state && state.update() == CommandCompletionState.in_progress) {}
        if (state)
            free(state);
        return session.takeOutput();
    }

    // a node that is offline, part way through its interview
    MutableString!0 text = run("/protocol/zigbee/describe 54:ef:44:10:00:12:34:56");
    assert(text[].contains("interview: offline, stages nec"));
    assert(text[].contains("last failure: discover_attributes failed: timeout"));
    assert(text[].contains("10    r-p     true"));
    assert(text[].contains("1490  0007"));
    assert(text[].contains("not scanned"));
    const prefix = tconcat(key.value)[0 .. 8];
    assert(text[].contains("(hidden)") && !text[].contains(prefix));
    key.data_type = ZCLDataType.octet_string;
    auto visible = run("/protocol/zigbee/describe 54:ef:44:10:00:12:34:56");
    assert(visible[].contains(prefix));

    // an address is unique only on its own network, and nothing makes a name unique
    NodeMap* a = zigbee.attach_node(EUI64(2, 1, 2, 3, 4, 5, 6, 13), 0x1111, 0x1234);
    NodeMap* b = zigbee.attach_node(EUI64(2, 1, 2, 3, 4, 5, 6, 14), 0x2222, 0x1234);
    zigbee.attach_node(EUI64(2, 1, 2, 3, 4, 5, 6, 15), 0x2222, 0x2345);
    a.name = StringLit!"hall";
    assert(run("/protocol/zigbee/describe hall")[].contains("on pan 1111"));
    b.name = StringLit!"hall";
    assert(run("/protocol/zigbee/describe hall")[].contains("More than one node"));
    assert(run("/protocol/zigbee/describe 0x1234")[].contains("More than one node"));
    assert(run("/protocol/zigbee/describe 0x2345")[].contains("address: 0x2345 on pan 2222"));
    zigbee.attach_node(EUI64(2, 1, 2, 3, 4, 5, 6, 16), 0x2222, 0x5C82);
    assert(run("/protocol/zigbee/describe 5c82")[].contains("address: 0x5c82 on pan 2222"));
    assert(run("/protocol/zigbee/describe 23682")[].contains("address: 0x5c82 on pan 2222"));
    zigbee.find_node(EUI64(2, 1, 2, 3, 4, 5, 6, 13)).name = StringLit!"5c82";
    assert(run("/protocol/zigbee/describe 5c82")[].contains("on pan 1111"));
}
