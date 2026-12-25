module protocol.dns.server_names;

version (dns_server):

import urt.array;
import urt.inet;
import urt.lifetime;
import urt.mem.temp : tconcat;
import urt.string;
import urt.time;

import manager.base;
import manager.collection;
import manager.features : has;
import manager.system : system_hostname = hostname;

import protocol.dns.client : dns_port, max_dns_servers;
import protocol.dns.message;
version (fs)
    import protocol.dns.server_hosts;
import protocol.ip.address;
version (dhcp_server)
    import protocol.dhcp.lease;

import router.iface : BaseInterface;

nothrow @nogc:


final class DNSStatic : BaseObject
{
    alias Properties = AliasSeq!(Prop!("hostname", hostname),
                                 Prop!("subdomains", subdomains),
                                 Prop!("address", address),
                                 Prop!("alias", target),
                                 Prop!("server", server),
                                 Prop!("blocked", blocked));
nothrow @nogc:

    ~this() {}

    enum type_name = "dns-static";
    enum path = "/protocol/dns/static";
    enum collection_id = CollectionType.dns_static;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!DNSStatic, id, flags);
    }

    ref const(String) hostname() const pure
        => _hostname;
    const(char)[] hostname(String value)
    {
        if (!is_hostname(value[]))
            return "invalid hostname";
        _hostname = value.move;
        mark_set!(typeof(this), "hostname")();
        return null;
    }

    bool subdomains() const pure
        => _subdomains;
    void subdomains(bool value)
    {
        _subdomains = value;
        mark_set!(typeof(this), "subdomains")();
    }

    InetAddress address() const pure
        => _address;
    const(char)[] address(InetAddress value)
    {
        if (value.family != AddressFamily.ipv4 && value.family != AddressFamily.ipv6)
            return "address must be IPv4 or IPv6";
        value.port = 0;
        _address = value;
        mark_set!(typeof(this), "address")();
        return null;
    }

    ref const(String) target() const pure
        => _target;
    const(char)[] target(String value)
    {
        if (!is_hostname(value[]))
            return "invalid hostname";
        _target = value.move;
        mark_set!(typeof(this), "alias")();
        return null;
    }

    InetAddress server() const pure
        => _server;
    const(char)[] server(InetAddress value)
    {
        if (value.family != AddressFamily.ipv4 && value.family != AddressFamily.ipv6)
            return "server must be an IPv4 or IPv6 address";
        if (value.port == 0)
            value.port = dns_port;
        _server = value;
        _silent_until = MonoTime();
        mark_set!(typeof(this), "server")();
        return null;
    }

    bool blocked() const pure
        => _blocked;
    void blocked(bool value)
    {
        _blocked = value;
        mark_set!(typeof(this), "blocked")();
    }

protected:

    override bool validate() const pure
        => _hostname.length && has_address + (_target.length != 0) + has_server + _blocked == 1;

private:
    String _hostname;
    String _target;
    InetAddress _address;
    InetAddress _server;
    MonoTime _silent_until;
    bool _subdomains;
    bool _blocked;

    bool has_address() const pure
        => _address != InetAddress();

    bool has_server() const pure
        => _server != InetAddress();
}


package(protocol.dns):

enum uint local_ttl = 60;
enum size_t max_local_answers = 16;
enum size_t max_local_reply = 12 + max_name + 4 + max_local_answers * 28;

struct LocalAnswer
{
    DNSRCode code;
    ushort target; // where in the message is the name whose records complete the answer, if there is one
    Array!InetAddress servers;
}

