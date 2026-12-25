// Finds a device's address on a link, by its setup code before it joins the fabric and by its identifier after.
module protocol.matter.discovery;

version (matter):

import urt.array;
import urt.encoding : hex_decode;
import urt.endian : bigEndianToNative;
import urt.hash : fnv1a;
import urt.inet;
import urt.string.ascii : hex_digits;
import urt.time;

import manager : g_app;

import protocol.dns.mdns;
import protocol.dns.message;
import protocol.matter.onboarding : SetupCode;

import router.iface : BaseInterface;

nothrow @nogc:


struct Finder
{
    // Called once, with null when there is no answer. The handler may free this.
    alias Handler = void delegate(const(InetAddress)* address) nothrow @nogc;

nothrow @nogc:
    @disable this(this);

    ~this()
    {
        mdns.cancel(_request);
        if (_address.family == AddressFamily.ipv6)
            g_app.cancel(&on_settled);
    }

    // `skip` has the instances that are known not to be the device. It must outlive the search.
    void find_new(BaseInterface link, ref const SetupCode code, const(uint)[] skip, Handler handler)
    {
        _skip = skip;
        ByteWriter w = ByteWriter(_name);
        write_new_name(w, code);
        start(link, w, DNSType.PTR, handler);
    }

    // `timeout` is for a node that is still joining the network.
    void find_node(BaseInterface link, ref const ubyte[8] fabric, ulong node, Handler handler, Duration timeout = answer_timeout)
    {
        _timeout = timeout;
        ByteWriter w = ByteWriter(_name);
        write_node_name(w, fabric, node);
        start(link, w, DNSType.SRV, handler);
    }

    // Of the device that was found by its setup code.
    uint instance() const pure
        => _instance;

private:
    // A responder that has just sent a record with another answer keeps quiet about it for a second.
    enum answer_timeout = 5.seconds;
    enum address_timeout = 3.seconds;
    enum settle_time = 50.msecs;    // for a device's other addresses, which come in the same packet or not at all

    MDNSRequest* _request;
    BaseInterface _link;
    Handler _handler;
    DNSType _type;
    Duration _timeout = answer_timeout;
    ushort _port;
    uint _instance;
    const(uint)[] _skip;
    size_t _length;
    InetAddress _address;       // one that will do, if there is no link-local one
    ubyte[max_name] _name;

    void start(BaseInterface link, ref const ByteWriter name, DNSType type, Handler handler)
    {
        _link = link;
        _handler = handler;
        _length = name.length;
        ask(type);
    }

    void ask(DNSType type)
    {
        mdns.cancel(_request);
        _type = type;
        _request = mdns.request(_name[0 .. _length], type, _link, type == DNSType.AAAA ? address_timeout : _timeout, &on_result);
        if (!_request)
            _handler(null);
    }

    void on_result(const(MDNSResult)* r)
    {
        if (!r)
        {
            _request = null;
            return _address.family == AddressFamily.ipv6 ? settle() : _handler(null);
        }
        if (r.type != _type || !r.ttl || !wire_equal(r.name, _name[0 .. _length]))
            return;

        if (_type == DNSType.AAAA)
        {
            if (r.data.length != 16)
                return;
            IPv6Addr ip;
            foreach (i, ref word; ip.s)
                word = r.data[i * 2 .. i * 2 + 2][0 .. 2].bigEndianToNative!ushort;
            const bool local = ip.is_link_local;
            const bool first = _address.family != AddressFamily.ipv6;
            _address = InetAddress(ip, _port, 0, local ? _link.scope_id : 0);
            if (local)
                return settle();
            if (first)
                g_app.schedule(getTime() + settle_time, &on_settled);
            return;
        }

        // the instance of a service, or its host after the priority, weight and port
        const size_t at = _type == DNSType.SRV ? 6 : 0;
        if (r.data.length < at + 2 || r.data.length - at > _name.length)
            return;
        if (at)
            _port = r.data[4 .. 6][0 .. 2].bigEndianToNative!ushort;
        else
        {
            _instance = fnv1a(r.data);
            if (_skip.contains(_instance))
                return;
        }
        _length = r.data.length - at;
        _name[0 .. _length] = r.data[at .. $];
        ask(at ? DNSType.AAAA : DNSType.SRV);
    }

    void on_settled(MonoTime)
    {
        settle();
    }

    void settle()
    {
        const InetAddress found = _address;
        _handler(&found);
    }
}

// Hears which nodes of a fabric are on a link.
struct Browser
{
    // Called with each node, maybe more than once, and with 0 at the end. The handler may free this.
    alias Handler = void delegate(ulong node) nothrow @nogc;

nothrow @nogc:
    @disable this(this);

    ~this()
    {
        mdns.cancel(_request);
    }

    // False, and no call, when it cannot ask.
    bool start(BaseInterface link, ref const ubyte[8] fabric, Handler handler)
    {
        _fabric = fabric;
        _handler = handler;
        ubyte[max_name] name = void;
        ByteWriter w = ByteWriter(name);
        write_fabric_name(w, fabric);
        _request = mdns.request(w.data, DNSType.PTR, link, browse_time, &on_result);
        return _request !is null;
    }

private:
    enum browse_time = 5.seconds;

    MDNSRequest* _request;
    Handler _handler;
    ubyte[8] _fabric;

