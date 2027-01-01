module router.firewall;

version (firewall):

import urt.array;
import urt.mem.temp : talloc_array;
import urt.meta : AliasSeq;
import urt.string;
import urt.string.format : tconcat;

import manager : g_app;
import manager.collection;
import manager.console;
import manager.plugin;

import router.iface;

nothrow @nogc:


enum FirewallChain : ubyte
{
    forward,
    input,
    output,
    prerouting,
    postrouting,
}

enum FirewallAction : ubyte
{
    accept,
    drop,
    count,
}

enum FirewallVerdict : ubyte
{
    accept,
    drop,
}

enum MatchField : ubyte
{
    ether_type,
    modbus_function,
    _count
}

alias FieldReader = uint function(const(Packet)*) nothrow @nogc;

struct FrameContext
{
    const(Packet)* packet;
    const(BaseInterface) in_port;
    const(BaseInterface) out_port;
}

struct FirewallPlace
{
private:
    Chain[FirewallChain.max + 1] chains;
    const(void)* owner;
}

void register_match_field(MatchField field, PacketType type, FieldReader reader)
{
    assert(field < MatchField._count && type < PacketType.count, "No such match field or frame type");
    _match_fields[field] = MatchFieldInfo(reader, type);
    invalidate();
}

FirewallPlace* firewall_place(const(BaseInterface) bridge)
{
    if (_dirty)
        rebuild();
    const(void)* owner = cast(const(void)*)bridge;
    foreach (ref place; _places[])
    {
        if (place.owner is owner)
            return &place;
    }
    return null;
}

FirewallVerdict run(FirewallPlace* place, FirewallChain chain, ref const FrameContext ctx)
{
    if (!place)
        return FirewallVerdict.accept;
    ref table = place.chains[chain];
    if (!table.rules.length)
        return table.policy;

    const(Packet)* packet = ctx.packet;
    // frames of unknown type take the bit past the last type, which only rules for every type have
    uint type = type_bit(packet.type < PacketType.count ? packet.type : PacketType.count);
    ushort vid = packet.vid;
    const(void)* in_port = cast(const(void)*)ctx.in_port;
    const(void)* out_port = cast(const(void)*)ctx.out_port;
    ulong src, dst;

    foreach (ref r; table.rules)
    {
        if (!(r.type_mask & type))
            continue;
        if (r.in_port && r.in_port !is in_port)
            continue;
        if (r.out_port && r.out_port !is out_port)
            continue;
        if (r.vlan && r.vlan != vid)
            continue;
        if (r.src || r.src_list.length)
        {
            if (!src)
                src = get_network_src_address(packet) & ~network_address_vid_mask;
            if ((r.src && r.src != src) || (r.src_list.length && !list_contains(r.src_list, src)))
                continue;
        }
        if (r.dst || r.dst_list.length)
        {
            if (!dst)
                dst = get_network_dst_address(packet) & ~network_address_vid_mask;
            if ((r.dst && r.dst != dst) || (r.dst_list.length && !list_contains(r.dst_list, dst)))
                continue;
        }
        ubyte t = 0;
        while (t < r.term_count && r.terms[t].read(packet) == r.terms[t].value)
            ++t;
        if (t < r.term_count)
            continue;

        ++r.rule._packets;
        r.rule._bytes += packet.data.length;
        if (r.action != FirewallAction.count)
            return r.action == FirewallAction.drop ? FirewallVerdict.drop : FirewallVerdict.accept;
    }
    return table.policy;
}