bool answer_locally(const(ubyte)[] name, DNSType type, const(char)[] domain, BaseInterface link, ref DNSWriter w, ref LocalAnswer result)
{
    result.target = 0;
    InetAddress wanted;
    bool reverse = reverse_address(name, wanted);
    size_t answers;
    bool known;

    size_t longest; // the entry that names most of the question decides
    DNSStatic rule;
    foreach (entry; Collection!DNSStatic().values)
    {
        size_t length = entry.validate() ? covered(name, entry.hostname[], domain, entry.subdomains) : 0;
        if (length > longest || (length && length == longest && (entry.blocked || (entry.target.length && !rule.blocked))))
        {
            longest = length;
            rule = entry;
        }
    }

    void found(ref const InetAddress address)
    {
        known = true;
        if (type != (address.family == AddressFamily.ipv6 ? DNSType.AAAA : DNSType.A) || answers == max_local_answers)
            return;
        put_address(w, name, address, local_ttl);
        ++answers;
    }

    void local(const(char)[] host, InetAddress address)
    {
        if (!reverse)
        {
            if (covered(name, host, domain, false))
                found(address);
            return;
        }
        ubyte[max_name] wire = void;
        const(ubyte)[] full = host_name(host, domain, wire);
        if (answers || !address.same_addr(wanted) || !full.length)
            return;
        known = true;
        if (type != DNSType.PTR)
            return;
        size_t at = w.record(name, DNSType.PTR, DNSClass.IN, local_ttl);
        w.put_name(full);
        w.end_record(DNSSection.answer, at);
        ++answers;
    }

    if (longest < name.length)
    {
        foreach (entry; Collection!DNSStatic().values)
            if (entry.validate() && entry.has_address && !entry.subdomains)
                local(entry.hostname[], entry.address);
        foreach_local(link, &local);
        if (answers || known)
            return true;
        if (!rule)
        {
            version (fs)
            {
                HostsMatch listed = find_in_hosts(name, domain);
                if (listed.length && listed.blocked)
                    result.code = DNSRCode.name_error;
                else if (listed.length)
                    listed.addresses(&found);
                return listed.length != 0;
            }
            else
                return false;
        }
    }

    if (rule.blocked)
        result.code = DNSRCode.name_error;
    else if (rule.target.length)
    {
        ubyte[max_name] wire = void;
        const(ubyte)[] target = host_name(rule.target[], domain, wire);
        if (!target.length)
        {
            result.code = DNSRCode.server_failure; // too long with the domain added
            return true;
        }
        size_t at = w.record(name, DNSType.CNAME, DNSClass.IN, local_ttl);
        w.put_name(target);
        w.end_record(DNSSection.answer, at);
        if (type != DNSType.CNAME && type != DNSType.ANY)
            result.target = cast(ushort)at;
    }
    else
    {
        foreach (entry; Collection!DNSStatic().values)
        {
            if (!entry.validate() || covered(name, entry.hostname[], domain, entry.subdomains) != longest)
                continue;
            if (entry.has_address)
                found(entry._address);
            else if (result.servers.length < max_dns_servers)
                result.servers ~= entry.server;
        }
        return known;
    }
    return true;
}

MonoTime* forwarder_silence(ref const InetAddress server)
{
    foreach (entry; Collection!DNSStatic().values)
        if (entry._server == server)
            return &entry._silent_until;
    return null;
}

void put_address(ref DNSWriter w, const(ubyte)[] name, ref const InetAddress address, uint ttl)
{
    bool ipv6 = address.family == AddressFamily.ipv6;
    size_t at = w.record(name, ipv6 ? DNSType.AAAA : DNSType.A, DNSClass.IN, ttl);
    if (ipv6)
    {
        foreach (word; address._a.ipv6.addr.s)
        {
            w.put(word >> 8);
            w.put(cast(ubyte)word);
        }
    }
    else
        w.bytes(address._a.ipv4.addr.b);
    w.end_record(DNSSection.answer, at);
}

bool is_private(ref const InetAddress a)
{
    if (a.family == AddressFamily.ipv4)
        return a._a.ipv4.addr.is_private || a._a.ipv4.addr.is_loopback || a._a.ipv4.addr.is_link_local || IPNetworkAddress.private_b.contains(a._a.ipv4.addr);
    return a._a.ipv6.addr.is_unique_local || a._a.ipv6.addr.is_link_local || a._a.ipv6.addr == IPv6Addr.loopback;
}