    void on_result(const(MDNSResult)* r)
    {
        if (!r)
        {
            _request = null;
            return _handler(0);
        }
        if (r.type != DNSType.PTR || !r.ttl)
            return;
        if (const ulong node = read_node_name(r.data, _fabric))
            _handler(node);
    }
}


private:

void write_new_name(ref ByteWriter w, ref const SetupCode code)
{
    char[6] label = void;
    size_t n = label.length;
    uint value = code.discriminator;
    do
    {
        label[--n] = cast(char)('0' + value % 10);
        value /= 10;
    }
    while (value);
    label[--n] = code.short_discriminator ? 'S' : 'L';
    label[--n] = '_';
    put_label(w, label[n .. $]);
    put_labels(w, "_sub._matterc._udp.local");
    w.put(0);
}

void write_fabric_name(ref ByteWriter w, ref const ubyte[8] fabric)
{
    char[18] label = "_I";
    foreach (i; 0 .. 16)
        label[2 + i] = hex_digits[fabric[i / 2] >> (i & 1 ? 0 : 4) & 15];
    put_label(w, label);
    put_labels(w, "_sub._matter._tcp.local");
    w.put(0);
}

// The node of an instance name, or 0 when it is not one of this fabric.
ulong read_node_name(const(ubyte)[] name, ref const ubyte[8] fabric)
{
    if (name.length < 34 || name[0] != 33 || name[17] != '-')
        return 0;
    ubyte[8] id = void;
    const label = cast(const(char)[])name[1 .. 34];
    if (hex_decode(label[0 .. 16], id[]) != 8 || id != fabric || hex_decode(label[17 .. 33], id[]) != 8)
        return 0;
    return id.bigEndianToNative!ulong;
}

void write_node_name(ref ByteWriter w, ref const ubyte[8] fabric, ulong node)
{
    char[33] label = void;
    foreach (i; 0 .. 16)
    {
        label[i] = hex_digits[fabric[i / 2] >> (i & 1 ? 0 : 4) & 15];
        label[17 + i] = hex_digits[cast(size_t)(node >> 60 - i * 4) & 15];
    }
    label[16] = '-';
    put_label(w, label);
    put_labels(w, "_matter._tcp.local");
    w.put(0);
}


unittest
{
    ubyte[max_name] buffer = void;
    ByteWriter w = ByteWriter(buffer);
    write_new_name(w, SetupCode(1, 15, true));
    assert(w.data == cast(const(ubyte)[])"\x04_S15\x04_sub\x08_matterc\x04_udp\x05local\0");
    w = ByteWriter(buffer);
    write_new_name(w, SetupCode(1, 3840, false));
    assert(w.data == cast(const(ubyte)[])"\x06_L3840\x04_sub\x08_matterc\x04_udp\x05local\0");
    w = ByteWriter(buffer);
    write_new_name(w, SetupCode(1, 0, true));
    assert(w.data[0 .. 5] == cast(const(ubyte)[])"\x03_S0\x04");

    // the specification's example
    immutable ubyte[8] fabric = [0x29, 0x06, 0xC9, 0x08, 0xD1, 0x15, 0xD3, 0x62];
    w = ByteWriter(buffer);
    write_node_name(w, fabric, 0x8FC7772401CD0696);
    assert(w.data == cast(const(ubyte)[])"\x212906C908D115D362-8FC7772401CD0696\x07_matter\x04_tcp\x05local\0");
    assert(read_node_name(w.data, fabric) == 0x8FC7772401CD0696);
    buffer[1] = '3';
    assert(!read_node_name(w.data, fabric), "another fabric");
    buffer[1] = '2';
    buffer[33] = 'x';
    assert(!read_node_name(w.data, fabric) && !read_node_name(w.data[0 .. 33], fabric));
    w = ByteWriter(buffer);
    write_fabric_name(w, fabric);
    assert(w.data == cast(const(ubyte)[])"\x12_I2906C908D115D362\x04_sub\x07_matter\x04_tcp\x05local\0");
}

unittest
{
    // each answer names the next question, and an instance that has been refused is passed over
    struct Asker
    {
        uint failures;
        nothrow @nogc void found(const(InetAddress)* address)
        {
            assert(!address);
            ++failures;
        }
    }
    Asker asker;
    Finder finder;
    const uint[1] skip = [fnv1a(cast(const(ubyte)[])"\x01a\x05local\0")];
    finder.find_new(null, SetupCode(1, 15, true), skip, &asker.found);
    assert(asker.failures == 1, "there is no link to ask on");

    ubyte[max_name] name = void;
    ByteWriter w = ByteWriter(name);
    write_new_name(w, SetupCode(1, 15, true));
    MDNSResult r = MDNSResult(null, w.data, cast(const(ubyte)[])"\x01a\x05local\0", 120, DNSType.PTR);
    finder.on_result(&r);
    assert(asker.failures == 1 && finder._type == DNSType.PTR);
    r.data = cast(const(ubyte)[])"\x01b\x05local\0";
    finder.on_result(&r);
    assert(asker.failures == 2 && finder._type == DNSType.SRV && finder.instance == fnv1a(r.data));
    r = MDNSResult(null, r.data, cast(const(ubyte)[])"\0\0\0\0\x15\xA4\x01h\x05local\0", 120, DNSType.SRV);
    finder.on_result(&r);
    assert(asker.failures == 3 && finder._type == DNSType.AAAA && finder._port == 5540);
}