final class FirewallRule : BaseObject
{
    alias Properties = AliasSeq!(Prop!("bridge", bridge),
                                 Prop!("chain", chain, null, null, Default!"forward"),
                                 Prop!("order", order, null, null, Default!100),
                                 Prop!("action", action, null, null, Default!"accept"),
                                 Prop!("fallback", fallback),
                                 Prop!("in-port", in_port),
                                 Prop!("out-port", out_port),
                                 Prop!("vlan", vlan),
                                 Prop!("frame-type", frame_type, null, null, Default!"unknown"),
                                 Prop!("src", src),
                                 Prop!("dst", dst),
                                 Prop!("src-list", src_list),
                                 Prop!("dst-list", dst_list),
                                 Prop!("ether-type", ether_type),
                                 Prop!("modbus-function", modbus_function),
                                 Prop!("packets", packets, "traffic", "d"),
                                 Prop!("bytes", bytes, "traffic", "d"));
nothrow @nogc:

    ~this()
    {
        invalidate();
    }

    enum type_name = "firewall-rule";
    enum path = "/firewall/rule";
    enum collection_id = CollectionType.firewall_rule;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!FirewallRule, id, flags);
        invalidate();
    }

    override bool disabled() const pure
        => super.disabled;

    override void disabled(bool value)
    {
        super.disabled(value);
        invalidate();
    }

    override void destroy()
    {
        super.destroy();
        invalidate();
    }

    final const(char)[] bridge() const pure
        => _bridge.name[];

    final void bridge(const(char)[] value)
    {
        _bridge = ObjectRef!BaseInterface(value);
        mark_set!(typeof(this), "bridge")();
        invalidate();
    }

    final FirewallChain chain() const pure
        => _chain;

    final const(char)[] chain(FirewallChain value)
        => change!"chain"(_chain, value);

    final ushort order() const pure
        => _order;

    final void order(ushort value)
    {
        _order = value;
        mark_set!(typeof(this), "order")();
        invalidate();
    }

    final FirewallAction action() const pure
        => _action;

    final bool fallback() const pure
        => _fallback;

    final const(char)[] fallback(bool value)
        => change!"fallback"(_fallback, value);

    final const(char)[] action(FirewallAction value)
        => change!"action"(_action, value);

    final const(char)[] in_port() const pure
        => _in_port.name[];

    final const(char)[] in_port(const(char)[] value)
        => refer!"in-port"(_in_port, value, conflict(value.length != 0));

    final const(char)[] out_port() const pure
        => _out_port.name[];

    final const(char)[] out_port(const(char)[] value)
        => refer!"out-port"(_out_port, value, conflict(false, value.length != 0));

    final ushort vlan() const pure
        => _vlan;

    final const(char)[] vlan(ushort value)
        => value > 4094 ? "invalid vlan id" : change!"vlan"(_vlan, value);

    final PacketType frame_type() const pure
        => _frame_type;

    final const(char)[] frame_type(PacketType value)
    {
        if (value >= PacketType.count && value != PacketType.unknown)
            return "invalid frame type";
        return change!"frame-type"(_frame_type, value);
    }

    final MACAddress src() const pure
        => _src;

    final const(char)[] src(MACAddress value)
        => change!"src"(_src, value);

    final MACAddress dst() const pure
        => _dst;

    final const(char)[] dst(MACAddress value)
        => change!"dst"(_dst, value);

    final const(char)[] src_list() const pure
        => _src_list.name[];

    final const(char)[] src_list(const(char)[] value)
        => refer!"src-list"(_src_list, value, conflict(false, false, value.length != 0));

    final const(char)[] dst_list() const pure
        => _dst_list.name[];

    final const(char)[] dst_list(const(char)[] value)
        => refer!"dst-list"(_dst_list, value, conflict(false, false, value.length != 0));

    final ushort ether_type() const pure
        => cast(ushort)_fields[MatchField.ether_type];

    final const(char)[] ether_type(ushort value)
        => change_field!"ether-type"(MatchField.ether_type, value);

    final ubyte modbus_function() const pure
        => cast(ubyte)_fields[MatchField.modbus_function];

    final const(char)[] modbus_function(ubyte value)
        => value > 127 ? "invalid function code" : change_field!"modbus-function"(MatchField.modbus_function, value);

    final ulong packets() const pure
        => _packets;

    final ulong bytes() const pure
        => _bytes;

