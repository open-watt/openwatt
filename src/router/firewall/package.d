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

alias FieldReader = ulong function(const(Packet)*) nothrow @nogc;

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

// rebuilds the table when it is stale: every FirewallPlace* fetched before the returned value changed is dead
uint firewall_generation()
{
    if (_dirty)
        rebuild();
    return _generation;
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
    if (!table.ends.length)
        return table.policy;

    const(Packet)* packet = ctx.packet;
    size_t type = packet.type < PacketType.count ? packet.type : PacketType.count;
    auto rules = _indices[][table.ends[type] .. table.ends[type + 1]];
    ushort vid = packet.vid;
    const(void)* in_port = cast(const(void)*)ctx.in_port;
    const(void)* out_port = cast(const(void)*)ctx.out_port;
    ulong src, dst;

    foreach (r; rules)
    {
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
    {
        if (auto error = port_conflict(value, in_port, out_port))
            return error;
        _chain = value;
        mark_set!(typeof(this), "chain")();
        invalidate();
        return null;
    }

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
    {
        if (value && (_action == FirewallAction.count || in_port.length || out_port.length || _vlan ||
            _frame_type != PacketType.unknown || _src.ul || _dst.ul || src_list.length || dst_list.length))
            return invalid_fallback;
        foreach (field; _fields)
        {
            if (value && field)
                return invalid_fallback;
        }
        _fallback = value;
        mark_set!(typeof(this), "fallback")();
        invalidate();
        return null;
    }

    final const(char)[] action(FirewallAction value)
    {
        if (_fallback && value == FirewallAction.count)
            return invalid_fallback;
        _action = value;
        mark_set!(typeof(this), "action")();
        invalidate();
        return null;
    }

    final const(char)[] in_port() const pure
        => _in_port.name[];

    final const(char)[] in_port(const(char)[] value)
    {
        if (_fallback && value.length)
            return invalid_fallback;
        if (auto error = port_conflict(_chain, value, out_port))
            return error;
        _in_port = ObjectRef!BaseInterface(value);
        mark_set!(typeof(this), "in-port")();
        invalidate();
        return null;
    }

    final const(char)[] out_port() const pure
        => _out_port.name[];

    final const(char)[] out_port(const(char)[] value)
    {
        if (_fallback && value.length)
            return invalid_fallback;
        if (auto error = port_conflict(_chain, in_port, value))
            return error;
        _out_port = ObjectRef!BaseInterface(value);
        mark_set!(typeof(this), "out-port")();
        invalidate();
        return null;
    }

    final ushort vlan() const pure
        => _vlan;

    final const(char)[] vlan(ushort value)
    {
        if (_fallback && value)
            return invalid_fallback;
        if (value > 4094)
            return "invalid vlan id";
        _vlan = value;
        mark_set!(typeof(this), "vlan")();
        invalidate();
        return null;
    }

    final PacketType frame_type() const pure
        => _frame_type;

    final const(char)[] frame_type(PacketType value)
    {
        if (_fallback && value != PacketType.unknown)
            return invalid_fallback;
        if (value >= PacketType.count && value != PacketType.unknown)
            return "invalid frame type";
        PacketType previous = _frame_type;
        _frame_type = value;
        if (!type_mask())
        {
            _frame_type = previous;
            return mixed_types;
        }
        mark_set!(typeof(this), "frame-type")();
        invalidate();
        return null;
    }

    final MACAddress src() const pure
        => _src;

    final const(char)[] src(MACAddress value)
    {
        if (_fallback && value.ul)
            return invalid_fallback;
        MACAddress previous = _src;
        _src = value;
        if (!type_mask())
        {
            _src = previous;
            return mixed_types;
        }
        mark_set!(typeof(this), "src")();
        invalidate();
        return null;
    }

    final MACAddress dst() const pure
        => _dst;

    final const(char)[] dst(MACAddress value)
    {
        if (_fallback && value.ul)
            return invalid_fallback;
        MACAddress previous = _dst;
        _dst = value;
        if (!type_mask())
        {
            _dst = previous;
            return mixed_types;
        }
        mark_set!(typeof(this), "dst")();
        invalidate();
        return null;
    }

    final const(char)[] src_list() const pure
        => _src_list.name[];

    final const(char)[] src_list(const(char)[] value)
    {
        if (_fallback && value.length)
            return invalid_fallback;
        _src_list = ObjectRef!FirewallList(value);
        mark_set!(typeof(this), "src-list")();
        invalidate();
        return null;
    }

    final const(char)[] dst_list() const pure
        => _dst_list.name[];

    final const(char)[] dst_list(const(char)[] value)
    {
        if (_fallback && value.length)
            return invalid_fallback;
        _dst_list = ObjectRef!FirewallList(value);
        mark_set!(typeof(this), "dst-list")();
        invalidate();
        return null;
    }

    final ushort ether_type() const pure
        => cast(ushort)_fields[MatchField.ether_type];

    final const(char)[] ether_type(ushort value)
    {
        if (auto error = set_field(MatchField.ether_type, value))
            return error;
        mark_set!(typeof(this), "ether-type")();
        return null;
    }

    final ubyte modbus_function() const pure
        => cast(ubyte)_fields[MatchField.modbus_function];

    final const(char)[] modbus_function(ubyte value)
    {
        if (value > 127)
            return "invalid function code";
        if (auto error = set_field(MatchField.modbus_function, value))
            return error;
        mark_set!(typeof(this), "modbus-function")();
        return null;
    }

    final ulong packets() const pure
        => _packets;

    final ulong bytes() const pure
        => _bytes;

protected:
    override bool validate() const
        => port_conflict(_chain, in_port, out_port) is null && type_mask() != 0;

private:
    enum invalid_fallback = "a fallback requires accept or drop and no match fields";
    enum mixed_types = "match fields belong to different frame types";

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

    static const(char)[] port_conflict(FirewallChain chain, const(char)[] in_port, const(char)[] out_port) pure
    {
        if (chain == FirewallChain.output && in_port.length)
            return "in-port does not apply to the output chain";
        if (chain == FirewallChain.input && out_port.length)
            return "out-port does not apply to the input chain";
        return null;
    }

    // zero clears the field
    const(char)[] set_field(MatchField field, uint value)
    {
        if (_fallback && value)
            return invalid_fallback;
        if (value && !_match_fields[field].read)
            return "match field is not available in this build";
        uint previous = _fields[field];
        _fields[field] = value;
        if (!type_mask())
        {
            _fields[field] = previous;
            return mixed_types;
        }
        invalidate();
        return null;
    }

    // frame types the rule's own fields can all apply to; zero when they contradict each other
    ushort type_mask() const
    {
        ushort types = ushort.max;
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
        if (disabled || !validate())
            return false;

        BaseInterface owner = _bridge.get;
        BaseInterface ingress = _in_port.get;
        BaseInterface egress = _out_port.get;
        FirewallList sources = _src_list.get;
        FirewallList destinations = _dst_list.get;
        if ((!owner && bridge.length) || (!ingress && in_port.length) || (!egress && out_port.length) ||
            (!sources && src_list.length) || (!destinations && dst_list.length))
            return false;

        ushort types = type_mask();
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
        c.owner = cast(const(void)*)owner;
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

    ushort type_mask() const
    {
        ushort mask;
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
    size_t[] ends;
    FirewallVerdict policy;
}

struct MatchTerm
{
    FieldReader read;
    ulong value;
}

struct MatchFieldInfo
{
    FieldReader read;
    PacketType type;
}

struct CompiledRule
{
    FirewallRule rule;
    const(void)* owner;
    const(void)* in_port;
    const(void)* out_port;
    const(ulong)[] src_list;
    const(ulong)[] dst_list;
    ulong src;
    ulong dst;
    MatchTerm[MatchField._count] terms;
    ushort type_mask;
    ushort vlan;
    FirewallAction action;
    ubyte term_count;
}

__gshared MatchFieldInfo[MatchField._count] _match_fields;
__gshared Array!CompiledRule _rules;
__gshared Array!(CompiledRule*) _indices;
__gshared Array!size_t _offsets;
__gshared Array!FirewallPlace _places;
__gshared uint _generation;
__gshared bool _dirty;

void invalidate()
{
    _dirty = true;
}

ushort type_bit(PacketType type) pure
    => cast(ushort)(1 << type);

ulong network_address(MACAddress mac) pure
    => mac.ul | (ulong(PacketType.ethernet) << 60);

ulong read_ether_type(const(Packet)* packet)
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

bool before(ref const CompiledRule a, ref const CompiledRule b)
{
    if (a.owner !is b.owner)
        return a.owner < b.owner;
    if (a.rule._chain != b.rule._chain)
        return a.rule._chain < b.rule._chain;
    if (a.rule._order != b.rule._order)
        return a.rule._order < b.rule._order;
    return name_before(a.rule.name[], b.rule.name[]);
}

void rebuild()
{
    _dirty = false;
    ++_generation;
    _places.clear();
    _rules.clear();
    _indices.clear();
    _offsets.clear();

    foreach (rule; Collection!FirewallRule().values)
    {
        CompiledRule compiled;
        if (rule.compile(compiled))
            _rules ~= compiled;
    }

    CompiledRule[] rules = _rules[];
    for (size_t i = 1; i < rules.length; ++i)
    {
        CompiledRule moving = rules[i];
        size_t j = i;
        for (; j > 0 && before(moving, rules[j - 1]); --j)
            rules[j] = rules[j - 1];
        rules[j] = moving;
    }

    // Reserve before publishing slices. The extra range holds wildcards for unknown frame types.
    enum width = PacketType.count + 2;
    size_t groups;
    foreach (i, ref rule; rules)
    {
        if (!i || rule.owner !is rules[i - 1].owner || rule.rule._chain != rules[i - 1].rule._chain)
            ++groups;
    }
    if (groups)
        _offsets.reserve(groups * width);
    for (size_t first = 0; first < rules.length;)
    {
        FirewallChain chain = rules[first].rule._chain;
        size_t end = first + 1;
        while (end < rules.length && rules[end].owner is rules[first].owner && rules[end].rule._chain == chain)
            ++end;
        if (!_places.length || _places[$ - 1].owner !is rules[first].owner)
        {
            _places ~= FirewallPlace();
            _places[$ - 1].owner = rules[first].owner;
        }
        ref table = _places[$ - 1].chains[chain];
        bool has_rules, has_policy;
        foreach (ref rule; rules[first .. end])
        {
            if (!rule.rule._fallback)
                has_rules = true;
            else if (!has_policy)
            {
                table.policy = rule.action == FirewallAction.drop ? FirewallVerdict.drop : FirewallVerdict.accept;
                has_policy = true;
            }
        }
        if (has_rules)
        {
            foreach (type; 0 .. PacketType.count + 1)
            {
                _offsets ~= _indices.length;
                foreach (ref rule; rules[first .. end])
                {
                    if (!rule.rule._fallback && (rule.type_mask == ushort.max || (rule.type_mask & (1u << type))))
                        _indices ~= &rule;
                }
            }
            _offsets ~= _indices.length;
            table.ends = _offsets[][$ - width .. $];
        }
        first = end;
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
    auto ends = firewall_place(lan).chains[forward].ends;
    assert(ends[PacketType.modbus + 1] - ends[PacketType.modbus] == 1);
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

    uint generation = firewall_generation();
    assert(firewall_generation() == generation);
    dropper.disabled = true;
    assert(firewall_generation() != generation);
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
    assert(refused.validate());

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
