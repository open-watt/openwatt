module protocol.dns.server_names;

version (dns_server):

import urt.inet;
import urt.lifetime;
import urt.mem.temp : tconcat;
import urt.string;

import manager.base;
import manager.collection;
import manager.features : has;
import manager.system : system_hostname = hostname;

import protocol.dns.message;
import protocol.ip.address;
version (dhcp_server)
    import protocol.dhcp.lease;

import router.iface : BaseInterface;

nothrow @nogc:


final class DNSStatic : BaseObject
{
    alias Properties = AliasSeq!(Prop!("hostname", hostname),
                                 Prop!("address", address));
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
        ubyte[max_name] wire = void;
        ByteWriter w = ByteWriter(wire[]);
        if (!put_labels(w, value[]) || w.length == max_name)
            return "invalid hostname";
        _hostname = value.move;
        mark_set!(typeof(this), "hostname")();
        return null;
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

protected:

    override bool validate() const pure
        => _hostname.length && _address != InetAddress();

private:
    String _hostname;
    InetAddress _address;
}


package(protocol.dns):

enum size_t max_local_reply = 12 + max_name + 4 + max_local_answers * 28;

bool answer_locally(const(ubyte)[] name, DNSType type, const(char)[] domain, BaseInterface link, ref DNSWriter w, out DNSRCode code)
{
    InetAddress wanted;
    bool reverse = reverse_address(name, wanted);
    size_t answers;
    bool known;
    foreach_local(link, (const(char)[] host, InetAddress address)
    {
        ubyte[max_name] wire = void;
        const(ubyte)[] full = host_name(host, domain, wire);
        if (reverse)
        {
            if (answers || !address.same_addr(wanted) || !full.length)
                return;
            known = true;
            if (type != DNSType.PTR)
                return;
            size_t at = w.record(name, DNSType.PTR, DNSClass.IN, local_ttl);
            w.put_name(full);
            w.end_record(DNSSection.answer, at);
            ++answers;
            return;
        }
        ubyte[max_name] bare = void;
        if (!wire_equal(name, full) && !wire_equal(name, host_name(host, null, bare)))
            return;
        known = true;
        bool ipv6 = address.family == AddressFamily.ipv6;
        if (type != (ipv6 ? DNSType.AAAA : DNSType.A) || answers == max_local_answers)
            return;
        put_address(w, name, address, local_ttl);
        ++answers;
    });
    if (answers || known)
        return true;
    code = DNSRCode.name_error;
    return reverse ? is_private(wanted) : never_public(name, type, domain);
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


private:

enum uint local_ttl = 60;
enum size_t max_local_answers = 16;

void foreach_local(BaseInterface link, scope void delegate(const(char)[] host, InetAddress address) nothrow @nogc sink)
{
    foreach (entry; Collection!DNSStatic().values)
        sink(entry.hostname[], entry.address);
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

version (mdns)
package(protocol.dns) bool is_dot_local(const(ubyte)[] name)
{
    static immutable ubyte[] local = cast(immutable(ubyte)[])"\x05local\x00";
    return name.length > local.length && name[$ - local.length] == 5 && wire_equal(name[$ - local.length .. $], local);
}

const(ubyte)[] host_name(const(char)[] host, const(char)[] domain, return ref ubyte[max_name] wire)
{
    ByteWriter w = ByteWriter(wire[]);
    if (!put_labels(w, host) || (domain.length && !host.contains('.') && !put_labels(w, domain)))
        return null;
    w.put(0);
    return w.fail ? null : w.data;
}

// Asking the internet about these can only leak them, or bring back a stranger's address.
bool never_public(const(ubyte)[] name, DNSType type, const(char)[] domain)
{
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