private:
    ObjectRef!BaseInterface _bridge;
    ObjectRef!BaseInterface _in_port;
    ObjectRef!BaseInterface _out_port;
    ObjectRef!FirewallList _src_list;
    ObjectRef!FirewallList _dst_list;
    ulong _packets;
    ulong _bytes;
    uint[MatchField._count] _fields;
    MACAddress _src;
    MACAddress _dst;
    PacketType _frame_type = PacketType.unknown;
    ushort _order = 100;
    bool _fallback;
    ushort _vlan;
    FirewallChain _chain;
    FirewallAction _action;

    // zero clears the field
    const(char)[] change_field(string property)(MatchField field, uint value)
    {
        if (value && !_match_fields[field].read)
            return "match field is not available in this build";
        return change!property(_fields[field], value);
    }

    const(char)[] change(string property, T)(ref T member, T value)
    {
        T previous = member;
        member = value;
        if (auto error = conflict())
        {
            member = previous;
            return error;
        }
        mark_set!(typeof(this), property)();
        invalidate();
        return null;
    }

    // a reference keeps a place in its collection for good, even for a name that is then refused
    const(char)[] refer(string property, T)(ref ObjectRef!T member, const(char)[] name, const(char)[] error)
    {
        if (error)
            return error;
        member = ObjectRef!T(name);
        mark_set!(typeof(this), property)();
        invalidate();
        return null;
    }

    // what is wrong with the rule, given also an in-port, an out-port or a list
    const(char)[] conflict(bool from = false, bool to = false, bool listed = false) const
    {
        from |= _in_port.name.length != 0;
        to |= _out_port.name.length != 0;
        listed |= _src_list.name.length || _dst_list.name.length;
        uint types = type_mask();
        if (_chain == FirewallChain.output && from)
            return "in-port does not apply to the output chain";
        if (_chain == FirewallChain.input && to)
            return "out-port does not apply to the input chain";
        if (!types)
            return "match fields belong to different frame types";
        if (_fallback && (_action == FirewallAction.count || from || to || _vlan || types != uint.max || listed))
            return "a fallback requires accept or drop and no match fields";
        return null;
    }

    // frame types the rule's own fields can all apply to; zero when they contradict each other
    uint type_mask() const
    {
        uint types = uint.max;
        if (_frame_type != PacketType.unknown)
            types &= type_bit(_frame_type);
        if (_src.ul | _dst.ul)
            types &= type_bit(PacketType.ethernet);
        foreach (field, value; _fields)
        {
            if (value)
                types &= type_bit(_match_fields[field].type);
        }
        return types;
    }

    // false while the rule cannot match anything: disabled, invalid, or naming something that does not exist
    bool compile(out CompiledRule c)
    {
        if (disabled)
            return false;

        BaseInterface ingress = _in_port.get;
        BaseInterface egress = _out_port.get;
        FirewallList sources = _src_list.get;
        FirewallList destinations = _dst_list.get;
        if ((!_bridge.get && bridge.length) || (!ingress && in_port.length) || (!egress && out_port.length) ||
            (!sources && src_list.length) || (!destinations && dst_list.length))
            return false;

        uint types = type_mask();
        if (sources)
            types &= sources.type_mask;
        if (destinations)
            types &= destinations.type_mask;
        if (!types)
            return false;

        foreach (field, value; _fields)
        {
            if (!value)
                continue;
            FieldReader reader = _match_fields[field].read;
            if (!reader)
                return false;
            c.terms[c.term_count++] = MatchTerm(reader, value);
        }

        c.rule = this;
        c.in_port = cast(const(void)*)ingress;
        c.out_port = cast(const(void)*)egress;
        if (sources)
            c.src_list = sources._addresses[];
        if (destinations)
            c.dst_list = destinations._addresses[];
        if (_src.ul)
            c.src = network_address(_src);
        if (_dst.ul)
            c.dst = network_address(_dst);
        c.type_mask = types;
        c.vlan = _vlan;
        c.action = _action;
        return true;
    }
}