// Asking the internet about these can only leak them, or bring back a stranger's address.
bool never_public(const(ubyte)[] name, DNSType type, const(char)[] domain)
{
    InetAddress address;
    if (reverse_address(name, address))
        return is_private(address);

    ubyte[max_name] wire = void;
    size_t depth;
    size_t last;
    for (size_t i = 0; name[i] != 0; i += 1 + name[i])
    {
        if (domain.length && wire_equal(name[i .. $], host_name(domain, null, wire)))
            return true;
        last = i;
        ++depth;
    }
    // a resolver behind this one walks the top level domains to check signatures
    if (depth == 1 && type != DNSType.NS && type != DNSType.SOA && type != DNSType.DS && type != DNSType.DNSKEY)
        return true;
    static immutable string[4] reserved = [ "local", "localhost", "invalid", "onion" ]; // RFC 6761, 6762 and 7686
    foreach (tld; reserved)
        if (depth && wire_equal(name[last .. $], host_name(tld, null, wire)))
            return true;
    return false;
}

const(ubyte)[] host_name(const(char)[] host, const(char)[] domain, return ref ubyte[max_name] wire)
{
    ByteWriter w = ByteWriter(wire[]);
    if (!put_labels(w, host) || (domain.length && !host.contains('.') && !put_labels(w, domain)))
        return null;
    w.put(0);
    return w.fail ? null : w.data;
}


private:

void foreach_local(BaseInterface link, scope void delegate(const(char)[] host, InetAddress address) nothrow @nogc sink)
{
    version (dhcp_server)
    {
        foreach (lease; Collection!DHCPLease().values)
            if (lease.hostname.length && !lease.declined)
                sink(lease.hostname[], InetAddress(lease.address, 0));
    }
    void device(InetAddress address)
    {
        sink(system_hostname[], address);
        version (mdns)
            sink(tconcat(system_hostname[], ".local"), address);
    }
    foreach (own; Collection!IPAddress().values)
        if (!link || own.iface is link)
            device(InetAddress(own.address.addr, 0));
    static if (has!"inet6")
    {
        foreach (own; Collection!IPv6Address().values)
            if ((!link || own.iface is link) && !own.address.addr.is_link_local)
                device(InetAddress(own.address.addr, 0));
    }
    sink("localhost", InetAddress(IPAddr.loopback, 0));
    sink("localhost", InetAddress(IPv6Addr.loopback, 0));
}

bool is_hostname(const(char)[] value)
{
    ubyte[max_name] wire = void;
    return host_name(value, null, wire).length != 0;
}

// The length of the part of `name` that is `host`, or 0. With `subdomains`, `name` may continue below it.
size_t covered(const(ubyte)[] name, const(char)[] host, const(char)[] domain, bool subdomains)
{
    ubyte[max_name] a = void, b = void;
    const(ubyte)[] full = host_name(host, domain, a);
    const(ubyte)[] bare = host_name(host, null, b);
    while (name.length)
    {
        if (wire_equal(name, full) || wire_equal(name, bare))
            return name.length;
        if (!subdomains)
            break;
        name = name[1 + name[0] .. $];
    }
    return 0;
}