final class FirewallList : BaseObject
{
    alias Properties = AliasSeq!(Prop!("addresses", addresses));
nothrow @nogc:

    ~this()
    {
        invalidate();
    }

    enum type_name = "firewall-list";
    enum path = "/firewall/list";
    enum collection_id = CollectionType.firewall_list;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!FirewallList, id, flags);
        invalidate();
    }

    override void destroy()
    {
        super.destroy();
        invalidate();
    }

    final const(char)[][] addresses() const
    {
        auto result = talloc_array!(const(char)[])(_addresses.length);
        foreach (i, address; _addresses[])
        {
            if ((address >> 60) == PacketType.modbus)
                result[i] = tconcat("mb:", cast(ubyte)address);
            else
                result[i] = tconcat(MACAddress.from_ul(address));
        }
        return result;
    }

    final const(char)[] addresses(const(char)[][] value)
    {
        auto parsed = talloc_array!ulong(value.length);
        foreach (i, text; value)
        {
            if (text.length > 3 && text[0 .. 3] == "mb:")
            {
                uint number;
                foreach (ch; text[3 .. $])
                {
                    if (ch < '0' || ch > '9')
                        return "invalid Modbus address";
                    number = number * 10 + ch - '0';
                    if (number > 247)
                        return "invalid Modbus address";
                }
                parsed[i] = (ulong(PacketType.modbus) << 60) | number;
            }
            else
            {
                MACAddress mac;
                if (!text.length || mac.fromString(text) != text.length)
                    return "expected a MAC or mb: address";
                parsed[i] = network_address(mac);
            }
        }
        _addresses.clear();
        foreach (address; parsed)
            _addresses ~= address;
        mark_set!(typeof(this), "addresses")();
        invalidate();
        return null;
    }

private:
    Array!ulong _addresses;

    uint type_mask() const
    {
        uint mask;
        foreach (address; _addresses[])
            mask |= type_bit(cast(PacketType)(address >> 60));
        return mask;
    }
}

struct FirewallModule
{
    mixin DeclareStaticModule!"firewall";
    static __gshared FirewallModule module_state;
nothrow @nogc:

    void init()
    {
        g_app.register_enum!FirewallChain();
        g_app.register_enum!FirewallAction();
        g_app.register_enum!PacketType();
        g_app.console.register_collection!FirewallRule();
        g_app.console.register_collection!FirewallList();
        register_match_field(MatchField.ether_type, PacketType.ethernet, &read_ether_type);
        register_object_lifecycle_handler(&object_changed);
    }

    void update()
    {
        if (_dirty)
            rebuild();
        Collection!FirewallRule().update_all();
        Collection!FirewallList().update_all();
    }

    void deinit()
    {
        unregister_object_lifecycle_handler(&object_changed);
    }

private:
    void object_changed(BaseObject obj, ObjectLifecycleEvent event)
    {
        if (dyn_cast!BaseInterface(obj))
            invalidate();
    }
}


version (unittest)
void test_firewall_console()
{
    import urt.variant : Variant;

    auto session = g_app.console.createSession!StringSession();
    scope(exit)
    {
        g_app.console.destroy_session(session);
        Collection!Session().update_all();
    }
    Variant result;
    void execute(const(char)[] text)
    {
        assert(g_app.console.execute(session, text, result) is null);
    }

    execute("/firewall/list/add name=fw-mixed addresses=00:11:22:33:44:55,mb:42");
    auto list = Collection!FirewallList().get("fw-mixed");
    assert(list && list.addresses().length == 2 && list.addresses()[1] == "mb:42");
    list.destroy();
    Collection!FirewallList().update_all();

    enum add = "/firewall/rule/add name=fw-reset";
    execute(add ~ " chain=input order=7 vlan=4 action=drop frame-type=ethernet");
    auto rules = Collection!FirewallRule();
    auto rule = rules.get("fw-reset");
    assert(rule && rule.chain == FirewallChain.input && rule.order == 7);
    execute("/firewall/rule/reset fw-reset chain order action frame-type");
    assert(rule.order == 100);
    assert(rule.chain == FirewallChain.forward);
    assert(rule.action == FirewallAction.accept && rule.frame_type == PacketType.unknown);
    MutableString!0 config;
    rule.export_config(config, FirewallRule.path);
    assert(config[].length && !config[].contains("order=") && !config[].contains("chain="));
    rule.destroy();
    rules.update_all();
    execute(add);
    execute(config[]);
    auto restored = rules.get("fw-reset");
    assert(restored && restored.vlan == 4 && restored.order == 100 && restored.chain == FirewallChain.forward);
    restored.destroy();
    rules.update_all();
}

private:

struct Chain
{
    CompiledRule[] rules;
    FirewallVerdict policy;
    bool has_fallback;
}

struct MatchTerm
{
    FieldReader read;
    uint value;
}

struct MatchFieldInfo
{
    FieldReader read;
    PacketType type;
}

struct CompiledRule
{
    FirewallRule rule;
    const(void)* in_port;
    const(void)* out_port;
    const(ulong)[] src_list;
    const(ulong)[] dst_list;
    ulong src;
    ulong dst;
    MatchTerm[MatchField._count] terms;
    uint type_mask;
    ushort vlan;
    FirewallAction action;
    ubyte term_count;
}

__gshared MatchFieldInfo[MatchField._count] _match_fields;
__gshared Array!CompiledRule _rules;
__gshared Array!FirewallPlace _places;
__gshared bool _dirty;

void invalidate()
{
    _dirty = true;
}

uint type_bit(PacketType type) pure
    => 1u << type;

ulong network_address(MACAddress mac) pure
    => mac.ul | (ulong(PacketType.ethernet) << 60);

uint read_ether_type(const(Packet)* packet)
    => packet.hdr!Ethernet().ether_type;

bool list_contains(const(ulong)[] list, ulong address) pure
{
    foreach (entry; list)
    {
        if (entry == address)
            return true;
    }
    return false;
}

bool name_before(const(char)[] a, const(char)[] b) pure
{
    size_t common = a.length < b.length ? a.length : b.length;
    foreach (i; 0 .. common)
    {
        if (a[i] != b[i])
            return a[i] < b[i];
    }
    return a.length < b.length;
}

bool before(FirewallRule a, FirewallRule b)
{
    const(void)* place = cast(const(void)*)a._bridge.get, other = cast(const(void)*)b._bridge.get;
    if (place !is other)
        return place < other;
    if (a._chain != b._chain)
        return a._chain < b._chain;
    if (a._order != b._order)
        return a._order < b._order;
    return name_before(a.name[], b.name[]);
}

void rebuild()
{
    _dirty = false;
    _places.clear();
    _rules.clear();

    Array!FirewallRule ordered;
    foreach (rule; Collection!FirewallRule().values)
    {
        ordered ~= rule;
        FirewallRule[] sorted = ordered[];
        size_t i = sorted.length - 1;
        for (; i > 0 && before(rule, sorted[i - 1]); --i)
            sorted[i] = sorted[i - 1];
        sorted[i] = rule;
    }

    // chains hold slices of this
    _rules.reserve(ordered.length);
    foreach (rule; ordered[])
    {
        CompiledRule compiled;
        if (!rule.compile(compiled))
            continue;
        const(void)* owner = cast(const(void)*)rule._bridge.get;
        if (!_places.length || _places[$ - 1].owner !is owner)
        {
            _places ~= FirewallPlace();
            _places[$ - 1].owner = owner;
        }
        ref table = _places[$ - 1].chains[rule._chain];
        if (!rule._fallback)
        {
            _rules ~= compiled;
            table.rules = _rules[][$ - table.rules.length - 1 .. $];
        }
        else if (!table.has_fallback)
        {
            table.policy = rule._action == FirewallAction.drop ? FirewallVerdict.drop : FirewallVerdict.accept;
            table.has_fallback = true;
        }
    }
}