bool reverse_address(const(ubyte)[] name, out InetAddress address)
{
    static immutable ubyte[] arpa4 = cast(immutable(ubyte)[])"\x07in-addr\x04arpa\x00";
    static immutable ubyte[] arpa6 = cast(immutable(ubyte)[])"\x03ip6\x04arpa\x00";

    if (name.length == 64 + arpa6.length && wire_equal(name[64 .. $], arpa6))
    {
        IPv6Addr a;
        foreach (i; 0 .. 32)
        {
            ubyte c = name[i * 2 + 1] | 0x20;
            uint digit = c >= 'a' ? c - 'a' + 10 : c - '0';
            if (name[i * 2] != 1 || digit > 15)
                return false;
            a.s[7 - i / 4] |= digit << (i % 4 * 4);
        }
        address = InetAddress(a, 0);
        return true;
    }

    IPAddr a;
    size_t at;
    foreach_reverse (i; 0 .. 4)
    {
        uint value;
        size_t length = name[at];
        if (length == 0 || length > 3)
            return false;
        foreach (c; name[at + 1 .. at + 1 + length])
        {
            if (c < '0' || c > '9')
                return false;
            value = value * 10 + c - '0';
        }
        if (value > 255)
            return false;
        a.b[i] = cast(ubyte)value;
        at += 1 + length;
    }
    address = InetAddress(a, 0);
    return wire_equal(name[at .. $], arpa4);
}

unittest
{
    static const(ubyte)[] wire(string s)
        => cast(const(ubyte)[])s;

    InetAddress a;
    assert(reverse_address(wire("\x0250\x012\x010\x03192\x07in-addr\x04ARPA\x00"), a) && a == InetAddress(IPAddr(192, 0, 2, 50), 0));
    assert(!reverse_address(wire("\x012\x010\x03192\x07in-addr\x04arpa\x00"), a));
    assert(!reverse_address(wire("\x03256\x012\x010\x03192\x07in-addr\x04arpa\x00"), a));
    assert(!reverse_address(wire("\x0250\x012\x010\x03192\x04arpa\x00"), a));
    assert(!reverse_address(wire("\x00"), a));
    assert(reverse_address(wire("\x01b\x01A\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x010\x018\x01b\x01d\x010\x011\x010\x010\x012\x03ip6\x04arpa\x00"), a));
    assert(a == InetAddress(IPv6Addr(0x2001, 0xdb8, 0, 0, 0, 0, 0, 0xab), 0));

    assert(never_public(wire("\x07printer\x00"), DNSType.A, "lan") && !never_public(wire("\x03com\x00"), DNSType.DS, "lan"));
    assert(never_public(wire("\x07printer\x00"), DNSType.HTTPS, "lan") && never_public(wire("\x07printer\x00"), DNSType.TXT, "lan"));
    assert(never_public(wire("\x01x\x03LAN\x00"), DNSType.TXT, "lan") && never_public(wire("\x01x\x05local\x00"), DNSType.A, "lan"));
    assert(!never_public(wire("\x03lan\x07example\x00"), DNSType.A, "lan") && !never_public(wire("\x00"), DNSType.NS, "lan"));
    assert(is_private(InetAddress(IPAddr(172, 20, 0, 1), 0)) && !is_private(InetAddress(IPAddr(172, 32, 0, 1), 0)));
}

unittest
{
    char[63] label = 'b';
    char[190] parent = 'p';
    parent[63] = '.';
    parent[127] = '.';
    DNSStatic entry = Collection!DNSStatic().create("dns-names-test", ObjectFlags.none, NamedArgument("hostname", "far.test"), NamedArgument("alias", label[]));
    ubyte[max_local_reply] room = void;
    bool alias_for(const(char)[] domain, ref LocalAnswer result)
    {
        DNSWriter w = DNSWriter(room[], 0, DNSFlags.QR);
        static immutable ubyte[] far = cast(immutable(ubyte)[])"\x03far\x04test\x00";
        w.question(far, DNSType.A, DNSClass.IN);
        return answer_locally(far, DNSType.A, domain, null, w, result) && w.message().length && w.count[DNSSection.answer] == 1;
    }
    LocalAnswer result;
    assert(alias_for(parent[0 .. 189], result) && result.target && result.code == DNSRCode.no_error);
    ubyte[max_name] name = void;
    assert(name_at(room[], result.target, name[]) == max_name, "the longest name there is");
    assert(!alias_for(parent[], result) && !result.target && result.code == DNSRCode.server_failure, "one more is too many");
    entry.destroy();
}