unittest
{
    static final class TestPort : BaseInterface
    {
        enum type_name = "firewall-test-port";
    nothrow @nogc:

        ~this() {}
        this(CID id, ObjectFlags flags = ObjectFlags.none)
        {
            super(collection_type_info!TestPort, id, flags);
        }

        override int transmit(Packet* packet, MessageCallback, const(QueuePolicy)*)
        {
            packet_free(packet);
            return 0;
        }
    }

    static FirewallRule add_rule(const(char)[] name, const(char)[] bridge, FirewallChain chain, ushort order, FirewallAction action)
    {
        FirewallRule rule = Collection!FirewallRule().alloc(name);
        rule.bridge(bridge);
        assert(rule.chain(chain) is null);
        rule.order(order);
        rule.action(action);
        Collection!FirewallRule().add(rule);
        return rule;
    }

    static FirewallVerdict verdict(const(BaseInterface) place, FirewallChain chain, const(Packet)* packet, const(BaseInterface) in_port, const(BaseInterface) out_port)
    {
        FrameContext ctx = FrameContext(packet, in_port, out_port);
        return run(firewall_place(place), chain, ctx);
    }

    enum accept = FirewallVerdict.accept;
    enum drop = FirewallVerdict.drop;
    enum forward = FirewallChain.forward;

    register_packet_codec!Ethernet();
    register_match_field(MatchField.ether_type, PacketType.ethernet, &read_ether_type);

    TestPort lan = Collection!TestPort().create("firewall-test-lan");
    TestPort plant = Collection!TestPort().create("firewall-test-plant");
    TestPort port_a = Collection!TestPort().create("firewall-test-a");
    TestPort port_b = Collection!TestPort().create("firewall-test-b");

    MACAddress station = MACAddress(0x02, 0x00, 0x00, 0x00, 0x00, 0x01);
    MACAddress server = MACAddress(0x02, 0x00, 0x00, 0x00, 0x00, 0x02);
    MACAddress stranger = MACAddress(0x02, 0x00, 0x00, 0x00, 0x00, 0x03);

    ubyte[64] payload;
    StackPacket packet;
    ref frame = packet.init!Ethernet(payload[]);
    frame.src = station;
    frame.dst = server;
    frame.ether_type = EtherType.ip4;
    const(Packet)* p = &packet.packet;

    FirewallRule fresh = Collection!FirewallRule().alloc("firewall-test-defaults");
    assert(fresh.chain() == forward && fresh.order() == 100 && fresh.action() == FirewallAction.accept);
    Collection!FirewallRule().add(fresh);
    fresh.destroy();

    assert(firewall_place(null) is null && firewall_place(lan) is null);
    FrameContext unfiltered = FrameContext(p, port_a, port_b);
    assert(run(null, forward, unfiltered) == accept);

    FirewallRule policy = add_rule("firewall-test-policy", lan.name[], forward, 0, FirewallAction.drop);
    assert(policy.fallback(true) is null && policy.vlan(2) !is null);
    assert(verdict(lan, forward, p, port_a, port_b) == drop);
    assert(verdict(lan, FirewallChain.input, null, null, null) == accept);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    FirewallRule allow = add_rule("firewall-test-allow", lan.name[], forward, 10, FirewallAction.accept);
    assert(allow.frame_type(PacketType.ethernet) is null);
    assert(verdict(lan, forward, p, port_a, port_b) == accept);
    FirewallRule wildcard = add_rule("firewall-test-any", lan.name[], forward, 5, FirewallAction.drop);
    assert(verdict(lan, forward, p, port_a, port_b) == drop);
    wildcard.order(15);
    assert(verdict(lan, forward, p, port_a, port_b) == accept);
    packet.packet.type = PacketType.unknown;
    assert(verdict(lan, forward, p, port_a, port_b) == drop && wildcard.packets == 2);
    packet.packet.type = PacketType.ethernet;
    wildcard.destroy();
    assert(allow.frame_type(PacketType.can) is null);
    assert(verdict(lan, forward, p, port_a, port_b) == drop);
    allow.destroy();
    policy.destroy();

    FirewallRule dropper = add_rule("firewall-test-order-b", lan.name[], forward, 10, FirewallAction.drop);
    FirewallRule accepter = add_rule("firewall-test-order-a", lan.name[], forward, 20, FirewallAction.accept);
    assert(firewall_place(lan) !is null);
    assert(verdict(lan, forward, p, port_a, port_b) == drop);
    accepter.order(5);
    assert(verdict(lan, forward, p, port_a, port_b) == accept);
    accepter.order(10);
    assert(verdict(lan, forward, p, port_a, port_b) == accept);
    accepter.order(20);
    assert(verdict(lan, forward, p, port_a, port_b) == drop);

    assert(verdict(lan, FirewallChain.input, p, port_a, null) == accept);
    assert(verdict(lan, FirewallChain.output, p, null, port_b) == accept);
    assert(verdict(lan, FirewallChain.prerouting, p, port_a, null) == accept);
    assert(verdict(lan, FirewallChain.postrouting, p, port_a, port_b) == accept);

    assert(firewall_place(plant) is null && firewall_place(null) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    assert(verdict(null, forward, p, port_a, port_b) == accept);
    FirewallRule node_rule = add_rule("firewall-test-node", null, forward, 1, FirewallAction.drop);
    assert(verdict(null, forward, p, port_a, port_b) == drop);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    node_rule.bridge("firewall-test-absent");
    assert(firewall_place(null) is null);
    node_rule.destroy();

    FirewallRule counter = add_rule("firewall-test-count", lan.name[], forward, 1, FirewallAction.count);
    ulong dropped = dropper.packets;
    ulong accepted = accepter.packets;
    assert(verdict(lan, forward, p, port_a, port_b) == drop);
    assert(verdict(lan, forward, p, port_a, port_b) == drop);
    assert(counter.packets == 2 && counter.bytes == 2 * payload.length);
    assert(dropper.packets == dropped + 2 && accepter.packets == accepted);

    dropper.disabled = true;
    assert(verdict(lan, forward, p, port_a, port_b) == accept);
    dropper.disabled = false;
    assert(verdict(lan, forward, p, port_a, port_b) == drop);

    FirewallRule match = add_rule("firewall-test-match", plant.name[], forward, 1, FirewallAction.drop);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);

    assert(match.vlan(4095) !is null);
    assert(match.vlan(5) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    packet.packet.vlan = 5;
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    packet.packet.vlan = 0;
    assert(match.vlan(0) is null);

    assert(match.in_port(port_a.name[]) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    assert(verdict(plant, forward, p, port_b, port_b) == accept);
    assert(match.in_port(null) is null);

    assert(match.out_port(port_b.name[]) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    assert(verdict(plant, forward, p, port_a, port_a) == accept);
    assert(match.out_port(null) is null);

    assert(match.src(station) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    assert(match.src(stranger) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    assert(match.src(MACAddress.init) is null);

    assert(match.dst(server) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    assert(match.dst(stranger) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    assert(match.dst(MACAddress.init) is null);

    match.src_list("firewall-test-stations");
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    FirewallList stations = Collection!FirewallList().alloc("firewall-test-stations");
    const(char)[][3] entries = ["02:00:00:00:00:03", "02:00:00:00:00:01", "mb:42"];
    assert(stations.addresses(entries[]) is null);
    entries[2] = "mb:248";
    assert(stations.addresses(entries[]) !is null);
    assert(stations.addresses()[2] == "mb:42");
    assert(stations.type_mask == (type_bit(PacketType.ethernet) | type_bit(PacketType.modbus)));
    Collection!FirewallList().add(stations);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    assert(stations.addresses(entries[0 .. 1]) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    match.src_list(null);
    match.dst_list(stations.name[]);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    entries[1] = "02:00:00:00:00:02";
    assert(stations.addresses(entries[0 .. 2]) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    match.dst_list(null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);

    assert(match.ether_type(EtherType.ip4) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    assert(match.ether_type(EtherType.arp) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    assert(match.ether_type(0) is null);

    assert(match.frame_type(PacketType.modbus) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == accept);
    assert(match.frame_type(PacketType.ethernet) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);
    assert(match.frame_type(PacketType.count) !is null);
    assert(match.frame_type(PacketType.unknown) is null);
    assert(verdict(plant, forward, p, port_a, port_b) == drop);

    FirewallRule refused = add_rule("firewall-test-refused", null, FirewallChain.output, 1, FirewallAction.accept);
    assert(refused.in_port(port_a.name[]) !is null && !refused.in_port.length);
    assert(refused.out_port(port_b.name[]) is null);
    assert(refused.chain(FirewallChain.input) !is null && refused.chain() == FirewallChain.output);
    assert(refused.out_port(null) is null);
    assert(refused.chain(FirewallChain.input) is null);
    assert(refused.out_port(port_b.name[]) !is null && !refused.out_port.length);
    assert(refused.in_port(port_a.name[]) is null);
    assert(refused.chain(FirewallChain.output) !is null && refused.chain() == FirewallChain.input);
    assert(refused.frame_type(PacketType.can) is null);
    assert(refused.src(station) !is null && refused.dst(server) !is null && refused.ether_type(EtherType.ip4) !is null);
    assert(refused.frame_type(PacketType.unknown) is null);
    assert(refused.src(station) is null);
    assert(refused.frame_type(PacketType.can) !is null && refused.frame_type() == PacketType.unknown);

    // a refused name takes no place in its collection, and an accepted one may not exist yet
    uint ports = Collection!BaseInterface().table.slot_count, lists = Collection!FirewallList().table.slot_count;
    assert(refused.out_port("firewall-test-fresh-a") !is null && !refused.out_port.length);
    assert(refused.in_port(null) is null && refused.chain(FirewallChain.output) is null);
    assert(refused.in_port("firewall-test-fresh-b") !is null && !refused.in_port.length);
    assert(refused.src(MACAddress.init) is null && refused.fallback(true) is null);
    assert(refused.out_port("firewall-test-fresh-c") !is null && !refused.out_port.length);
    assert(refused.src_list("firewall-test-fresh-d") !is null && !refused.src_list.length);
    assert(refused.dst_list("firewall-test-fresh-e") !is null && !refused.dst_list.length);
    assert(Collection!BaseInterface().table.slot_count == ports && Collection!FirewallList().table.slot_count == lists);
    assert(refused.fallback(false) is null);
    assert(refused.out_port("firewall-test-fresh-c") is null && refused.out_port == "firewall-test-fresh-c");
    assert(refused.src_list("firewall-test-fresh-d") is null && refused.src_list == "firewall-test-fresh-d");
    assert(refused.chain(FirewallChain.input) !is null && refused.out_port == "firewall-test-fresh-c");
    assert(Collection!BaseInterface().table.slot_count == ports + 1 && Collection!FirewallList().table.slot_count == lists + 1);

    dropper.destroy();
    assert(verdict(lan, forward, p, port_a, port_b) == accept);
    accepter.destroy();
    counter.destroy();
    match.destroy();
    refused.destroy();
    stations.destroy();
    assert(firewall_place(lan) is null && firewall_place(plant) is null && firewall_place(null) is null);
    Collection!FirewallRule().update_all();
    Collection!FirewallList().update_all();
    assert(firewall_place(null) is null);

    lan.destroy();
    plant.destroy();
    port_a.destroy();
    port_b.destroy();
}
